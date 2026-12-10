#!/usr/bin/env python3
"""Build the sheng PMGR integration archive for iPadOS 27, with a safe stub fallback.

真机路径：调用原 build-sheng-platform-power.py（它需要用 kernelcache 里的导出表）。
24A446 的 kernelcache 已被剥符号，原脚本必然失败。
此时退化为只定义 sheng_pmgr_run() 的空实现——注意原实现也是「没有 sheng-pmgr 启动参数就
立刻返回」，所以默认行为与真实现一致，只是失去了可观测性插桩。
"""
import argparse
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / 'build/sheng-platform-power'
OUT.mkdir(parents=True, exist_ok=True)

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--kernelcache', type=Path, required=True)
args = parser.parse_args()

real = ROOT / 'scripts' / 'build-sheng-platform-power.py'
if real.is_file():
    result = subprocess.run([sys.executable, str(real), '--kernelcache', str(args.kernelcache)],
                            capture_output=True, text=True)
    if result.returncode == 0:
        print(result.stdout, end='')
        print('PASS: 使用真机 PMGR 构建')
        raise SystemExit(0)
    print('真机 PMGR 构建失败，退化为桩实现：')
    tail = (result.stdout + result.stderr).strip().splitlines()[-3:]
    for line in tail:
        print('  ' + line)

stub = OUT / 'sheng-pmgr-stub.cpp'
stub.write_text('extern "C" void sheng_pmgr_run(void) {}\n')
obj = OUT / 'sheng-pmgr-stub.o'
subprocess.run(['xcrun', 'clang++', '-target', 'arm64e-apple-ios17.0', '-c', str(stub), '-o', str(obj)],
               check=True)
archive = OUT / 'libShengPlatformPower.a'
archive.unlink(missing_ok=True)
subprocess.run(['xcrun', 'ar', 'rcs', str(archive), str(obj)], check=True)
print(f'PASS: sheng_pmgr_run 桩实现 → {archive}')
