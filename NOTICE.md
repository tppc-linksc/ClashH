# NOTICE

ClashH — 鸿蒙原生 Clash 客户端
Copyright (C) 2026 ClashH contributors

本程序是自由软件：你可以根据自由软件基金会发布的 GNU 通用公共许可证第 3 版
（GPL-3.0-only）的条款重新发布和/或修改它。

本程序分发时希望它有用，但不提供任何担保，甚至不提供适销性或特定用途适用性的
默示担保。详见 GNU 通用公共许可证（见 [LICENSE](LICENSE)）。

## 修改说明

本仓库包含对以下 GPL-3.0 项目的修改与再分发：

- `proxy_core` 的 Go 内核封装（`src/flclash/` 下的 cgo/NAPI 入口与 IPC 实现）改造自
  [ClashBox](https://github.com/xiaobaigroup/ClashBox)，修改自 2026-08 起；
- 部分应用图标、占位图与 UI 资源来自 ClashBox；
- 内核基于 [mihomo](https://github.com/MetaCubeX/mihomo) 的 OHOS 适配分支
  （[Clash.Meta `ohos`](https://github.com/xfz347/Clash.Meta)，由 ClashBox 维护），
  本项目在该分支基础上增加了 RequestNotify 等修改，获取方式见
  `proxy_core/src/flclash/init_core.sh`。

## 第三方组件

| 组件 | 用途 | 许可证 |
| --- | --- | --- |
| [mihomo](https://github.com/MetaCubeX/mihomo)（Alpha） | 代理内核 | GPL-3.0 |
| [Clash.Meta](https://github.com/xfz347/Clash.Meta)（`ohos` 分支） | 内核的 HarmonyOS 适配 | GPL-3.0 |
| [ClashBox](https://github.com/xiaobaigroup/ClashBox) | 内核封装与部分资源 | GPL-3.0 |
| [clash-verge-rev](https://github.com/clash-verge-rev/clash-verge-rev) | UI 交互参考 | GPL-3.0 |
| [ohos-napi](https://github.com/likuai2010/ohos-napi) | Go → ArkTS NAPI 绑定 | MIT |
| [yaml](https://github.com/eemeli/yaml) | 配置解析（npm 依赖） | ISC |

分发编译产物时，请一并保留本文件与 [LICENSE](LICENSE)，并提供对应的完整源码。
