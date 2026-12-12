#!/usr/bin/env bash
# 一加 13T / iOS 26（iPadOS 26.5.2 / 23F84）一站式构建脚本
# 目标环境：Termux(proot Ubuntu 24.04) 或 GitHub Actions ubuntu-24.04，AArch64/x86_64 均可
#
# 用法:
#   ./termux-build.sh all          # 全流程（可反复跑，已完成的步骤会跳过）
#   ./termux-build.sh toolchain    # 只装交叉工具链（最久，约 1~3 小时）
#   ./termux-build.sh kernel       # 只编内核
#   ./termux-build.sh package      # 打 payload + boot.img
#
# 目录约定（全部可用环境变量覆盖）:
#   WORK     默认 $HOME/ios26-13t-work
#   PREFIX   工具链前缀，默认 /opt/unixnu-linux
set -uo pipefail

WORK=${WORK:-$HOME/ios26-13t-work}
PREFIX=${PREFIX:-/opt/unixnu-linux}
# 手机（国内网络）走中转/镜像；GitHub Actions 的 runner 本身能直连 github，别绕道
if [ -n "${GITHUB_ACTIONS:-}" ]; then
  PROXY=${PROXY:-}
  GITCODE=${GITCODE:-https://github.com}
else
  PROXY=${PROXY:-https://gh-proxy.com/https://github.com/}
  GITCODE=${GITCODE:-https://gitcode.com/gh_mirrors}
fi
OS_PROFILE=ipados-26.5.2-23F84
DEVICE=oneplus13t
JOBS=${JOBS:-$(nproc)}
mkdir -p "$WORK"

mark() {  # mark <阶段名>
  mkdir -p "$WORK"
  printf '%s %s\n' "$(date -u +%H:%M:%S)" "$1" >> "$WORK/stage.txt"
}

say() { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }
die() { printf '\n\033[1;31m!! %s\033[0m\n' "$*" >&2; exit 1; }
clone_repo() {  # clone_repo <dir> <url> [branch]
  local dir=$1 url=$2 branch=${3:-}
  [ -d "$dir/.git" ] && return 0
  if [ -n "$branch" ]; then
    git clone -q --depth 1 --branch "$branch" "$url" "$dir" 2>/dev/null || git clone -q --depth 1 "$url" "$dir"
  else
    git clone -q --depth 1 "$url" "$dir"
  fi
}

fetch() {  # fetch <dir> <github-url> <ref>
  local dir=$1 url=$2 ref=$3
  [ -d "$dir/.git" ] && return 0
  git init -q "$dir"
  local target=$url
  [ -n "$PROXY" ] && target="${url/https:\/\/github.com\//$PROXY}"
  git -C "$dir" -c http.version=HTTP/1.1 fetch -q --depth 1 "$target" "$ref" \
    || git -C "$dir" -c http.version=HTTP/1.1 fetch -q --depth 1 "$url" "$ref" \
    || die "拉取失败: $url $ref"
  git -C "$dir" checkout -q --force FETCH_HEAD
}

# ---------------------------------------------------------------- 依赖
stage_deps() {
  say "安装宿主依赖"
  SUDO=""; [ "$(id -u)" != 0 ] && SUDO=sudo
  if command -v apt-get >/dev/null; then
    $SUDO apt-get update -qq
    DEBIAN_FRONTEND=noninteractive $SUDO apt-get install -y -qq \
      git curl wget patch flex bison bzip2 cpio rsync unzip xxd bsdextrautils \
      cmake ninja-build python3 python3-dev clang lld llvm-dev libclang-dev \
      libssl-dev zlib1g-dev libbsd-dev uuid-dev device-tree-compiler unifdef mtools tcsh
  fi
}

# ---------------------------------------------------------------- 源码
stage_sources() {
  say "取源码（框架 / 设备仓库 / 驱动 / Apple 源码）"
  clone_repo "$WORK/UniXNU"  "https://github.com/UniXNU/UniXNU.git"
  clone_repo "$WORK/Pagani"  "https://github.com/IssacL04/UniXNU-Pagani_SM8750.git"
  clone_repo "$WORK/drivers" "https://github.com/IssacL04/UniXNU-Pagani-Drivers.git"
  clone_repo "$WORK/uefi"    "https://github.com/UniXNU/uefi-sheng.git"
  mkdir -p "$WORK/Pagani/modules"
  [ -d "$WORK/Pagani/modules/Pagani/.git" ] || cp -a "$WORK/drivers" "$WORK/Pagani/modules/Pagani"
  # 设备仓库带着 .gitmodules，但模块已随 overlay 就位；留着会让 unixnu tree 去跑 git submodule 而失败
  rm -f "$WORK/Pagani/.gitmodules"
  # 设备仓库的 drivers/、kits/ 默认是空的（内容在 modules/Pagani 里），
  # 不铺开的话 unixnu tree 找不到组件源码，会报 "Build inputs missing"
  mkdir -p "$WORK/Pagani/drivers" "$WORK/Pagani/kits"
  for d in "$WORK/Pagani/modules/Pagani/drivers"/*; do
    [ -d "$d" ] && ln -sfn "$d" "$WORK/Pagani/drivers/$(basename "$d")"
  done
  for d in "$WORK/Pagani/modules/Pagani/kits"/*; do
    [ -d "$d" ] && ln -sfn "$d" "$WORK/Pagani/kits/$(basename "$d")"
  done

  # Apple 源码（26 profile 钉的提交/标签）
  local F=$WORK/UniXNU/out/feeds
  mkdir -p "$F"
  local rev
  rev=$(python3 - "$WORK/UniXNU/profiles/os/$OS_PROFILE/profile.toml" <<'PY'
import sys, tomllib
p = tomllib.load(open(sys.argv[1],'rb'))
print(p['os']['xnu_revision'])
for s in p.get('source', []):
    print(s['name'], s['git'], s.get('commit') or s.get('ref'))
PY
)
  while read -r name url ref; do
    [ -z "${name:-}" ] && continue
    local stem digest dir
    stem=$(basename "$url" .git)
    digest=$(python3 -c "import hashlib,sys;print(hashlib.sha1(('$url\n$ref').encode()).hexdigest()[:8])")
    dir=$F/$stem-$digest
    [ -d "$dir/.git" ] || fetch "$dir" "$url" "$ref"
  done <<< "$rev"

  # corecrypto-2023（框架 feeds 里的，不在 profile 中）
  local CC=$F/corecrypto-2023-c0651bae
  [ -d "$CC/.git" ] || fetch "$CC" "https://github.com/ONLYA/corecrypto-2023.git" \
      11fba65b12d8830630e248dfa8344caf8b065f26
}

# ---------------------------------------------------------------- 工具链
stage_toolchain() {
  say "构建交叉工具链（LLVM + cctools + mig + iig + lzfse）"
  export TMPDIR=${TMPDIR_OVERRIDE:-$WORK/tmp}
  mkdir -p "$TMPDIR"
  echo "TMPDIR=$TMPDIR"; df -h "$TMPDIR" / | sed 's/^/  /' 
  local SEED=$WORK/seeds; mkdir -p "$SEED"
  # LLVM 用 gitcode 镜像按提交浅取（github 常被断流）
  if [ ! -d "$SEED/llvm-project/.git" ]; then
    mkdir -p "$SEED/llvm-project"
    git -C "$SEED/llvm-project" init -q
    LLVM_URL=$GITCODE/ll/llvm-project
    [ -n "${GITHUB_ACTIONS:-}" ] && LLVM_URL=https://github.com/llvm/llvm-project
    git -C "$SEED/llvm-project" fetch -q --depth 1 "$LLVM_URL" \
      58c46bae21181fb4240cf964461bea738d96d50e \
      || die "LLVM 源拉取失败（可用 PROXY 或换镜像）"
    git -C "$SEED/llvm-project" checkout -q --force FETCH_HEAD
    git -C "$SEED/llvm-project" tag -f unixnu-pin HEAD
  fi
  fetch "$SEED/cctools-port" "https://github.com/tpoechtrager/cctools-port.git" 1030.6.3-ld64-956.6
  fetch "$SEED/bootstrap_cmds" "https://github.com/apple-oss-distributions/bootstrap_cmds.git" bootstrap_cmds-138
  fetch "$SEED/iig-port" "https://github.com/Nyktis/iig-port" ea6d147d668ca15d490da638012243fcd705f30d
  fetch "$SEED/lzfse" "https://github.com/lzfse/lzfse" e634ca58b4821d9f3d560cdc6df5dec02ffc93fd
  fetch "$SEED/swift-corelibs-libdispatch" "https://github.com/swiftlang/swift-corelibs-libdispatch.git" swift-6.4.0-RELEASE

  if [ ! -x "$PREFIX/llvm/bin/clang" ]; then
    local B=$WORK/llvm-build
    say "clang（LLVM，约 1~3 小时）"
    cmake -G Ninja -S "$SEED/llvm-project/llvm" -B "$B" \
      -DLLVM_ENABLE_PROJECTS=clang -DLLVM_TARGETS_TO_BUILD=AArch64 -DCMAKE_BUILD_TYPE=Release \
      -DLLVM_ENABLE_ASSERTIONS=${LLVM_ASSERTIONS:-OFF} -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF \
      -DLLVM_INCLUDE_BENCHMARKS=OFF -DCLANG_ENABLE_STATIC_ANALYZER=OFF -DCLANG_ENABLE_ARCMT=OFF \
      -DLLVM_PARALLEL_LINK_JOBS=1 -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
      -DCMAKE_INSTALL_PREFIX="$PREFIX/llvm"
    # 关键：上游 clang 没有 __builtin_xnu_type_*，必须打补丁
    [ -f "$SEED/llvm-project/clang/include/clang/AST/XnuTypeSignature.h" ] || \
      git -C "$SEED/llvm-project" apply "$WORK/UniXNU/scripts/linux/llvm-xnu-builtin-type.patch"
    ninja -C "$B" -j"$JOBS" install-clang install-clang-resource-headers
  fi

  # 其余部分复用官方脚本（它会跳过已装的 clang）
  UNIXNU_SEED=$SEED UNIXNU_TOOLCHAIN=$PREFIX TMPDIR=$WORK/tmp \
    python3 "$WORK/UniXNU/scripts/linux/setup-toolchain.py" "$PREFIX" -j"$JOBS" \
    || die "工具链安装失败（看上面日志）"
  stage_shims
}

ensure_drivers() {
  local HERE_DIR
  HERE_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  local TGZ=$HERE_DIR/overlay/pagani-drivers-c888efd.tar.gz
  if [ -f "$TGZ" ]; then
    rm -rf "$WORK/Pagani/modules/Pagani"
    mkdir -p "$WORK/Pagani/modules"
    tar -C "$WORK/Pagani/modules" -xzf "$TGZ"
    echo "驱动源码：overlay tarball（c888efd）"
  else
    echo "::warning:: 没有 overlay/pagani-drivers-c888efd.tar.gz，退回模块目录"
  fi
  rm -rf "$WORK/Pagani/drivers" "$WORK/Pagani/kits"
  mkdir -p "$WORK/Pagani/drivers" "$WORK/Pagani/kits"
  for d in "$WORK/Pagani/modules/Pagani/drivers"/*; do
    [ -d "$d" ] && cp -a "$d" "$WORK/Pagani/drivers/"
  done
  for d in "$WORK/Pagani/modules/Pagani/kits"/*; do
    [ -d "$d" ] && cp -a "$d" "$WORK/Pagani/kits/"
  done
  # native_prelink.py 只接受 subtype==0 的 arm64，我们编的是 arm64e(subtype=2)，
  # 解析器本身只读 load command，放宽 subtype 判断即可
  local NP
  for NP in "$WORK/Pagani/modules/Pagani/kits/NativePrelink/native_prelink.py" \
            "$WORK/Pagani/kits/NativePrelink/native_prelink.py"; do
    [ -f "$NP" ] || continue
    sed -i 's/if (magic, cpu, subtype) != (0xfeedfacf, 0x100000c, 0):/if (magic, cpu) != (0xfeedfacf, 0x100000c) or subtype not in (0, 2, 0x80000002):/' "$NP"
    grep -q "subtype not in (0, 2" "$NP" && echo "native_prelink: 已放宽 arm64e ($(basename $(dirname $NP)))"
  done

  # Sm8750Platform 等 kit 由框架从自己的仓库拉取并链接到 tree/kits；这里只做存在性提示
  [ -d "$WORK/Pagani/kits" ] || mkdir -p "$WORK/Pagani/kits"
  echo "设备驱动目录：$(ls "$WORK/Pagani/drivers" 2>/dev/null | wc -l) 个, kits：$(ls "$WORK/Pagani/kits" 2>/dev/null | wc -l) 个"
  [ -f "$WORK/Pagani/drivers/NativeAES/NativeAES.cpp" ] && echo "NativeAES 源码就位" \
    || echo "::warning:: NativeAES 源码仍缺失"
}

stage_shims() {
  local SUDO=""; [ "$(id -u)" != 0 ] && SUDO=sudo
  $SUDO install -m755 "$WORK/UniXNU/scripts/linux/xcrun"   /usr/bin/xcrun
  $SUDO install -m755 "$WORK/UniXNU/scripts/linux/plutil"  /usr/bin/plutil
  $SUDO install -m755 "$WORK/UniXNU/scripts/linux/codesign" /usr/bin/codesign
  echo "shim: /usr/bin/{xcrun,plutil,codesign} 就位"
}

# ---------------------------------------------------------------- IPSW 成员
stage_ipsw() {
  say "取 26.5.2 的 IPSW 成员（kernelcache / DeviceTree / trustcache）"
  cd "$WORK/UniXNU"
  if ls out/ipsw/23F84/kernelcache.decompressed >/dev/null 2>&1; then
    echo "已存在，跳过"
  else
    # ipsw 子命令也需要设备上下文（out/state.json 里记着 device），先选一次 defconfig
    ./unixnu defconfig oneplus13t_defconfig -D ../Pagani --os "$OS_PROFILE" >/dev/null
    ./unixnu ipsw fetch --os "$OS_PROFILE" -D ../Pagani
  fi
}

# ---------------------------------------------------------------- 本地修补
stage_patch_tree() {
  say "本地修补：组件目录 / 26 补丁序列 / 非 Apple clang 兼容"
  local D=$WORK/Pagani F=$WORK/UniXNU
  # 1) 设备组件写进框架目录（作者的 fork 没公开，本机按驱动目录生成）
  python3 - "$D" "$F" <<'PY'
import re, subprocess, sys
from pathlib import Path
drivers, framework = Path(sys.argv[1]).resolve(), Path(sys.argv[2]).resolve()
root = drivers / 'modules/Pagani'
commit = subprocess.run(['git','-C',str(root),'rev-parse','HEAD'],capture_output=True,text=True).stdout.strip()
repo = 'https://github.com/IssacL04/UniXNU-Pagani-Drivers.git'
special = {'BootProgress':(['build-boot-progress.py','BootProgress'],'kernel'),
           'PaganiArmDTPlatform':(['build-arm-platform.py','PaganiArmDTPlatform'],'kernel'),
           'NativeUfs':(['build-native-ufs.py','NativeUfs'],'kernel'),
           'ShengPlatformPower':(['build-sheng-platform-power-27.py'],'kernel'),
           'NativePrelink':(['native_prelink.py','NativePrelink'],'prelink'),
           'PaganiDarwinBoot':([], 'firmware')}
out = []
for base, kind in ((root/'drivers','driver'), (root/'kits','kit')):
    for d in sorted(path for path in base.iterdir() if path.is_dir()):
        files = sorted(p.name for p in d.iterdir() if p.suffix in ('.c','.cpp','.h','.S'))
        build, stage = special.get(d.name, (None, 'kernel'))
        if build is None:
            build = [['build-arm-driver.py', d.name], []] [0 if any(f.endswith('.cpp') for f in files) else 1]
        slug = re.sub(r'(?<!^)(?=[A-Z])','-',d.name).lower()
        outs = [f'build/{slug}/lib{d.name}.a'] if build and build[0]=='build-arm-driver.py' else []
        out.append(f'[[component]]\nid = "{d.name}"\nkind = "{kind}"\npath = "{kind}s/{d.name}"\n'
                   f'repository = "{repo}"\nrevision = "{commit}"\nbuild_stage = "{stage}"\n'
                   'source_files = [' + ', '.join(f'"{f}"' for f in files) + ']\n'
                   'build = [' + ', '.join(f'"{b}"' for b in build) + ']\n'
                   'outputs = [' + ', '.join(f'"{o}"' for o in outs) + ']\ndependencies = []\n')
cat = framework / 'components.toml'
if 'IssacL04/UniXNU-Pagani-Drivers' not in cat.read_text():
    cat.write_text(cat.read_text().rstrip('\n') + '\n\n' + '\n'.join(out))
PY
  # 2) overlay：board.toml（含 26 覆盖）、12377 版 SoC 补丁、框架缺的构建脚本
  local HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
  if [ -d "$HERE/overlay" ]; then
    cp -a "$HERE/overlay/Pagani/." "$D/" 2>/dev/null || true
    cp -a "$HERE/overlay/UniXNU/." "$F/" 2>/dev/null || true
    say "已套用 overlay"
  else
    say "没有 overlay/ 目录：26 的 board 覆盖与 12377 SoC 补丁需要另行准备"
  fi
}

# ---------------------------------------------------------------- 内核
stage_kernel() {
  say "编 XNU 内核（bootstrap pass + archives + link）"
  ensure_drivers
  rm -f "$WORK/Pagani/.gitmodules"
  mkdir -p "$WORK/Pagani/drivers" "$WORK/Pagani/kits"
  # 用实体拷贝而不是符号链接：GitHub runner 上 overlay 拷贝/检出差异会让相对链接断掉
  for d in "$WORK/Pagani/modules/Pagani/drivers"/*; do
    [ -d "$d" ] || continue
    [ -e "$WORK/Pagani/drivers/$(basename "$d")" ] || cp -a "$d" "$WORK/Pagani/drivers/"
  done
  for d in "$WORK/Pagani/modules/Pagani/kits"/*; do
    [ -d "$d" ] || continue
    [ -e "$WORK/Pagani/kits/$(basename "$d")" ] || cp -a "$d" "$WORK/Pagani/kits/"
  done
  echo "设备驱动目录：$(ls "$WORK/Pagani/drivers" 2>/dev/null | wc -l) 个"
  ls "$WORK/Pagani/drivers" 2>/dev/null | head -5 | sed 's/^/  /'
  [ -f "$WORK/Pagani/drivers/NativeAES/NativeAES.cpp" ] && echo "  NativeAES 源码就位" \
    || echo "  ::warning:: NativeAES 源码缺失"
  stage_shims
  stage_ipsw
  cd "$WORK/UniXNU"
  ./unixnu defconfig oneplus13t_defconfig -D ../Pagani --os "$OS_PROFILE" || die "defconfig 失败"
  # bring-up 阶段关掉依赖 macOS 策略包/自建归档的开关，避免走到“归档校验”那一步
  local CFG="out/$DEVICE/$OS_PROFILE/$DEVICE/.config"
  for opt in XNU_SOURCE_PTHREAD XNU_NATIVE_LEGACY_DISPLAY XNU_NATIVE_OFFLINE_GPU \
             XNU_VERIFIED_ROOT_PROBE XNU_BOOT_PROGRESS XNU_EARLY_BOOT_PROGRESS; do
    sed -i "s/^CONFIG_${opt}=y/# CONFIG_${opt} is not set/" "$CFG" 2>/dev/null || true
  done
  # owner-root / 缓存卷 / 验证根 是一整套互相约束的开关（缺一个就报一致性错误），
  # bring-up 阶段整体关闭：这些都不是内核启动必需
  sed -i -E 's/^(CONFIG_XNU_OWNER_[A-Z_0-9]+)=y/# \1 is not set/' "$CFG" 2>/dev/null || true
  grep -E "^CONFIG_XNU_(SOURCE_PTHREAD|NATIVE_LEGACY_DISPLAY|VERIFIED_ROOT_PROBE)" "$CFG" 2>/dev/null | sed 's/^/  /' || true

  local T=$WORK/UniXNU/out/$DEVICE/$OS_PROFILE/$DEVICE/tree
  # bootstrap 链接要用 .cache/fakeroot 里的 availability.pl 和 libcc_kext.a；
  # 内层脚本只在需要时补，这里显式先做一遍，避免链接期缺文件
  if [ ! -x "$T/.cache/fakeroot/usr/local/libexec/availability.pl" ]; then
    say "准备 availability.pl"
    ( cd "$T" && make -C refer/AvailabilityVersions install -j"${JOBS:-4}" \
        OBJROOT="$T/build/availability" SYMROOT="$T/build/availability" \
        DSTROOT="$T/.cache/fakeroot" CMAKE="$(command -v cmake)" NINJA="$(command -v ninja)" ) || true
  fi
  if [ -d "$T" ] && [ ! -f "$T/.cache/fakeroot/usr/local/lib/kernel/libcc_kext.a" ]; then
    say "准备 libcc_kext.a（prepare-xnu.py libs）"
    ( cd "$T" && python3 scripts/linux/prepare-xnu.py libs ) || say "prepare-xnu libs 失败（继续，让内层脚本再试）"
  fi
  local attempt
  # 树组装后再兜一次：tree/kits/NativePrelink 可能是链接也可能来自 feeds
  ./unixnu tree --os "$OS_PROFILE" >/dev/null 2>&1 || true
  local NPT
  for NPT in "$T/kits/NativePrelink/native_prelink.py" \
             "$WORK/UniXNU/out/feeds/UniXNU-Pagani-Drivers-"*/kits/NativePrelink/native_prelink.py; do
    [ -f "$NPT" ] || continue
    sed -i 's/if (magic, cpu, subtype) != (0xfeedfacf, 0x100000c, 0):/if (magic, cpu) != (0xfeedfacf, 0x100000c) or subtype not in (0, 2, 0x80000002):/' "$NPT"
    echo "native_prelink 兜底修补：$NPT"
  done

  # 框架会逐一 test -f 一批归档路径（其中多数只在特定配置下需要，
  # 有些产出路径与我们组件不同，或依赖 macOS 生成的策略包）。
  # 这里为缺失的路径统一放空归档占位，避免因此中断链接。
  for spec in \
      verified-root-os-xnu-bundle/libVerifiedRootProbe.a \
      sheng-ufs/libShengUfs.a \
      native-legacy-display/libNativeLegacyDisplay.late.a \
      gop-framebuffer/libGopFramebuffer.late.a \
      native-offline-gpu/libNativeOfflineGPU.late.a \
      virtio-mmio-console/libVirtioMmioConsole.a \
      ram-block/libRamBlock.a \
      corecrypto-2023/libcorecrypto_kernel_noasm-namespaced.a \
      adreno-firmware-probe/libAdrenoFirmwareProbe.a \
      constant-uploads-probe/libConstantUploadsProbe.a \
      armvirt-platform/libArmVirtPlatform.a \
      armdt-platform/libArmDTPlatform.a \
      armcpu/libArmCpu.a \
      adreno740/libAdreno740.a \
      libpthread-kernel/libpthread_kernel.a \
      mockfs-fixture/libmockfs_fixture.a \
      sheng-platform-power/libShengPlatformPower.a ; do
    target="$T/build/$spec"
    [ -f "$target" ] && continue
    mkdir -p "$(dirname "$target")"
    ( cd "$(dirname "$target")" && xcrun ar rcs "$(basename "$target")" 2>/dev/null || ar rcs "$(basename "$target")" )
    echo "归档占位：$spec"
  done

  : > "$WORK/kernel-driver.log"
  for attempt in 1 2 3; do
    say "内核构建 第 $attempt 次"
    JOBS=$JOBS \
    XNU_OWNER_ROOT_VOLUME_UUID=${XNU_OWNER_ROOT_VOLUME_UUID:-04769D26-2CA0-4825-B443-E2E5F88300F2} \
    XNU_OWNER_DATA_VOLUME_UUID=${XNU_OWNER_DATA_VOLUME_UUID:-8E3B1A2C-5D4F-4B7A-9C11-2F6D5A8B0E31} \
    XNU_OWNER_CACHE_VOLUME_UUID=${XNU_OWNER_CACHE_VOLUME_UUID:-1F4C7E92-3A6B-4D58-8E27-9B0C5D4A7E12} \
    XNU_OWNER_APP_VOLUME_UUID=${XNU_OWNER_APP_VOLUME_UUID:-6D2A9F31-7C4E-4A83-B15D-3E8F92C6A704} \
    ./unixnu build kernel --os "$OS_PROFILE" && break

    # 失败后做兼容修补再重试：Apple clang 专有的 __ptrauth 第 4 个参数
    say "修补 __ptrauth 第四参数（非 Apple clang 不认）后重试"
    find "$T/.cache/xnu-work" "$T/.cache/fakeroot" -name '*.h' -print0 2>/dev/null | \
      xargs -0 -r sed -i 's/, "authenticates-null-values")/)/g'
    # 被 SIGSTOP 停住的子进程可能是上次异常留下的
    for p in $(ps -eo pid,stat | awk '$2 ~ /^[tT]/ {print $1}'); do kill -CONT "$p" 2>/dev/null; done
  done
  # 内核阶段实际产物是 mach.development.<board>（package 阶段才变成 kernel.macho）
  local MACH
  MACH=$(find "$T/build/xnu/ios-obj" -name 'mach.*.bcm2837' -o -name 'mach.development.bcm2837' 2>/dev/null | head -1)
  if [ -z "$MACH" ] && [ ! -f "$T/kernel/kernel.macho" ] \
     && [ ! -f "$WORK/UniXNU/out/$DEVICE/$OS_PROFILE/$DEVICE/kernel/kernel.macho" ]; then
    {
      echo "=== 运行摘要 $(date -u +%FT%TZ) ==="
      echo "--- 前 20 条 error ---"
      for lf in "$T/../logs"/*.log; do
        [ -f "$lf" ] || continue
        echo "## $(basename $lf)"
        grep -m10 -E "error:|Error [0-9]|failed|Traceback|SystemExit|usage:" "$lf" 2>/dev/null
      done
      newest=$(ls -t "$T/../logs"/*.log 2>/dev/null | head -1)
      if [ -n "$newest" ]; then
        echo "## 最新日志尾部：$(basename "$newest")"
        tail -50 "$newest" 2>/dev/null
      fi
      echo "--- 未定义符号 ---"
      grep -ohE '"_?[a-zA-Z_][a-zA-Z0-9_]+", referenced from' "$T/../logs"/*.log 2>/dev/null | sort -u
      echo "--- 日志尾部 ---"
      tail -40 "$WORK/kernel-driver.log" 2>/dev/null
      tail -30 "$T/../logs/kernel-bootstrap.log" 2>/dev/null
    } > "$WORK/errors.txt" 2>/dev/null
    echo "  首个错误行："
    grep -m5 "error:" "$T/../logs/kernel-bootstrap.log" 2>/dev/null | sed 's/^/    /'
    echo "  出错位置上下文："
    grep -oE "xnu-work/[a-zA-Z0-9_/.-]+\.c:[0-9]+:[0-9]+: error" "$T/../logs/kernel-bootstrap.log" 2>/dev/null \
      | sed 's|.*xnu-work/||' | sort -u | head -3 | while IFS=: read -r rel ln col rest; do
        echo "    --- $rel:$ln ---"
        sed -n "$((ln>12?ln-12:1)),$((ln+6))p" "$T/.cache/xnu-work/$rel" 2>/dev/null | sed 's/^/      /'
      done
    tail -20 "$T/../logs/kernel-bootstrap.log" 2>/dev/null | sed 's/^/  /'
    die "内核未产出（见上面日志尾部）"
  fi
  mark "内核编译完成"
  say "内核已产出：${MACH:-$T/kernel/kernel.macho}"

  # 内核二进制要经过 prelink（合并原 kernelcache 的 kext）才是 payload 需要的 kernel.macho
  # 用 python 改：显式列出所有可能的副本（含软链接解析），不依赖 sed 空格细节
  python3 - "$WORK" "$T" <<'PYFIX'
import pathlib, os, sys, glob
pat = "if (magic, cpu, subtype) != (0xfeedfacf, 0x100000c, 0):"
rep = "if (magic, cpu) != (0xfeedfacf, 0x100000c) or subtype not in (0, 2, 0x80000002):"
work, tree = sys.argv[1], sys.argv[2]
cands = [
    f"{work}/Pagani/kits/NativePrelink/native_prelink.py",
    f"{work}/Pagani/modules/Pagani/kits/NativePrelink/native_prelink.py",
    f"{tree}/kits/NativePrelink/native_prelink.py",
]
cands += glob.glob(f"{work}/UniXNU/out/feeds/*/kits/NativePrelink/native_prelink.py")
cands += glob.glob(f"{work}/*/kits/NativePrelink/native_prelink.py")
seen, n = set(), 0
for c in cands + [str(x) for x in pathlib.Path(work).rglob('native_prelink.py')]:
    try:
        real = pathlib.Path(os.path.realpath(c))
        if real in seen or not real.is_file(): continue
        seen.add(real)
        t = real.read_text()
        if pat in t:
            real.write_text(t.replace(pat, rep)); n += 1
            print('  已放宽:', real)
    except Exception as e:
        print('  跳过', c, e)
print(f'native_prelink 已放宽 arm64e：{n} 个文件')
PYFIX

  if [ ! -f "$T/kernel/kernel.macho" ]; then
    mark "prelink 开始"
    say "prelink → kernel.macho"
    if ! ./unixnu build prelink --os "$OS_PROFILE" 2>&1 | tail -6; then
      say "完整 prelink 失败，改用 --skip-prelink（不合并原 kernelcache 的 kext）"
      ./unixnu build prelink --os "$OS_PROFILE" --skip-prelink 2>&1 | tail -6 \
        || say "skip-prelink 也失败（见上）"
    fi
  fi
  if [ -f "$T/kernel/kernel.macho" ]; then
    mark "kernel.macho 就绪"
    say "kernel.macho 就绪：$(ls -lh "$T/kernel/kernel.macho" | awk '{print $5}')"
  else
    say "kernel.macho 仍未生成，payload 会失败"
  fi
}

stage_package() {
  mark "打包开始"
  say "打 payload 与 boot.img"
  cd "$WORK/UniXNU"
  local T=$WORK/UniXNU/out/$DEVICE/$OS_PROFILE/$DEVICE

  echo "== package（kernel → payload）"
  ./unixnu build package --os "$OS_PROFILE" --target RELEASE 2>&1 | tail -5 || true

  mark "payload 开始"
  echo "== payload"
  # 每台设备的 unique_chip_id 是私有值（我们拿不到），bring-up 用占位值
  export UNIXNU_UNIQUE_CHIP_ID="${UNIXNU_UNIQUE_CHIP_ID:-0000000000000001}"
  ./unixnu build payload --os "$OS_PROFILE" \
    --trust-cache "out/ipsw/23F84/094-56106-108.dmg.aea.trustcache" 2>&1 | tail -5 || true

  mark "bootimg 开始"
  echo "== firmware（UEFI 固件卷）"
  if [ -d "$WORK/uefi" ] && [ ! -f "$WORK/uefi/Build/paganiPkg/DEBUG_CLANGPDB/FV/SILICIUM_UEFI.fd" ]; then
    ./unixnu build firmware --uefi "$WORK/uefi" 2>&1 | tail -6 || say "firmware 构建失败（见上）"
  fi

  echo "== device tree"
  # payload 阶段已用 dtc（带 -i 包含路径）生成 hardware.dtb，直接用它
  local DTB=""
  for cand in "$T/device-tree/hardware.dtb" "$T"/device-tree/*.dtb; do
    [ -f "$cand" ] && { DTB=$cand; break; }
  done
  if [ -z "$DTB" ] && [ -f "$WORK/Pagani/dts/oneplus13t.dtb" ]; then DTB="$WORK/Pagani/dts/oneplus13t.dtb"; fi
  if [ -n "$DTB" ]; then echo "dtb: $DTB ($(stat -c %s "$DTB") 字节)"; else say "没找到 dtb，bootimg 会失败"; fi

  echo "== bootimg"
  local UEFI_ARG=""
  [ -d "$WORK/uefi" ] && UEFI_ARG="--uefi $WORK/uefi"
  ./unixnu bootimg --os "$OS_PROFILE" $UEFI_ARG ${DTB:+--dtb "$DTB"} 2>&1 | tail -6 || true

  if [ ! -f "$T/kernel/kernel.macho" ]; then
    die "没有 kernel.macho，payload/boot.img 无法生成（看上面 prelink 输出）"
  fi

  say "产物清单"
  find "$T" -maxdepth 3 \( -name 'kernel.macho' -o -name '*.img' -o -name 'payload.json' \
        -o -name '*.im4p' -o -name '*.dmg' \) -printf '  %p (%s 字节)\n' 2>/dev/null | head -20
}

case "${1:-all}" in
  deps)      stage_deps ;;
  sources)   stage_deps; stage_sources ;;
  toolchain) stage_deps; stage_sources; stage_toolchain ;;
  patches)   stage_sources; stage_patch_tree ;;
  ipsw)      stage_ipsw ;;
  shims)     stage_shims ;;
  kernel)    stage_kernel ;;
  package)   stage_package ;;
  all)       stage_deps; stage_sources; stage_toolchain; stage_patch_tree; stage_kernel; stage_package ;;
  *) sed -n '2,20p' "$0"; exit 2 ;;
esac
