#!/bin/bash
# ===========================================================================
# 初始化 mihomo 内核源码（libflclash.so 的对应源码）
#
# 默认行为：克隆 kernel/upstream.sh 锁定的 mihomo 提交，并应用
#           kernel/patches/ 下的补丁。构建前执行一次即可。
#
# 用法：
#   ./init_core.sh          # 克隆锁定提交 + 打补丁（推荐，可复现）
#   ./init_core.sh local    # 软链接到仓库根的 mihomo/（开发调试，需自备补丁）
#
# 升级内核与发布源码包见 kernel/README.md。
# ===========================================================================

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "$SCRIPT_DIR/../../.." && pwd)"
KERNEL_DIR="$ROOT_DIR/kernel"
CORE_DIR="$SCRIPT_DIR/core"

# shellcheck source=../../../kernel/upstream.sh
source "$KERNEL_DIR/upstream.sh"

if [ -e "$CORE_DIR" ] || [ -L "$CORE_DIR" ]; then
  echo "==> core 已存在（$(readlink "$CORE_DIR" 2>/dev/null || echo 目录)），跳过"
  exit 0
fi

if [ "${1:-clone}" = "local" ]; then
  echo "==> 软链接到仓库根的 mihomo/（请确认已包含 kernel/patches 的补丁）"
  ln -sfn ../../../mihomo "$CORE_DIR"
  exit 0
fi

echo "==> 获取 mihomo $MIHOMO_BRANCH@$MIHOMO_COMMIT"
git init -q "$CORE_DIR"
git -C "$CORE_DIR" remote add origin "$MIHOMO_REPO"
if ! git -C "$CORE_DIR" fetch -q --depth 1 origin "$MIHOMO_COMMIT"; then
  echo "==> 无法直接获取该提交，回退为获取分支"
  git -C "$CORE_DIR" fetch -q origin "$MIHOMO_BRANCH"
  git -C "$CORE_DIR" checkout -q "$MIHOMO_COMMIT"
else
  git -C "$CORE_DIR" checkout -q FETCH_HEAD
fi

shopt -s nullglob
PATCHES=("$KERNEL_DIR"/patches/*.patch)
if [ "${#PATCHES[@]}" -eq 0 ]; then
  echo "错误：kernel/patches/ 下没有补丁" >&2
  exit 1
fi
for patch_file in "${PATCHES[@]}"; do
  echo "==> 应用补丁 $(basename "$patch_file")"
  git -C "$CORE_DIR" apply --whitespace=nowarn "$patch_file"
done

if ! grep -q "DefaultRequestNotify" "$CORE_DIR/tunnel/statistic/request_notify.go"; then
  echo "错误：补丁未生效，缺少 RequestNotify" >&2
  exit 1
fi

echo "==> 内核源码就绪：$CORE_DIR"
