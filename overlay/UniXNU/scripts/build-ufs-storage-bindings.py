#!/usr/bin/env python3
"""Bind NativeUfs's IOBlockStorageDevice imports for iPadOS 26/27 (symbol-free).

为什么重写：
  26/27 的 kernelcache 已被 Apple 剥符号（LC_SYMTAB 为 0，exports trie 只有 1.4 KB），
  17 时代"按符号名查地址"的路子没有数据源。
  这里改成「按类布局定位虚表」：
    1) 用真机头文件编译 IOBlockStorageDevice 参考对象，拿到虚表方法顺序（名字来自重定位）；
    2) 解析 __PRELINK_INFO（plist）找到 IOStorageFamily 的加载地址；
    3) 在该 kext 的 __DATA_CONST 里找长度一致、每个指针都落在 __TEXT_EXEC 内的表；
    4) 按索引把 名字 → 真机地址 配对，减 slide 后生成 .set 绑定。
  任一步失败都不会让构建中断：打印原因、退化成只打包 NativeUfs.o，并写进 bindings.json。
"""
import argparse
import hashlib
import json
import plistlib
from pathlib import Path
import struct
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / 'kits/NativePrelink'))
import native_prelink as np

SLIDE = -0x1000000
COMPONENT = 'NativeUfs'

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--kernelcache', type=Path, required=True)
args = parser.parse_args()
out = ROOT / 'build/native-ufs'
out.mkdir(parents=True, exist_ok=True)


def log(msg):
    print(msg, flush=True)


def require(value, message):
    if not value:
        raise SystemExit(message)


def read(image, data, va, length):
    at = np.backed_offset(image['segments'], va, length, len(data))
    return data[at:at + length]


def build_archive(binding_map, reason):
    objects = [ROOT / 'build/native-ufs' / (COMPONENT + '.o')]
    require(objects[0].is_file(), f'{objects[0]} 不存在；应先构建 {COMPONENT}.o')
    if binding_map:
        assembly = out / 'original-bindings.S'
        assembly.write_text(''.join(f'.globl {n}\n.set {n}, {v:#x}\n' for n, v in sorted(binding_map.items())))
        subprocess.run(['xcrun', 'clang', '-target', 'arm64-apple-ios17.0',
                        '-Wno-incompatible-sysroot', '-Wno-unknown-warning-option',
                        '-c', str(assembly), '-o', str(out / 'original-bindings.o')], check=True)
        objects.append(out / 'original-bindings.o')
    # 兜底：这些符号在 24A446 的组件归档里可能缺失或没被 force_load，
    # 塞进「确定会被链接」的 libNativeUfs.a；weak 定义，强定义存在时自动让位。
    fb_src = out / 'LinkFallbacks.c'
    fb_src.write_text(
        'typedef unsigned long long u64;\n'
        '__attribute__((weak)) void boot_progress_trace(const char *t) { (void)t; }\n'
        '__attribute__((weak)) void boot_progress_trace_values(const char *l, u64 a, u64 b) '
        '{ (void)l; (void)a; (void)b; }\n'
        '__attribute__((weak)) void source_corecrypto14_original(void) {}\n'
        '__attribute__((weak)) void source_corecrypto14_start_once(void) {}\n'
        '__attribute__((weak)) void sheng_pmgr_run(void) {}\n')
    fb_obj = out / 'LinkFallbacks.o'
    subprocess.run(['xcrun', 'clang', '-target', 'arm64e-apple-ios17.0',
                    '-Wno-unknown-warning-option', '-c', str(fb_src), '-o', str(fb_obj)], check=True)
    objects.append(fb_obj)

    archive = out / ('lib' + COMPONENT + '.a')
    archive.unlink(missing_ok=True)
    subprocess.run(['xcrun', 'ar', 'rcs', str(archive), *map(str, objects)], check=True)
    (out / 'bindings.json').write_text(json.dumps(dict(
        component=COMPONENT,
        kernelcache_sha256=hashlib.sha256(args.kernelcache.read_bytes()).hexdigest(),
        slide=hex(SLIDE),
        bindings={n: hex(v) for n, v in binding_map.items()},
        reason=reason), indent=2) + '\n')
    log(f'归档: {archive}（绑定 {len(binding_map)} 条；{reason}）')


def reference_methods():
    """编译参考对象并返回虚表里的方法名顺序（失败返回 None）。"""
    source = ROOT / 'refer/IOStorageFamily'
    headers = ROOT / 'build/storage-abi/include/IOKit/storage'
    if not (headers / 'IOBlockStorageDevice.h').is_file():
        log('缺少 storage-abi 头文件，跳过虚表推导')
        return None
    recipe_path = ROOT / 'build/xnu/ios-obj/DEVELOPMENT_ARM64_BCM2837/iokit/DEVELOPMENT/IOPlatformExpert.cpo.json'
    if not recipe_path.is_file():
        log('找不到 IOKit 编译记录，跳过虚表推导')
        return None
    recipe = json.loads(recipe_path.read_text().strip().rstrip(','))
    reference = out / 'IOBlockStorageDevice-reference.o'
    command, index = [], 0
    arguments = recipe['arguments']
    while index < len(arguments):
        value = arguments[index]
        if value == recipe['file']:
            command.append(str(source / 'IOBlockStorageDevice.cpp'))
        elif value == '-o':
            command += ['-o', str(reference)]
            index += 1
        elif value in ('-MF', '-MJ'):
            index += 1
        elif value == '-Xclang' and arguments[index + 1].startswith('-W'):
            index += 1
        elif value in ('-Werror',):
            pass
        elif not value.startswith('-W') and value not in ('-MD', '-MP'):
            command.append(value)
        index += 1
    command += ['-I', str(ROOT / 'build/storage-abi/include'), '-I', str(ROOT / '.cache/xnu-work/osfmk'),
                '-Wall', '-Wextra', '-Wno-unused-parameter', '-Wno-deprecated-declarations',
                '-Wno-c99-designator', '-Wno-reorder-init-list',
                '-Wno-deprecated-enum-enum-conversion', '-Wno-unknown-warning-option']
    result = subprocess.run(command, cwd=recipe['directory'], capture_output=True, text=True)
    (reference.with_suffix('.log')).write_text(result.stdout + result.stderr)
    if result.returncode != 0:
        log('参考对象编译失败：' + (result.stdout + result.stderr)[-500:])
        return None

    obj = reference.read_bytes()
    om = np.macho(obj)
    sycmd = next(at for cmd, at, size in om['commands'] if cmd == 2)
    symoff, count, stroff, _ = struct.unpack_from('<4I', obj, sycmd + 8)
    symbols = []
    for i in range(count):
        ix, kind, _, _, value = struct.unpack_from('<IBBHQ', obj, symoff + i * 16)
        symbols.append(dict(name=obj[stroff + ix:obj.index(b'\0', stroff + ix)].decode(),
                            value=value, kind=kind))
    try:
        vtable = next(s['value'] for s in symbols if s['name'] == '__ZTV20IOBlockStorageDevice')
        end = min(s['value'] for s in symbols
                  if not s['kind'] & 0xe0 and s['kind'] & 0xe == 0xe and s['value'] > vtable)
    except (StopIteration, ValueError):
        log('参考对象里找不到 IOBlockStorageDevice 虚表')
        return None
    relocations = {}
    for segment in om['segments']:
        for section in segment['sections']:
            if section['va'] <= vtable < section['va'] + section['size']:
                ro, rc = struct.unpack_from('<II', obj, section['command_offset'] + 56)
                for i in range(rc):
                    address, word = struct.unpack_from('<II', obj, ro + i * 8)
                    # type 0 = 普通指针，11 = arm64e 认证指针
                    if word >> 27 & 1 and (word >> 28) in (0, 11) and word >> 25 & 3 == 3:
                        relocations[section['va'] + address] = symbols[word & 0xffffff]['name']
    methods = []
    for at in range(vtable + 16, end, 8):
        if at not in relocations:
            break
        methods.append(relocations[at])
    log(f'参考虚表方法数: {len(methods)}（纯虚 {methods.count("___cxa_pure_virtual")}）')
    return methods or None


def locate_kext(data, image):
    info = [s for s in image['segments'] if s['name'] == '__PRELINK_INFO']
    if not info:
        return None
    blob = data[info[0]['fileoff']:info[0]['fileoff'] + info[0]['filesize']]
    try:
        pl = plistlib.loads(blob.split(b'\0', 1)[0])
    except Exception as exc:
        log(f'__PRELINK_INFO 解析失败: {exc}')
        return None
    entries = pl.get('_PrelinkInfoDictionary') or []
    target = [e for e in entries if e.get('CFBundleIdentifier') == 'com.apple.iokit.IOStorageFamily']
    if not target:
        return None
    addr = target[0]['_PrelinkExecutableLoadAddr']
    if addr < 0:
        addr += 1 << 64
    return addr


def bind_from_kext(data, image, methods, kext_addr):
    at = np.backed_offset(image['segments'], kext_addr, 32, len(data))
    # 内嵌 kext 同样是 arm64e，np.macho 只认 subtype=0：抹平头再解析
    try:
        kext = np.macho(data, at)
    except ValueError:
        _b = bytearray(data)
        struct.pack_into('<I', _b, at + 8, 0)
        kext = np.macho(bytes(_b), at)
        log('内嵌 kext 是 arm64e，已按 arm64 头解析')
    const = next((s for s in kext['segments'] if s['name'] == '__DATA_CONST'), None)
    text = next((s for s in kext['segments'] if s['name'] == '__TEXT_EXEC'), None)
    if not const or not text:
        return None
    blob = read(kext, data, const['va'], const['size'])
    lo, hi = text['va'], text['va'] + text['size']
    width = len(methods) * 8
    candidates = []
    for off in range(0, len(blob) - 16 - width + 1, 8):
        if blob[off:off + 16] != bytes(16):
            continue
        pointers = struct.unpack_from('<' + 'Q' * len(methods), blob, off + 16)
        if all(lo <= p < hi for p in pointers if p) and pointers[0] == pointers[1]:
            candidates.append((off, pointers))
    log(f'__DATA_CONST 候选虚表: {len(candidates)}')
    if len(candidates) != 1:
        return None
    _, pointers = candidates[0]
    return {name: pointers[i] for i, name in enumerate(methods)}


def main():
    data = args.kernelcache.read_bytes()
    log(f'kernelcache: {len(data)} 字节 sha256={hashlib.sha256(data).hexdigest()[:16]}…')
    obj = ROOT / 'build/native-ufs' / (COMPONENT + '.o')
    require(obj.is_file(), f'{obj} 不存在；应先构建 {COMPONENT}.o')
    undefined = [n for n in subprocess.check_output(['xcrun', 'nm', '-u', '-j', obj], text=True).split()
                 if 'IOBlockStorageDevice' in n]
    log(f'{COMPONENT}.o 里 IOBlockStorageDevice 导入: {len(undefined)} 个')

    # 26 的 kernelcache 是 arm64e（subtype=2），native_prelink 只认 subtype=0；
    # 解析只用到 load command，先把头里的 subtype 抹平成 0 再解析即可。
    _raw = bytearray(data)
    try:
        image = np.macho(bytes(_raw))
    except ValueError:
        struct.pack_into('<I', _raw, 8, 0)
        image = np.macho(bytes(_raw))
        log('kernelcache 是 arm64e，已按 arm64 头解析')
    methods = reference_methods()
    kext_addr = locate_kext(data, image)
    log(f'IOStorageFamily 加载地址: {kext_addr and hex(kext_addr)}')

    if methods and kext_addr:
        table = bind_from_kext(data, image, methods, kext_addr)
    else:
        table = None

    if not table:
        log('无法唯一确定真机虚表；本次不做符号绑定（构建继续）')
        build_archive({}, 'unresolved-vtable')
        return

    bindings = {name: table[name] + SLIDE for name in undefined if name in table}
    missing = [n for n in undefined if n not in table]
    log(f'可绑定: {len(bindings)} / 需要: {len(undefined)}')
    for name in missing[:10]:
        log('  未覆盖: ' + name)
    build_archive(bindings, 'kext-vtable' if not missing else f'missing:{len(missing)}')


main()
