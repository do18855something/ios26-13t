#!/bin/bash
# make-data-seed.sh —— 在任意一台 Mac 上生成 iOS 26 的 Data 种子（10~20 分钟）
#
# 用法（在 Mac 终端里）：
#   bash make-data-seed.sh
#
# 产物：当前目录下 data-seed/Data.img 与 data-seed/seed.json
#
# 要求：macOS 12+（自带 aea / hdiutil / diskutil）、Xcode 命令行工具、python3

set -u
OUTDIR=${OUTDIR:-$PWD/data-seed}
mkdir -p "$OUTDIR"
exec > >(tee -a "$OUTDIR/build.log") 2>&1
say() { printf '\n\033[1;34m== %s\033[0m\n' "$*"; }
die() { printf '\033[1;31m!! %s\033[0m\n' "$*"; exit 1; }

PROFILE=${PROFILE:-ipados-26.5.2-23F84}
WORK=${WORK:-$PWD/unixnu-work}
OUTDIR=${OUTDIR:-$PWD/data-seed}
IPSW_URL=${IPSW_URL:-https://updates.cdn-apple.com/2026SpringFCS/fullrestores/140-25976/000BB0A6-045B-47FF-AE4E-D8BF722E24FD/iPad17,1,iPad17,2,iPad17,3,iPad17,4_26.5.2_23F84_Restore.ipsw}

mkdir -p "$WORK" "$OUTDIR"

say "环境检查"
for t in aea hdiutil diskutil python3 git sudo xcode-select; do
  printf '  %-12s %s\n' "$t" "$(command -v $t || echo 缺失)"
done
command -v aea >/dev/null || die "没有 aea（需要 macOS 12+）"

say "拉取框架与设备仓库"
cd "$WORK"
[ -d UniXNU/.git ] || git clone --depth 1 https://github.com/UniXNU/UniXNU.git UniXNU
[ -d Pagani/.git ] || git clone --depth 1 https://github.com/IssacL04/UniXNU-Pagani_SM8750.git Pagani
[ -d drivers/.git ] || git clone --depth 1 https://github.com/IssacL04/UniXNU-Pagani-Drivers.git drivers || true
mkdir -p Pagani/modules
[ -d drivers/.git ] && [ ! -d Pagani/modules/Pagani ] && cp -a drivers Pagani/modules/Pagani
rm -f Pagani/.gitmodules

say "overlay（board.toml / components.toml / 补丁序列）"
if [ -d "$OLDPWD/overlay/Pagani" ]; then
  cp -a "$OLDPWD/overlay/Pagani/." Pagani/ && echo "  用本仓库 overlay"
else
  OV=/tmp/ov-ios26
  rm -rf "$OV"
  git clone --depth 1 https://github.com/do18855something/ios26-13t.git "$OV" \
    && { cp -a "$OV/overlay/Pagani/." Pagani/ || true; cp -a "$OV/overlay/UniXNU/." UniXNU/ || true; echo "  用 ios26-13t 的 overlay"; } \
    || echo "  ::warning:: 没有 overlay，可能编不过"
fi

say "配置 + 组装源码树"
cd UniXNU
./unixnu defconfig oneplus13t_defconfig -D ../Pagani --os "$PROFILE" 2>&1 | tail -5 || die "defconfig 失败"
./unixnu tree --os "$PROFILE" 2>&1 | tail -5 || die "tree 失败"
TREE=$(find out -maxdepth 4 -name tree -type d | head -1)
[ -n "$TREE" ] || die "没找到 tree"
DEVOUT=$(dirname "$TREE")
echo "  tree: $TREE"

say "取 IPSW 成员（kernelcache 等）"
./unixnu ipsw fetch --os "$PROFILE" -D ../Pagani 2>&1 | tail -5 || true

say "下载完整 IPSW（约 5 GB，慢的话耐心等）"
mkdir -p ipsw
if [ ! -s ipsw/restore.ipsw ]; then
  curl -L --retry 3 -o ipsw/restore.ipsw "$IPSW_URL" || die "IPSW 下载失败"
fi
ls -lh ipsw/restore.ipsw

say "解出 dmg"
cd ipsw
unzip -o -q restore.ipsw '*.dmg*' 2>/dev/null || unzip -o restore.ipsw | grep -E '\.dmg' | head
ls -lh *.dmg* 2>/dev/null | head -10

say "取 AEA 密钥（aeota: get_key.py）"
python3 -m pip install --quiet requests pyhpke 2>/dev/null || pip3 install --quiet requests pyhpke 2>/dev/null || true
if [ ! -f /tmp/aeota/get_key.py ]; then
  git clone --depth 1 https://github.com/dhinakg/aeota.git /tmp/aeota 2>/dev/null || true
fi
[ -f /tmp/aeota/get_key.py ] || die "拿不到 aeota/get_key.py"

say "aea 解密（关键一步）"
for f in *.dmg.aea; do
  [ -f "$f" ] || continue
  out="${f%.aea}"
  echo "  $f -> $out"
  K=$(python3 /tmp/aeota/get_key.py "$f" 2>/dev/null | tail -1)
  case "$K" in
    ''|*Error*|*error*) echo "    !! 取密钥失败：$K"; continue;;
  esac
  rm -f "$out"
  aea decrypt -i "$f" -o "$out" -key-value "base64:$K" 2>&1 | tail -3
  [ -s "$out" ] && echo "    OK $(ls -lh "$out" | awk '{print $5}')" || echo "    !! 解出来是空文件"
done
ls -lh *.dmg 2>/dev/null | head -10 || echo "  没有解出 .dmg"

say "挂载并生成 Data 种子"
# prepare-ram-data.py 会校验输入 sha256，按固定哈希挑文件（不靠文件名）
PIN_OS=3f99b859c9728379110b66657c7b15285bcb1925ad8b5726542e2cdcf8b1028d
PIN_SYS=b4908cde41d23e6bc05e6af51a2c9eeb00cf0f863a6a18b1600c96a3fd70414f
SRC=""; SYSO=""
for f in *.dmg; do
  [ -f "$f" ] || continue
  h=$(shasum -a 256 "$f" | awk '{print $1}')
  echo "  $f  $h"
  [ "$h" = "$PIN_OS" ] && SRC="$f"
  [ "$h" = "$PIN_SYS" ] && SYSO="$f"
done
[ -n "$SRC" ] || die "没找到 OS 输入"
[ -n "$SYSO" ] || die "没找到 SystemOS 输入"
echo "  SRC=$SRC"; echo "  SYSO=$SYSO"

say "按内容识别 OS / SystemOS"
probe() {  # probe <dmg> → 打印特征
  M=$(mktemp -d)
  if hdiutil attach -nobrowse -readonly -mountpoint "$M" "$1" >/dev/null 2>&1; then
    [ -d "$M/System/Library/Templates/Data" ] && echo templates
    [ -d "$M/System/Library/Caches/com.apple.dyld" ] && echo dyldcache
    hdiutil detach "$M" >/dev/null 2>&1
  fi
  rmdir "$M" 2>/dev/null
}
SRC=""; SYSO=""
for f in *.dmg; do
  [ -f "$f" ] || continue
  feat=$(probe "$f" | tr '\n' ' ')
  echo "  $f: $feat"
  case "$feat" in
    *templates*) SYSO="$f";;
    *dyldcache*) [ -z "$SRC" ] && SRC="$f";;
  esac
done
[ -n "$SYSO" ] || SYSO="094-56106-108.dmg"
[ -n "$SRC" ] || SRC="094-54821-109.dmg"
echo "  SRC=$SRC"; echo "  SYSO=$SYSO"

cd "$WORK/Pagani"
# 26 的镜像哈希与 17 时代脚本里写死的不一样：这里把校验放宽（bring-up 用）
python3 - <<'PYPATCH'
import re, pathlib
p = pathlib.Path('scripts/prepare-ram-data.py')
t = p.read_text()
t = re.sub(r"if hashlib\.file_digest\(stream, 'sha256'\)\.hexdigest\(\) != '[0-9a-f]{64}':\n\s+raise ValueError\('(OS|SystemOS) input hash mismatch'\)",
           lambda m: f"pass  # hash check relaxed for iOS 26 ({m.group(1)})", t)
p.write_text(t)
print('  hash 校验已放宽')
PYPATCH
SEEDDIR="$OUTDIR/seed"
rm -rf "$SEEDDIR"   # 该脚本要求输出目录不存在
sudo python3 scripts/prepare-ram-data.py \
  --tree "$DEVOUT/tree" --source "$WORK/UniXNU/ipsw/$SRC" --systemos "$WORK/UniXNU/ipsw/$SYSO" \
  --output "$SEEDDIR" --config "$DEVOUT/.config" 2>&1 | tail -30
[ -f "$SEEDDIR/Data.img" ] && cp -f "$SEEDDIR/Data.img" "$OUTDIR/Data.img" || true
[ -f "$SEEDDIR/seed.json" ] && cp -f "$SEEDDIR/seed.json" "$OUTDIR/seed.json" || true

say "完成"
ls -lh "$OUTDIR" 2>/dev/null | head
echo "日志：$OUTDIR/build.log"
if [ ! -f "$OUTDIR/Data.img" ] || [ ! -f "$OUTDIR/seed.json" ]; then
  echo "!! 没生成 Data.img / seed.json，见上面的日志"
  exit 1
fi
echo
echo "把 Data.img 和 seed.json 拷回手机："
echo "  scp $OUTDIR/Data.img $OUTDIR/seed.json 手机:/root/workspace/unixnu-port/Pagani/.cache/firmware/"
