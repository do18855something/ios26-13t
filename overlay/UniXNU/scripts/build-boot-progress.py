#!/usr/bin/env python3
"""Compile the 13T early screen console with the actual XNU C ABI."""
import json
import os
from pathlib import Path
import runpy
import re
import struct
import subprocess


def main():
    if any(os.environ.get(name) != '1' for name in
           ('XNU_EARLY_BOOT_PROGRESS', 'XNU_ARM_DT_PLATFORM', 'XNU_ARMCPU')):
        raise SystemExit('13T boot progress requires early progress, ArmDTPlatform and ArmCpu')
    root = Path(__file__).resolve().parents[1]
    compile_command = runpy.run_path(str(root / 'scripts/build-arm-platform.py'))['compile_command']
    recipe = root / 'build/xnu/ios-obj/DEVELOPMENT_ARM64_BCM2837/osfmk/DEVELOPMENT/startup.o.json'
    record = json.loads(recipe.read_text().strip().rstrip(','))
    output = root / 'build/boot-progress'
    output.mkdir(parents=True, exist_ok=True)
    # 13T/27：AppleLogo 从当前 OS 的 ipsw 目录里找，找不到就写一个最小可用的 BootLogo.h
    ipsw_dir = root / '../../../../ipsw'
    logo = None
    for os_dir in sorted(ipsw_dir.glob('*'), reverse=True):
        for candidate in sorted(os_dir.glob('applelogo*.im4p')):
            logo = candidate
            break
        if logo:
            break
    if logo is not None:
        print(f'boot logo: {logo.name}')
        done = subprocess.run(['python3', root / 'scripts/prepare-boot-logo.py', str(logo),
                               str(output / 'BootLogo.h')], capture_output=True, text=True)
        if done.returncode != 0:
            tail = (done.stdout + done.stderr).strip().splitlines()[-2:]
            print('boot logo: prepare-boot-logo 拒绝该 logo（' + (tail[-1] if tail else '') + '），改用空表')
            logo = None
    if logo is None:
        print('boot logo: 未找到 applelogo*.im4p，生成空 logo 表')
        (output / 'BootLogo.h').write_text(
            '#pragma once\n'
            '#define BOOT_LOGO_WIDTH 0\n'
            '#define BOOT_LOGO_HEIGHT 0\n'
            '#define BOOT_LOGO_X 0\n'
            '#define BOOT_LOGO_Y 0\n'
            'static const unsigned char boot_logo[] = {0};\n')
    source = root / 'drivers/BootProgress'
    # BootProgress.c, plus RamoopsLog.c (the persistent ramoops log and the timed warm reset: pagani-ramoops,
    # pagani-reset-after, pagani-panic-reset), GunyahWdog.c (pagani-wdog: the hypervisor watchdog that resets a hung
    # kernel; it logs through RamoopsLog) and UfsLog.c (sheng-log: RamoopsLog's snapshots on UFS, the strong boot_log_export_put)
    # when the driver tree has them; all run on the early, IRQ and panic paths.
    names = ['BootProgress']
    if (source / 'RamoopsLog.c').is_file():
        names.append('RamoopsLog')
        for extra in ('GunyahWdog',):   # UfsLog 依赖 NativeUfs，27 分支不编
            if (source / f'{extra}.c').is_file():
                names.append(extra)
    for name in ('RamoopsLog', 'GunyahWdog', 'UfsLog'):
        (output / f'{name}.o').unlink(missing_ok=True)
    objects = []
    for name in names:
        obj = output / f'{name}.o'
        command = compile_command(record, source / f'{name}.c', obj)
        # Bootstrap records disable the hooks; this object supplies their enabled implementation.
        args = iter(command)
        command = []
        for value in args:
            if value == '-D':
                define = next(args)
                if not define.startswith(('XNU_BOOT_PROGRESS=', 'XNU_EARLY_BOOT_PROGRESS=')):
                    command += [value, define]
            elif not value.startswith(('-DXNU_BOOT_PROGRESS=', '-DXNU_EARLY_BOOT_PROGRESS=')):
                command.append(value)
        command += ['-DXNU_BOOT_PROGRESS=1', '-DXNU_EARLY_BOOT_PROGRESS=1',
                    '-ffreestanding', '-fno-builtin', '-fno-stack-protector', '-mgeneral-regs-only', '-fno-jump-tables',
                    '-I' + str(root / 'drivers/PaganiDarwinBoot/DarwinBootPkg/Driver'), '-I' + str(output)]
        subprocess.run(command, cwd=record['directory'], check=True)
        objects.append(obj)
    # 27 分支兜底：以下符号在 24A446 的组件里可能缺失（corecrypto 变体、RamoopsLog 未编入等），
    # 用弱定义补齐，保证链接成立；有强定义时它们会被忽略。
    fallback_src = output / 'LinkFallbacks.c'
    fallback_src.write_text(
        'typedef unsigned long long u64;\n'
        '__attribute__((weak)) void boot_progress_trace(const char *text) { (void)text; }\n'
        '__attribute__((weak)) void boot_progress_trace_values(const char *label, u64 a, u64 b) '
        '{ (void)label; (void)a; (void)b; }\n'
        '__attribute__((weak)) void source_corecrypto14_original(void) {}\n'
        '__attribute__((weak)) void source_corecrypto14_start_once(void) {}\n')
    fallback_obj = output / 'LinkFallbacks.o'
    fb_cmd = compile_command(record, fallback_src, fallback_obj)
    fb_cmd = [c for c in fb_cmd if not c.startswith(('-DXNU_BOOT_PROGRESS=', '-DXNU_EARLY_BOOT_PROGRESS='))]
    fb_cmd += ['-DXNU_BOOT_PROGRESS=1', '-DXNU_EARLY_BOOT_PROGRESS=1',
               '-ffreestanding', '-fno-builtin', '-fno-stack-protector', '-mgeneral-regs-only',
               '-fno-jump-tables', '-I' + str(root / 'drivers/PaganiDarwinBoot/DarwinBootPkg/Driver'),
               '-I' + str(output)]
    subprocess.run(fb_cmd, cwd=record['directory'], check=True)
    objects.append(fallback_obj)

    entry = output / 'Entry.o'
    subprocess.run(['xcrun', 'clang', '-target', 'arm64-apple-ios17.0', '-c', source / 'Entry.S', '-o', entry], check=True)
    for path in (*objects, entry):
        if struct.unpack('<4I', path.read_bytes()[:16])[:2] != (0xfeedfacf, 0x100000c) or struct.unpack('<4I', path.read_bytes()[:16])[2] & 0xFFFFFF not in (0, 2) or struct.unpack('<4I', path.read_bytes()[:16])[3] != 1:
            raise SystemExit(f'{path}: expected ordinary ARM64 Mach-O object')
    for obj in objects:
        undefined = subprocess.check_output(['xcrun', 'nm', '-u', obj], text=True)
        if any(name in undefined for name in ('_memset', '_memcpy', '_bzero', 'stack_chk', 'chkstk')):
            raise SystemExit(f'{obj.name}: early console unexpectedly depends on a compiler runtime helper: ' + undefined)
        assembly = subprocess.check_output(['llvm-objdump', '-d', '--no-show-raw-insn', '--no-leading-addr', obj], text=True)
        if re.search(r'\b(?:[qds][0-9]+|v[0-9]+\.[0-9a-z]+)\b', assembly):
            raise SystemExit(f'{obj.name}: early/IRQ console unexpectedly uses FP/SIMD registers')
    archive = output / 'libBootProgress.a'
    archive.unlink(missing_ok=True)
    subprocess.run(['xcrun', 'ar', 'rcs', archive, *objects, entry], check=True)
    print(archive)


if __name__ == '__main__':
    main()
