# ClashH

[![License: GPL-3.0](https://img.shields.io/badge/License-GPL--3.0-blue.svg)](LICENSE)

> 鸿蒙原生 Clash 客户端 —— 基于 [mihomo](https://github.com/MetaCubeX/mihomo) 内核，
> UI 参考 [clash-verge-rev](https://github.com/clash-verge-rev/clash-verge-rev) 与 [ClashBox](https://github.com/xiaobaigroup/ClashBox)。

ClashH 是一个用 ArkTS / ArkUI 原生开发的 HarmonyOS 代理客户端：系统 VPN 接管流量、Go 内核负责代理、一套完整的订阅与节点管理界面。深浅色主题、中英文国际化，手机 / 平板 / 2in1 自适应布局。

## 功能特性

- **原生鸿蒙**：ArkTS + ArkUI 声明式 UI、Stage 模型，使用 `VpnExtensionAbility` 创建 TUN 接管流量
- **mihomo 内核**：Go 交叉编译为 `libflclash.so`，经 NAPI 嵌入应用，LocalSocket RPC 与 UI 通信
- **订阅管理**：扫码 / 分享链接 / 文件 / 手动导入，支持启用、更新、重命名、删除
- **节点与模式**：规则 / 全局 / 直连切换、代理组与节点选择、延迟测试与搜索；规则模式自动补齐国内直连
- **桌面卡片**：1×2 / 2×2 服务卡片，点击即可连接或断开 VPN，并显示当前订阅、节点与延迟
- **连接体验**：首页预热与内核保活，连接与重连响应迅速；断开自动恢复
- **工具集合**：实时连接列表、内核日志、请求记录、Geo 数据资源状态、设置与关于

## 界面预览

<p align="center">
  <img src="docs/screenshots/01-home.png" width="45%" alt="首页：连接状态、实时流量与当前节点">
  <img src="docs/screenshots/02-proxy.png" width="45%" alt="代理：模式切换、节点列表与延迟测试">
</p>
<p align="center">
  <img src="docs/screenshots/03-config.png" width="45%" alt="配置：订阅导入与管理">
  <img src="docs/screenshots/04-tools.png" width="45%" alt="工具：连接、日志、请求记录、资源、设置与关于">
</p>

## 页面说明

应用底部有四个 Tab：

| Tab | 页面 | 说明 |
| --- | --- | --- |
| 首页 | HomePage | 连接开关、实时上下行流量、当前节点；未导入配置时引导导入订阅 |
| 代理 | ProxyPage | 规则 / 全局 / 直连快捷切换，代理组与节点列表、延迟测试、节点搜索 |
| 配置 | ConfigurationPage | 订阅列表，扫码 / 链接 / 文件 / 手动添加，启用、更新、删除 |
| 工具 | MorePage | 连接列表、日志、请求记录、Geo 资源、设置、关于 |

## 快速开始

### 运行环境

- HarmonyOS NEXT / HarmonyOS 7，API 26（target / compatible / compile 均为 26）
- DevEco Studio 5.x（含 HarmonyOS SDK API 26）
- 真机或 HarmonyOS 模拟器；VPN 功能需要系统 VPN 授权

### 构建

仓库不包含签名材料与预编译内核产物，需本地准备：

1. 用 DevEco Studio 打开项目根目录，同步依赖。
2. 按 `docs/build.md` 准备 `build-profile.json5`（模板见 `build-profile.example.json5`）并配置签名。
3. 按 `docs/build.md` 编译 `libflclash.so` 到 `proxy_core/src/main/libs/arm64-v8a/`。
4. 构建 `entry` 模块，得到可安装的 HAP。

详细的工具链与编译步骤见 [docs/build.md](docs/build.md)。

### 使用

1. 首次打开进入「配置」页，点击「添加」，通过扫码、分享链接、文件或手动方式导入订阅。
2. 选中订阅后回到「代理」页，选择代理组节点并按需切换规则 / 全局 / 直连模式。
3. 回到「首页」点击「连接」，在首次弹出的系统对话框中授权 VPN 连接。
4. 桌面长按空白处添加「ClashH」服务卡片，可直接在桌面查看状态、切换连接。

> 本项目以 GPL-3.0 协议开源，详见 [开源许可](#开源许可)；请遵守所在地区的法律法规。

## 技术架构

```
+------------------------------------------------------------+
| entry（UI 模块，ArkTS）                                      |
|  Index -> HomePage / ProxyPage / ConfigurationPage / MorePage |
|       ^                                        |             |
|       | LocalSocket (RPC)                     | NAPI        |
+-------|----------------------------------------|-------------+
| proxy_core（原生核心，HAR）                     |             |
|  ClashClient <-> SocketProxyService <-> Go flclash 内核      |
|                    |                     |                  |
|             ClashVpnAbility        libflclash.so (mihomo)   |
|             (VpnExtensionAbility)   TUN fd 交给内核          |
+------------------------------------------------------------+
```

- **UI → VPN 服务**：LocalSocket（Unix domain socket）+ RPC 协议
- **VPN 服务 → 内核**：NAPI 直调 `libflclash.so`

架构与接口细节见 [docs/architecture/overview.md](docs/architecture/overview.md) 与 [docs/api/](docs/api/)。

## 目录结构

```
ClashH/
├── AppScope/                 # 应用级配置（图标/名称）
├── entry/                    # UI 主模块（HAP）
│   └── src/main/ets/
│       ├── entryability/     # EntryAbility / ClashVpnAbility / ClashFormAbility
│       ├── pages/            # 首页 / 代理 / 配置 / 工具及子页面
│       ├── service/          # VPN 控制、会话、卡片状态等
│       ├── viewmodel/        # 页面数据模型
│       ├── widget/           # 桌面服务卡片
│       └── common/           # 断点系统（平板/手机自适应）
├── proxy_core/               # 原生核心模块（HAR）
│   ├── src/main/ets/         # RPC 协议 / ClashClient / VPN 服务
│   ├── src/main/cpp/types/   # Go NAPI 的 ArkTS 类型声明
│   └── src/flclash/          # Go 内核封装与编译脚本
├── kernel/                   # 内核版本锁定与 GPL 补丁
├── docs/                     # 架构 / API / 构建文档与截图
├── scripts/                  # 发布与内核源码打包脚本
└── config/                   # 示例配置
```

## 参考项目

| 项目 | 说明 | 许可证 |
| --- | --- | --- |
| [mihomo](https://github.com/MetaCubeX/mihomo) | Clash Meta 内核（Go，`Alpha` 分支） | GPL-3.0 |
| [Clash.Meta](https://github.com/xfz347/Clash.Meta) | 鸿蒙内核适配参考（`ohos` 分支） | GPL-3.0 |
| [clash-verge-rev](https://github.com/clash-verge-rev/clash-verge-rev) | 桌面客户端 UI 参考 | GPL-3.0 |
| [ClashBox](https://github.com/xiaobaigroup/ClashBox) | 鸿蒙原生 mihomo 客户端（内核封装与部分资源参考） | GPL-3.0 |

## 开源许可

ClashH 以 **GNU General Public License v3.0**（SPDX：`GPL-3.0-only`）开源，Copyright (C) 2026 ClashH contributors。完整协议见 [LICENSE](LICENSE)，版权与第三方组件说明见 [NOTICE.md](NOTICE.md)。

你可以自由地使用、复制、修改和分发本项目，包括商业用途。分发修改版或编译产物时，需要：

- 以 GPL-3.0 公开完整的对应源代码（含你对 `entry`、`proxy_core` 的修改，以及所使用的内核源码与修改）；
- 保留版权声明、`LICENSE` 与 `NOTICE.md`；
- 在修改过的文件中注明修改事实与日期（GPL-3.0 第 5 条）。

本软件不提供任何担保，作者不对使用本项目产生的后果承担责任。

### 为什么是 GPL-3.0

- **内核**：mihomo 内核以 Go 静态编译为 `libflclash.so`，通过 NAPI 与应用同进程运行，属于 GPL 意义上的组合作品；
- **封装与资源**：`proxy_core` 的 Go 内核封装改造自 GPL-3.0 的 ClashBox，部分图标资源也来自该项目；
- **上游一致性**：mihomo、ClashBox、clash-verge-rev 均为 GPL-3.0。

因此 MIT、Apache-2.0 等宽松协议不适用于当前代码结构；若希望改用宽松协议，需要先移除并替换 GPL 内核与相关代码。

### 分发与上架

通过应用商店、网盘或 GitHub Release 分发 HAP 时，需同时提供对应源码，并确认分发渠道的条款不与 GPL-3.0 冲突。

内核版本固定在 [kernel/upstream.sh](kernel/upstream.sh)（mihomo `Alpha` @ [`f295ba6`](https://github.com/MetaCubeX/mihomo/commit/f295ba6da4928af24f6f4c15f732e728b045db0a)），本项目的修改以补丁形式放在 [kernel/patches/](kernel/patches)。发版时执行：

```bash
./scripts/package-kernel-source.sh v0.1.0
```

会在 `dist/` 生成含内核、补丁与 `proxy_core` 封装的源码包，把它和 HAP 上传到**同一个 Release**，即满足 GPL-3.0 的源码提供要求。
