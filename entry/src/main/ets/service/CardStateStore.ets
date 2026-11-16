// CardStateStore：桌面卡片的数据装配与回刷
//
// 卡片 UI 运行在系统 FRS 渲染进程，与 FormExtensionAbility / UIAbility 内存隔离，
// 唯一的数据通道是 FormBindingData。FormExtensionAbility 10 秒无操作即被回收，
// 因此这里不持有任何实例状态，每次都从 filesDir 与系统 VPN 网卡重新取。
//
// 2*2 卡片要显示节点列表与延迟，但卡片侧不 import 应用模块、也不建议在卡片里跑
// JSON.parse / ForEach，因此把节点列表展开成固定的 3 组扁平字段传给卡片。

import { common } from '@kit.AbilityKit';
import { formBindingData, formInfo, formProvider } from '@kit.FormKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ClashClient, ClashClientState, RpcMethod } from 'proxy_core';
import { ProfileRepository, ProfileStoreData } from './ProfileRepository';
import { isOwnVpnActive } from './VpnNetworkStatus';
import { CardInverseColorStore } from './CardInverseColorStore';
import { VpnSessionStore } from './VpnSessionStore';

const TAG = 'CardStateStore';

/** 2*2 卡片固定显示的节点行数。卡片不支持滚动，行数固定也让节点少时布局稳定。 */
export const CARD_NODE_LIMIT = 3;
/** 卡片测速只测屏上 3 个节点，超时后读 history 兜底。 */
const CARD_DELAY_TEST_TIMEOUT_MS = 10000;

/** 官方 supportDimensions 取值。用户口径的「2*1 宽条」实际对应 '1*2'（1 行 2 列）。 */
export const CARD_DIMENSION_1_2 = '1*2';
export const CARD_DIMENSION_2_2 = '2*2';

export interface CardNode {
  name: string;
  /** 毫秒；-1 表示超时 / 未测速 */
  delay: number;
  current: boolean;
}

export interface CardSnapshot {
  formId: string;
  dimension: string;
  connected: boolean;
  /** 用户意图是连接，但系统 VPN 网卡已不在（被系统停止，需要恢复） */
  dropped: boolean;
  /** 正在自动恢复 VPN，卡片显示「恢复中…」而不是直接翻成断开 */
  reconnecting: boolean;
  /** VPN 切换中（火箭按钮防连点） */
  busy: boolean;
  /** 延迟测速中（2*2 测速按钮反馈，与 busy 互不干扰） */
  delayBusy: boolean;
  /** 大字：当前订阅名称 */
  profileName: string;
  /** 小字：当前连接节点 */
  nodeName: string;
  /** 系统按壁纸下发的反色字体颜色（透明卡片文字可读性靠它） */
  textColor: string;
  updatedAt: string;
  /** 2*2：节点总数（底部展示，让用户知道还有更多） */
  nodeCount: number;
  /** 2*2：固定 3 行节点，不足时空字符串占位 */
  nodes: CardNode[];
}

export function dimensionFromValue(value: number | undefined): string {
  return value === formInfo.FormDimension.Dimension_2_2 ? CARD_DIMENSION_2_2 : CARD_DIMENSION_1_2;
}

/** onAddForm 必须同步返回，先给一版占位数据，真实状态由异步推送补齐。 */
export function initialSnapshot(formId: string, dimension: string, textColor: string): CardSnapshot {
  return {
    formId,
    dimension,
    connected: false,
    dropped: false,
    reconnecting: false,
    busy: true,
    delayBusy: false,
    profileName: '--',
    nodeName: '--',
    textColor: textColor,
    updatedAt: '--:--',
    nodeCount: 0,
    nodes: []
  };
}

export function buildBindingData(snapshot: CardSnapshot): formBindingData.FormBindingData {
  const nodes = snapshot.nodes;
  const nameOf = (index: number): string => index < nodes.length ? nodes[index].name : '';
  const delayOf = (index: number): number => index < nodes.length ? nodes[index].delay : -1;
  const currentOf = (index: number): boolean => index < nodes.length && nodes[index].current;
  return formBindingData.createFormBindingData({
    'formId': snapshot.formId,
    'dimension': snapshot.dimension,
    'connected': snapshot.connected,
    'dropped': snapshot.dropped,
    'reconnecting': snapshot.reconnecting,
    'busy': snapshot.busy,
    'delayBusy': snapshot.delayBusy,
    'profileName': snapshot.profileName,
      'nodeName': snapshot.nodeName,
      'textColor': snapshot.textColor,
      'updatedAt': snapshot.updatedAt,
    'nodeCount': snapshot.nodeCount,
    // 纯符号，无需多语言：卡片底部显示「还有 N 个节点」
    'nodeCountText': snapshot.nodeCount > CARD_NODE_LIMIT
      ? `+${snapshot.nodeCount - CARD_NODE_LIMIT}` : '',
    'nodeName1': nameOf(0),
    'nodeDelay1': delayOf(0),
    'nodeCurrent1': currentOf(0),
    'nodeName2': nameOf(1),
    'nodeDelay2': delayOf(1),
    'nodeCurrent2': currentOf(1),
    'nodeName3': nameOf(2),
    'nodeDelay3': delayOf(2),
    'nodeCurrent3': currentOf(2)
  });
}

interface CardBaseState {
  connected: boolean;
  dropped: boolean;
  /** 系统 VPN 查询失败：不要把这次结果推给卡片，否则会凭空翻灯。 */
  networkUnknown: boolean;
  profileName: string;
  nodeName: string;
  textColor: string;
  updatedAt: string;
  nodeCount: number;
  nodes: CardNode[];
}

interface DelayHistory {
  time: number;
  delay: number;
}

interface ProxyStatus {
  name: string;
  now?: string;
  all?: string[];
  type: string;
  history?: DelayHistory[];
}

interface ProxiesResponse {
  proxies?: Record<string, ProxyStatus>;
}

interface NodeView {
  current: string;
  nodes: CardNode[];
  total: number;
}

/** 沿代理组引用关系解析出真实出口节点（与 HomeViewModel.findCurrentNode 同源）。 */
function resolveNode(proxyMap: Record<string, ProxyStatus>, name: string, visited: Set<string>): string {
  if (visited.has(name)) {
    return name;
  }
  visited.add(name);
  const proxy = proxyMap[name];
  return proxy?.now ? resolveNode(proxyMap, proxy.now, visited) : name;
}

function latestDelay(proxy: ProxyStatus | undefined): number {
  const history = proxy?.history;
  if (history === undefined || history.length === 0) {
    return -1;
  }
  const last = history[history.length - 1];
  return last.delay > 0 ? last.delay : -1;
}

/**
 * 从 /proxies 一次解析出：当前出口节点、卡片要展示的节点列表、组内节点总数。
 * 当前节点固定排第一行（卡片上最该看到的就是它），其余按订阅顺序补齐。
 */
function parseNodeView(raw: string, limit: number): NodeView {
  const response = JSON.parse(raw) as ProxiesResponse;
  const proxyMap = response.proxies ?? response as Record<string, ProxyStatus>;
  const groups = Object.values(proxyMap).filter((proxy: ProxyStatus) =>
    proxy.name !== 'GLOBAL' && proxy.now !== undefined);
  const referenced: Set<string> = new Set();
  groups.forEach((proxy: ProxyStatus) => {
    proxy.all?.forEach((name: string) => referenced.add(name));
  });
  const root = groups.find((proxy: ProxyStatus) => !referenced.has(proxy.name)) ?? groups[0];
  const current = root?.now
    ? resolveNode(proxyMap, root.now, new Set<string>())
    : (proxyMap['GLOBAL']?.now ?? '');

  let members: string[] = [];
  if (root?.all !== undefined && root.all.length > 0) {
    members = root.all.filter((name: string) => proxyMap[name] !== undefined);
  } else {
    members = Object.keys(proxyMap).filter((name: string) =>
      name !== 'GLOBAL' && proxyMap[name].now === undefined);
  }

  const ordered: string[] = [];
  // 当前出口固定第一行：即使它不在 root.all 里（DIRECT / 负载均衡 / 链式组），
  // 卡片上最该看到的仍然是它，不能让第一行退回成「订阅里排序最靠前」的节点。
  if (current.length > 0) {
    ordered.push(current);
  }
  members.forEach((name: string) => {
    if (ordered.length < limit && ordered.indexOf(name) < 0) {
      ordered.push(name);
    }
  });

  const nodes: CardNode[] = ordered.map((name: string): CardNode => ({
    name,
    delay: latestDelay(proxyMap[name]),
    current: name === current
  }));
  return { current, nodes, total: members.length };
}

/**
 * 查询节点视图。VPN 扩展的 LocalSocket 服务端支持多客户端，
 * 卡片提供方进程可以独立连一次；失败时降级到配置里保存的上次节点选择。
 */
async function queryNodeView(
  context: common.Context, connected: boolean, store: ProfileStoreData
): Promise<NodeView> {
  if (connected) {
    try {
      const client = ClashClient.getInstance();
      if (client.getState() !== ClashClientState.Connected) {
        await client.connect(context);
      }
      const raw = await client.request(RpcMethod.QueryProxyGroup, [], 2000);
      const view = parseNodeView(raw, CARD_NODE_LIMIT);
      if (view.nodes.length > 0) {
        return view;
      }
    } catch (error) {
      hilog.warn(0x0000, TAG, '查询节点列表失败: %{public}s', (error as Error).message);
    }
  }
  const profile = store.profiles.find(item => item.uid === store.current);
  const selected = Object.values(profile?.proxySelected ?? {})
    .filter((name: string) => name.length > 0);
  const nodes: CardNode[] = selected.slice(0, CARD_NODE_LIMIT)
    .map((name: string, index: number): CardNode => ({
      name, delay: -1, current: index === 0
    }));
  return { current: nodes.length > 0 ? nodes[0].name : '--', nodes, total: selected.length };
}

/** 卡片「测速」按钮用：取回当前展示的节点名，只测这几个，避免全组测速耗时过长。 */
export async function queryCardDelayNames(context: common.Context): Promise<string[]> {
  try {
    const client = ClashClient.getInstance();
    if (client.getState() !== ClashClientState.Connected) {
      await client.connect(context);
    }
    const raw = await client.request(RpcMethod.QueryProxyGroup, [], 2000);
    return parseNodeView(raw, CARD_NODE_LIMIT).nodes.map((node: CardNode): string => node.name);
  } catch (error) {
    hilog.warn(0x0000, TAG, '取测速节点失败: %{public}s', (error as Error).message);
    return [];
  }
}

/**
 * 卡片测速：只测当前展示的 3 个节点，结果由内核写入 /proxies 的 history。
 * 这里不缓存返回值，调用方在 finally 里 refreshAllCards 重新查一次即可看到数字。
 * 超时刻意收在 10s：卡片是轻量控件，不能像代理页那样等一整组几十秒。
 */
export async function testCardDelays(context: common.Context): Promise<void> {
  const names = await queryCardDelayNames(context);
  if (names.length === 0) {
    hilog.warn(0x0000, TAG, '没有可测速的卡片节点');
    return;
  }
  try {
    await ClashClient.getInstance().request(
      RpcMethod.HealthCheckBatch, [JSON.stringify(names)], CARD_DELAY_TEST_TIMEOUT_MS);
  } catch (error) {
    // 超时也可能已经测出部分结果，不抛出，交给回刷读 history。
    hilog.warn(0x0000, TAG, '卡片测速未完成: %{public}s', (error as Error).message);
  }
}

async function collectBase(context: common.Context): Promise<CardBaseState> {
  // null 代表系统查询失败，不能当作已连接，也不能误报为断开后的确定态；这里按未连接渲染。
  const active = await isOwnVpnActive();
  const connected = active === true;
  const networkUnknown = active === null;
  // 「意图连接 + 网卡确实不在」才是被系统中断；active===null 是查询失败，不能误报。
  let desired = false;
  try {
    desired = (await new VpnSessionStore(context).read()).desired;
  } catch (error) {
    hilog.warn(0x0000, TAG, '读取连接意图失败: %{public}s', (error as Error).message);
  }
  const dropped = desired && active === false;
  let profileName = '--';
  let store: ProfileStoreData = { profiles: [], current: '' };
  try {
    store = await new ProfileRepository(context).list();
    profileName = store.profiles.find(item => item.uid === store.current)?.name ?? '--';
  } catch (error) {
    hilog.warn(0x0000, TAG, '读取当前配置失败: %{public}s', (error as Error).message);
  }
  const view = await queryNodeView(context, connected, store);
  const textColor = await new CardInverseColorStore(context).read();
  const now = new Date();
  const updatedAt = `${now.getHours().toString().padStart(2, '0')}:${now.getMinutes().toString().padStart(2, '0')}`;
  return {
    connected,
    dropped,
    networkUnknown,
    profileName,
    nodeName: view.current,
    textColor,
    updatedAt,
    nodeCount: view.total,
    nodes: view.nodes
  };
}

/** 同步生成快照（不含 IO），供遍历多张卡片时复用一次查询结果。 */
function snapshotOf(
  base: CardBaseState, formId: string, dimension: string, busy: boolean,
  delayBusy: boolean, reconnecting: boolean
): CardSnapshot {
  return {
    formId,
    dimension,
    connected: base.connected,
    dropped: base.dropped,
    reconnecting,
    busy,
    delayBusy,
    profileName: base.profileName,
    nodeName: base.nodeName,
    textColor: base.textColor,
    updatedAt: base.updatedAt,
    nodeCount: base.nodeCount,
    nodes: base.nodes
  };
}

/** 刷新单张卡片。FormExtensionAbility 的 onAddForm / onSizeChanged 走这里。 */
export async function pushToForm(
  context: common.Context, formId: string, dimension: string, busy: boolean
): Promise<void> {
  const base = await collectBase(context);
  if (base.networkUnknown) {
    hilog.warn(0x0000, TAG, '系统 VPN 查询失败，跳过本次卡片刷新（保留上一次状态）');
    return;
  }
  await formProvider.updateForm(formId,
    buildBindingData(snapshotOf(base, formId, dimension, busy, false, false)));
}

/**
 * 遍历本应用所有已添加卡片并逐个回刷。
 * 使用 API 20 的 getPublishedRunningFormInfos，无需自己持久化 formId 清单，
 * 也避开了 FormExtensionAbility 被回收后实例字段丢失的问题。
 */
export async function refreshAllForms(
  context: common.Context, busy: boolean = false, delayBusy: boolean = false,
  reconnecting: boolean = false
): Promise<void> {
  const forms = await formProvider.getPublishedRunningFormInfos();
  const base = await collectBase(context);
  if (base.networkUnknown) {
    hilog.warn(0x0000, TAG, '系统 VPN 查询失败，跳过本次全量卡片刷新');
    return;
  }
  for (const info of forms) {
    const dimension = dimensionFromValue(info.dimension);
    try {
      await formProvider.updateForm(info.formId,
        buildBindingData(snapshotOf(base, info.formId, dimension, busy, delayBusy, reconnecting)));
    } catch (error) {
      hilog.warn(0x0000, TAG, '刷新卡片 %{public}s 失败: %{public}s',
        info.formId, (error as Error).message);
    }
  }
}

/**
 * 只推「切换中」标记：不读文件、不发 RPC，用于点击卡片后的第一帧反馈。
 *
 * 完整回刷要走 collectBase（系统 VPN 查询 + 配置索引 + 节点 RPC），在「还没连上」时
 * 那次 RPC 本身就要等几百毫秒，用户会觉得点了没反应。这里只发一个 busy 字段，
 * 其余字段沿用卡片上一次的数据（updateForm 是按键合并）。
 */
export async function pushBusyToForms(context: common.Context): Promise<void> {
  try {
    const forms = await formProvider.getPublishedRunningFormInfos();
    for (const info of forms) {
      try {
        await formProvider.updateForm(info.formId,
          formBindingData.createFormBindingData({ 'busy': true }));
      } catch (error) {
        hilog.warn(0x0000, TAG, '推送卡片忙碌态失败 %{public}s: %{public}s',
          info.formId, (error as Error).message);
      }
    }
  } catch (error) {
    hilog.warn(0x0000, TAG, '枚举卡片失败（忙碌态）: %{public}s', (error as Error).message);
  }
}

/**
 * 无条件清掉忙碌/恢复中标记。用于自动恢复收尾：
 * 即使此刻系统 VPN 查询失败、全量回刷被跳过，卡片也不能永远卡在「恢复中…」。
 */
export async function clearTransientFormFlags(context: common.Context): Promise<void> {
  try {
    const forms = await formProvider.getPublishedRunningFormInfos();
    for (const info of forms) {
      try {
        await formProvider.updateForm(info.formId,
          formBindingData.createFormBindingData({ 'busy': false, 'reconnecting': false }));
      } catch (error) {
        hilog.warn(0x0000, TAG, '清理卡片临时态失败 %{public}s: %{public}s',
          info.formId, (error as Error).message);
      }
    }
  } catch (error) {
    hilog.warn(0x0000, TAG, '枚举卡片失败（清理临时态）: %{public}s', (error as Error).message);
  }
}

/**
 * 推「恢复中」：不读文件、不发 RPC，几十毫秒内把卡片切到第三态，
 * 避免自动恢复期间卡片还停在旧的「已连接」，也避免直接翻成断开吓人一跳。
 */
export async function pushReconnectingToForms(context: common.Context): Promise<void> {
  try {
    const forms = await formProvider.getPublishedRunningFormInfos();
    for (const info of forms) {
      try {
        await formProvider.updateForm(info.formId,
          formBindingData.createFormBindingData({
            'busy': true, 'reconnecting': true, 'connected': false, 'dropped': true
          }));
      } catch (error) {
        hilog.warn(0x0000, TAG, '推送恢复中失败 %{public}s: %{public}s',
          info.formId, (error as Error).message);
      }
    }
  } catch (error) {
    hilog.warn(0x0000, TAG, '枚举卡片失败（恢复中）: %{public}s', (error as Error).message);
  }
}

/**
 * 从 UIAbility 侧触发的全量回刷。
 * 若 FMS 查询失败，退回 API 22 的 reloadAllForms，令 FormExtensionAbility 的
 * onUpdateForm 重建数据；这是 UIAbility 才允许调用的批量重载接口。
 */
export async function refreshAllCards(
  context: common.UIAbilityContext, busy: boolean = false, delayBusy: boolean = false,
  reconnecting: boolean = false
): Promise<void> {
  try {
    await refreshAllForms(context, busy, delayBusy, reconnecting);
  } catch (error) {
    hilog.warn(0x0000, TAG, '枚举卡片失败，改用批量重载: %{public}s', (error as Error).message);
    try {
      await formProvider.reloadAllForms(context);
    } catch (reloadError) {
      hilog.warn(0x0000, TAG, '批量重载卡片失败: %{public}s', (reloadError as Error).message);
    }
  }
}
