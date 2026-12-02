# kernel

内核源码不直接提交到仓库，本目录记录 mihomo 的版本锁定、补丁与源码打包方式：

- `proxy_core/src/flclash/core/` —— `./init_core.sh` 生成的构建用源码（锁定提交 + 补丁）；
- `mihomo/` —— 本地 mihomo `Alpha` 参考源码（不跟踪，`./init_core.sh local` 会链接到它）。

`libflclash.so` 由 mihomo 内核与 `proxy_core/src/flclash` 封装一起编译。mihomo 以 GPL-3.0 发布，
本目录同时用于保证“对应源码”可复现。

| 项 | 值 |
| --- | --- |
| 上游仓库 | <https://github.com/MetaCubeX/mihomo> |
| 分支 | `Alpha` |
| 提交 | `f295ba6da4928af24f6f4c15f732e728b045db0a` |
| 补丁 | `patches/0001-request-notify.patch` |

补丁内容：在 `tunnel/statistic` 增加 `RequestNotify` 回调，供没有 HTTP Controller 的原生客户端
记录“请求记录”页面数据（9 行，2 个文件）。

## 复现构建

```bash
cd proxy_core/src/flclash
./init_core.sh          # 克隆锁定提交并应用 kernel/patches/ 下的补丁
```

`./init_core.sh local` 仍可链接仓库根的 `mihomo/` 源码，用于本地开发调试，需要自行保证已包含补丁。

## 升级内核

1. 在本地 mihomo 仓库把补丁 rebase 到新版本；
2. 修改 `upstream.sh` 中的 `MIHOMO_COMMIT`；
3. 重新导出补丁：`git format-patch -1 <新提交> --stdout > kernel/patches/0001-request-notify.patch`；
4. 完整构建一次，确认“请求记录”等功能正常。

## 发布源码包

GPL-3.0 要求分发 HAP 时提供对应源码。发版时执行：

```bash
./scripts/package-kernel-source.sh <版本号>
```

生成 `dist/clashh-kernel-src-<版本号>.tar.gz`（含 mihomo 源码、补丁、`proxy_core` 封装与构建脚本），
与 HAP 上传到同一个 GitHub Release。
