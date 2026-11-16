# ClashH 架构设计

> 版本：v0.1（2026-08）

## 1. 总体架构

ClashH 采用四层架构，参照 ClashBox 的成熟方案：

```
┌─────────────────────────────────────────────────────────┐
│ ① entry（UI 模块 HAP）                                    │
│    ArkTS + ArkUI 3.0，Navigation/Tabs 自适应              │
│    HomePage / ProxyPage / ConfigurationPage / MorePage   │
└──────────────┬──────────────────────────────────────────┘
               │ LocalSocket（Unix Domain Socket，RPC）
┌──────────────▼──────────────────────────────────────────┐
│ ② proxy_core（原生核心 HAR）                              │
│    ClashClient（RPC 客户端）                              │
│    SocketProxyService（RPC 服务端）                       │
│    ClashVpnService（VPN 抽象）                            │
└──────────────┬──────────────────────────────────────────┘
               │ NAPI（进程内直调）
┌──────────────▼──────────────────────────────────────────┐
│ ③ libflclash.so（Go 交叉编译产物）                        │
│    mihomo 内核封装：initClash/startTun/updateConfig/...   │
└──────────────┬──────────────────────────────────────────┘
               │ TUN fd
┌──────────────▼──────────────────────────────────────────┐
│ ④ 系统 VPN（VpnExtensionAbility）                         │
│    vpnExtension.createVpnConnection -> 虚拟网卡 fd        │
└─────────────────────────────────────────────────────────┘
```

## 2. 为什么用 NAPI + 进程内内核

HarmonyOS NEXT 沙箱**禁止普通应用 fork/exec 自带 ELF 二进制**，
因此 mihomo 必须以动态库形式嵌入应用进程：

1. 使用 go-ohos（OpenHarmony SIG Go 移植版）交叉编译
2. `GOOS=openharmony GOARCH=arm64 CGO_ENABLED=1 -buildmode c-shared`
3. 产出 `libflclash.so`，放入 `proxy_core/libs/arm64-v8a/`
4. 通过 ohos-napi 由 Go 动态库直接导出 NAPI 给 ArkTS

## 3. TUN 数据通路

```
用户点击连接
  -> vpnExtension.startVpnExtensionAbility(want)
  -> 系统拉起 ClashVpnAbility（VpnExtensionAbility）
  -> vpnConnection.create(VpnConfig) -> 返回 TUN fd
  -> startTun(fd)（NAPI 调用 Go）
  -> sing_tun.New({FileDescriptor: fd, AutoRoute: false})
  -> 流量经 TUN fd 进入 mihomo 隧道
```

关键点：`AutoRoute: false` —— 路由由鸿蒙系统 VPN 框架管理，
内核只负责收发 TUN fd 上的 IP 包，避免与系统路由冲突。

## 4. RPC 协议

UI 与 VPN 服务通过 LocalSocket 通信，协议见 `RpcProtocol.ets`：

- 请求：`{key, method, params[]}`（JSON + `EOF` 分隔）
- 响应：`{key, method, result, error}`
- key=0 表示服务端主动推送（日志、事件）

方法枚举（RpcMethod）与 Go 侧 `ClashRpcType` 一一对应。

## 5. 断点系统（屏幕适配）

二维断点（宽度 × 高度）：

| 宽度断点 | 范围 | 典型设备 |
| --- | --- | --- |
| xs | <320vp | 小屏手机 |
| sm | 320~600vp | MatePad mini 竖屏（480vp） |
| md | 600~840vp | 手机横屏 / 小平板 |
| lg | 840~1000vp | 平板竖屏 |
| xl | >=1000vp | MatePad 12.2 横屏（~1100vp） |

- 窄屏（xs/sm）：底部 Tab 栏
- 宽屏（lg/xl）：左侧 Tab 栏
- 内容宽度：窄屏 100%，宽屏限宽居中（720/840vp）

## 6. 文件结构约定

- 单文件不超过 1000 行（gold file 红线）
- 中文注释，中英文双语资源（`zh_CN` / `en_US`）
- 深浅色主题：`base/element/color.json`（浅色）+ `dark/element/color.json`（深色）

## 7. 配置加载与 DNS 策略

配置加载链路（`ClashVpnAbility.loadProfile`）：

```
profiles/{uid}.yaml → parseYaml → 补默认值 → updateConfig(NAPI) → executor.ApplyConfig
```

补默认值的原则：**能影响连通性的字段不能盲信订阅**。

| 字段 | 策略 |
| --- | --- |
| `geox-url` / `geodata-loader` | 缺失时补齐，否则 GEOIP/GEOSITE 规则会触发资源下载或加载器为空 |
| `tun` | 每次都完整下发，内核会无条件覆盖这几个字段 |
| `dns` | 只有 `enable === true` 且 `nameserver` 非空才算可用，否则整段替换为内置 DNS |
| `sniffer` | 缺失时补默认值 |

DNS 判定为什么这么严：机场订阅常见两种坑，而节点 server 往往全是域名，DNS 一挂就是整页节点超时。

1. `dns.enable: false` —— 内核退回系统解析器，而 VPN 扩展进程里的系统解析不可靠，TUN 又把 53 端口劫持给被禁用的 DNS。
2. `dns.fallback` 指向境外 DoH —— 境外 IP 必然命中 `fallback-filter`，国内直连不可达时解析要等十几秒。

因此内置 DNS 固定使用 fake-ip + 国内 DoH，并显式配置 `proxy-server-nameserver`：节点域名必须走直连 DNS 解析，否则解析请求会绕回隧道自身形成环回。

分享链接（`ShareLinkParser`）另有一条独立约束：机场常用「借用域名做 SNI + 自签证书」，链接里的 `allowInsecure=1` 必须落成 `skip-cert-verify: true`，否则内核严格校验证书会让整组节点握手失败。

## 8. 桌面服务卡片（API 26）

卡片引入了第五个进程边界：卡片 UI 运行在系统 FRS 渲染进程，与 App / FormExtensionAbility 内存隔离，
不能 import 应用模块、不能读 AppStorage、不能直接调 `ClashClient`。

```
ClashCard.ets（FRS 进程）
  │ postCardAction(call, method=toggleVpnFromCard)
  ▼
EntryAbility.callee.on（后台拉起，不建窗口）
  │ VpnControlService.toggle ── 与首页按钮共用同一套 start/stop
  ▼
ClashVpnAbility + mihomo
  │ 状态变化
  ▼
CardStateStore.refreshAllCards
  │ getPublishedRunningFormInfos() 动态枚举 formId
  │ updateForm(formId, FormBindingData)
  ▼
ClashCard 的 @LocalStorageProp 更新
```

- **尺寸**：`supportDimensions: ["1*2", "2*2"]`，默认 `1*2`（1 行 2 列宽条）。官方没有 `"2*1"` 取值，`FormDimension.Dimension_2_1` 自 API 20 废弃。
- **必须是动态卡片**：`isDynamic: true`。静态卡片仅支持 UI/布局与 FormLink 跳转，不支持 `onClick`，点击开关会失效。
- **formId**：`onAddForm` 读 `formInfo.FormParam.IDENTITY_KEY`；`FormExtensionAbility` 10 秒无操作即被回收，所以不持久化 formId 清单，每次动态枚举。
- **状态判定**：以系统 VPN 网卡（`isOwnVpnActive()`）为准，不用内核 `running` 标志。卡片只接收 primitive 数据，文案由卡片侧 `$r` 资源渲染，以适配深浅色与多语言。
- **API 26 新接口**：`vpnExtension.createVpnObserver().onAuthorizationResult()` 监听首次 VPN 授权结果；用户拒绝时撤销连接意图并回刷卡片，避免自动恢复逻辑反复重连。
- **兜底与尺寸变化**：FMS 枚举失败时用 `formProvider.reloadAllForms()`（since 22）触发 `onUpdateForm` 重建；`onSizeChanged` / `onFormLocationChanged`（since 20）响应桌面调整。
- **卡片内容**：`1*2` 大字 = 当前订阅名称、小字 = 当前连接节点名；`2*2` 顶行大字订阅名 + 同行右侧火箭，下面固定 3 行节点（状态点 + 节点名 + 延迟），底部 `+N` 与「测速」按钮。没有品牌行、更新时间行、刷新按钮。状态只由小火箭表达（未连接无彩色 / 已连接主题色选中态），不再重复显示「已连接/未连接」。节点名沿代理组引用关系解析，失败时降级到配置保存的上次选择。
- **2*2 节点数据**：`CardStateStore.parseNodeView()` 从 `RpcMethod.QueryProxyGroup` 的 `/proxies` 解析当前出口、`root.all` 成员与 `history[last].delay`，展开为固定 3 组扁平字段（`nodeName1..3` / `nodeDelay1..3` / `nodeCurrent1..3`）+ `nodeCount` / `nodeCountText` 放进 `FormBindingData`。卡片 FRS 侧只接收 primitive，不做 `JSON.parse` / `ForEach`。
  - **不做滑动、不在卡片内切节点**：官方《ArkTS卡片概述》明确卡片内不支持左右滑动控件；节点行若挂切换事件会与整卡 `router` 抢点击，而 `ClickEvent` 没有 `stopPropagation`。切换统一进应用代理页。
  - **节点过少**：固定 3 行等高，空位用 `—` 占位；多于 3 个用底部 `+N` 提示，保持布局稳定。
- **卡片测速**：`postCardAction(call, method='testCardDelays')` → `EntryAbility.callee.on` → `CardStateStore.testCardDelays()` 用 `RpcMethod.HealthCheckBatch` 只测屏上 3 个节点（10s 超时），结果由内核写入 `/proxies history` → 前后各一次 `refreshAllCards()` 让延迟列显示数字。`delayBusy` 与 VPN 切换的 `busy` 是两个独立字段，测速期间火箭仍可点。
- **玻璃材质（现状：降级版）**：系统侧 `form_config.json` 的 `enableBlurBackground` + `metadata.materialBackground` 对三方应用**不保证生效**（真机已验证未生效）；卡片侧只用 `linearGradient` + `border` + 半透明底色做光感，避免退回纯色板。`isEnableMaterial` 由 `onAddForm` / `onUpdateForm` 下发，经 `CardMaterialStore` 落盘跨进程共享。
  - 限制：`enableBlurBackground` 自 API 23 起仅旗舰机型生效；`materialBackground` 出自「仅系统应用」文档；`hdsMaterial` / `uiMaterial.systemMaterial` 是系统应用签名专属。
  - 更正：`backgroundBlurStyle` 自 API 9 起**支持** ArkTS 卡片（早期误判为不支持）。
  - 正解：AGC 申请「背板透明卡片」开放能力 + 手动签名重签 Profile → `transparencyEnabled: true` → 卡片根 `Color.Transparent` + `backgroundBlurStyle(BlurStyle.*)` 模糊壁纸 → 文字色取 `formInfo.FormParam.HOST_BG_INVERSE_COLOR_KEY`。约束：非透明区域 ≥ 10%。
- **点击分区**：`Stack` 兄弟节点直接各挂各的手势 —— 内容根容器（100%×100%）挂 `router` 进应用、火箭（只占自身尺寸）挂 `call` 切 VPN、`2*2` 右下角「测速」同样挂 `call`。`2*2` 用外层 `Stack(BottomEnd)` 放测速、中层 `Stack(TopEnd)` 放火箭、底层放整卡内容，两个小按钮与内容互为兄弟而非父子。**不要**把热区放到内容层下面指望点击穿透：ArkUI 命中测试不会把事件交给下层兄弟，会导致点卡片无反应（华为官方 FAQ 同一结论）。
- **router 与 singleton**：`launchType: singleton` 下，卡片的 `call` 常把 App 留在后台，再次点 `router` 会走 `EntryAbility.onNewWant` 而非 `onCreate`。两者都要处理；`onNewWant` 置位 `ClashH.openHomeEpoch`，`Index` 用 `@StorageLink + @Watch` 回首页 Tab。


