#!/bin/bash
# ===========================================================================
# 打包 GPL-3.0 对应源码
#
# 内容：kernel/upstream.sh 锁定的 mihomo 源码（应用 kernel/patches/ 补丁）+
#       proxy_core/src/flclash 封装 + 构建脚本 + LICENSE/NOTICE。
#
# 用法：
#   ./scripts/package-kernel-source.sh <版本号> [输出目录]
# 示例：
#   ./scripts/package-kernel-source.sh v0.1.0
#
# 生成 dist/clashh-kernel-src-<版本号>.tar.gz 与 .sha256，
# 发布时与 HAP 上传到同一个 GitHub Release。
# ===========================================================================

set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../kernel/upstream.sh
source "$ROOT_DIR/kernel/upstream.sh"

VERSION="${1:-}"
if [ -z "$VERSION" ]; then
  echo "用法: $0 <版本号，例如 v0.1.0> [输出目录]" >&2
  exit 1
fi
if ! [[ "$VERSION" =~ ^[A-Za-z0-9._-]+$ ]]; then
  echo "错误：版本号只能包含字母、数字、点、下划线、连字符" >&2
  exit 1
fi

OUT_DIR="${2:-$ROOT_DIR/dist}"
mkdir -p "$OUT_DIR"

NAME="clashh-kernel-src-$VERSION"
TARBALL="$OUT_DIR/$NAME.tar.gz"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

SRC="$TMP_DIR/$NAME"
mkdir -p "$SRC"

echo "==> 获取 mihomo $MIHOMO_BRANCH@$MIHOMO_COMMIT"
git init -q "$SRC/mihomo"
git -C "$SRC/mihomo" remote add origin "$MIHOMO_REPO"
if git -C "$SRC/mihomo" fetch -q --depth 1 origin "$MIHOMO_COMMIT"; then
  git -C "$SRC/mihomo" checkout -q FETCH_HEAD
else
  echo "==> 无法直接获取该提交，回退为获取分支"
  git -C "$SRC/mihomo" fetch -q origin "$MIHOMO_BRANCH"
  git -C "$SRC/mihomo" checkout -q "$MIHOMO_COMMIT"
fi

shopt -s nullglob
PATCHES=("$ROOT_DIR"/kernel/patches/*.patch)
if [ "${#PATCHES[@]}" -eq 0 ]; then
  echo "错误：kernel/patches/ 下没有补丁" >&2
  exit 1
fi
for patch_file in "${PATCHES[@]}"; do
  echo "==> 应用补丁 $(basename "$patch_file")"
  git -C "$SRC/mihomo" apply --whitespace=nowarn "$patch_file"
done
if ! grep -q "DefaultRequestNotify" "$SRC/mihomo/tunnel/statistic/request_notify.go"; then
  echo "错误：补丁未生效，缺少 RequestNotify" >&2
  exit 1
fi

# 源码包不需要 Git 历史
rm -rf "$SRC/mihomo/.git"

echo "==> 复制封装与构建脚本"
mkdir -p "$SRC/proxy_core/src"
rsync -a \
  --exclude 'core' --exclude 'build' --exclude 'libs' --exclude '*.so' \
  "$ROOT_DIR/proxy_core/src/flclash/" "$SRC/proxy_core/src/flclash/"
ln -s ../../../mihomo "$SRC/proxy_core/src/flclash/core"
cp -R "$ROOT_DIR/kernel" "$SRC/kernel"
cp "$ROOT_DIR/LICENSE" "$ROOT_DIR/NOTICE.md" "$SRC/"

cat > "$SRC/SOURCE-README.md" <<EOF
# ClashH 内核对应源码（${VERSION}）

本源码包对应 ClashH ${VERSION} 的 libflclash.so，依据 GPL-3.0 随二进制一并提供。

- mihomo：${MIHOMO_REPO}（${MIHOMO_BRANCH}）@ ${MIHOMO_COMMIT}，已应用 kernel/patches/ 下的补丁
- 封装：proxy_core/src/flclash
- 许可证：GPL-3.0，见 LICENSE 与 NOTICE.md

## 构建

需要 go-ohos 与 OHOS NDK（见 ClashH 仓库 docs/build.md）：

    cd proxy_core/src/flclash
    OHOS_NATIVE_HOME=/path/to/ohos/native GO_OHOS=/path/to/go-ohos/bin/go ./build.sh

产物为 proxy_core/libs/arm64-v8a/libflclash.so。
EOF

# 统一权限，避免源码包内出现 600 文件
chmod -R a+rX "$SRC"

echo "==> 打包"
COPYFILE_DISABLE=1 tar -czf "$TARBALL" -C "$TMP_DIR" "$NAME"

if command -v sha256sum >/dev/null 2>&1; then
  HASH="$(sha256sum "$TARBALL" | awk '{print $1}')"
else
  HASH="$(shasum -a 256 "$TARBALL" | awk '{print $1}')"
fi
printf '%s  %s\n' "$HASH" "$NAME.tar.gz" > "$TARBALL.sha256"

echo "==> 完成：$TARBALL"
echo "    sha256：$HASH"
echo "    请与 HAP 上传到同一个 GitHub Release。"
