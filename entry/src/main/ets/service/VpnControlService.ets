// VpnControlService：首页按钮与桌面卡片共用的 VPN 连接控制
//
// 不持有任何 UI 状态，也不直接刷新界面；调用方负责 toast 与界面/卡片回刷。
// 卡片通过 call 事件在后台拉起 EntryAbility 后，走的也是这一套 start/stop。

import { common, Want } from '@kit.AbilityKit';
import { vpnExtension } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ClashClient, ClashClientState, RpcMethod } from 'proxy_core';
import { ProfileRepository, ProfileStoreData } from './ProfileRepository';
import { loadRuntimeSettings, RuntimeCoreSettings } from './RuntimeSettings';
import { backgroundKeeper } from './BackgroundKeeper';
import { VpnSessionStore } from './VpnSessionStore';
import { isOwnVpnActive } from './VpnNetworkStatus';
import { awaitWarmUp, isProfileLoaded, resetWarmUp } from './CoreSession';

/** QueryTunnelState 的响应结构，与 ClashVpnAbility 保持一致。 */
interface TunnelStateResponse {
  running: boolean;
  profileId?: string;
  optionsSig?: string;
}

/** 与 ClashVpnAbility 中 optionsSignature 保持一致：只有这几个字段会影响配置内容。 */
function optionsSignature(settings: RuntimeCoreSettings): string {
  return JSON.stringify([settings.mode ?? '', settings.mixedPort ?? 0, settings.domesticDirect !== false]);
}

const TAG = 'VpnControlService';
const CORE_CONNECT_RETRY = 8;
const CORE_CONNECT_DELAY_MS = 150;
/**
 * 断开后保留内核扩展进程的时长。
 * 断开后立刻销毁扩展的话，用户在同一个会话里再点连接又要冷启动 ~1.6s（Go 侧重新解析+应用配置）；
 * 保留一小段时间后，再次连接只需重连 Socket + 建 TUN（实测 ~0.2-0.4s）。
 * 到期后自动销毁扩展释放内存（连接态内核进程 RSS ≈150MB）。
 */
const KEEP_CORE_WARM_MS = 20000;
let releaseTimer: number = -1;
/** 连接流程是否正在进行：退出后台释放内核时要避开正在进行的连接。 */
let connectInFlight: boolean = false;

function cancelCoreRelease(): void {
  if (releaseTimer >= 0) {
    clearTimeout(releaseTimer);
    releaseTimer = -1;
  }
}

export class VpnControlService {
/** 供 VpnRecovery 判断：用户手动连接/卡片切换正在进行时不要并发触发自动恢复。 */
  static isConnecting(): boolean {
    return connectInFlight;
  }

  /** 以系统 VPN 网卡为准，避免内核残留 running 标志造成误判。 */
  static async isConnected(): Promise<boolean> {
    return (await isOwnVpnActive()) === true;
  }

  /** 卡片一键切换：返回操作后的期望连接状态。 */
  static async toggle(context: common.UIAbilityContext): Promise<boolean> {
    if (await VpnControlService.isConnected()) {
      await VpnControlService.stop(context);
      return false;
    }
    // 卡片 call 事件是在后台拉起 UIAbility，连接流程要跨越数个异步步骤。
    // force=true：这条路径本来就在后台，必须申请长时任务避免流程中途被系统回收；
    // 断开方向不申请，避免与 stop 冲突。
    await backgroundKeeper.start(context, true);
    await VpnControlService.start(context);
    return true;
  }

  static async start(context: common.UIAbilityContext, automatic: boolean = false): Promise<void> {
    const client = ClashClient.getInstance();
    connectInFlight = true;
    // 连接耗时拆解：每一步都打一条 [timing]，真机 hilog 里能直接看出瓶颈。
    const t0 = Date.now();
    const lap = (label: string): void => {
      hilog.info(0x0000, TAG, '[timing] %{public}s +%{public}dms', label, Date.now() - t0);
    };
    try {
      const store: ProfileStoreData = await new ProfileRepository(context).list();
      if (store.current.length === 0) {
        throw new Error('请先导入并选择一个配置');
      }
      lap('list');
      await new VpnSessionStore(context).write({ desired: true, profileId: store.current });
      lap('session');
      cancelCoreRelease();
      // 首页预热可能正在跑：等它结束再判断，避免两路同时拉扩展/加载配置。
      await awaitWarmUp();
      lap('warmup');
      if (client.getState() !== ClashClientState.Connected) {
        try {
          await vpnExtension.startVpnExtensionAbility(VpnControlService.vpnWant(context, true));
        } catch (startError) {
          // 扩展可能还在「断开后保留窗口」里活着，重复拉起会报错；连 Socket 会告诉我们真实状态。
          hilog.warn(0x0000, TAG, '拉起 VPN 扩展返回异常（可能是保留窗口内重复拉起）: %{public}s',
            (startError as Error).message);
        }
        lap('extStart');
        await VpnControlService.connectCore(client, context);
        lap('coreConnect');
      }
      const runtimeSettings: RuntimeCoreSettings = await loadRuntimeSettings(context);
      // 第二个参数 true：告诉扩展「不要再自己重载，我下面按需 Load」，
      // 否则预热过的内核会在这里白重载一次配置。
      await client.request(RpcMethod.SetOptionState, [JSON.stringify(runtimeSettings), true]);
      lap('setOption');
      const canSkipLoad = await isProfileLoaded(client, store.current) &&
        await VpnControlService.isOptionsApplied(client, runtimeSettings);
      if (canSkipLoad) {
        lap('loadSkipped');
      } else {
        await client.request(RpcMethod.Load, [store.current], 15000);
        lap('load');
      }
      await client.request(RpcMethod.StartClash, [], 15000);
      lap('startClash');
      // 官方长时任务仅接受 UIAbilityContext；VPN 扩展由系统单独管理。
      await backgroundKeeper.start(context);
      lap('keeper');
    } catch (error) {
      await client.disconnect();
      await backgroundKeeper.stop(context);
      try {
        await vpnExtension.stopVpnExtensionAbility(VpnControlService.vpnWant(context, false));
      } catch (stopError) {
        hilog.warn(0x0000, TAG, '启动失败后的清理未完成: %{public}s', (stopError as Error).message);
      }
      if (!automatic) {
        // 手动连接失败时撤销连接意图，避免回到前台后反复自动重连。
        try {
          await new VpnSessionStore(context).write({ desired: false, profileId: '' });
        } catch (sessionError) {
          hilog.warn(0x0000, TAG, '回滚连接意图失败: %{public}s', (sessionError as Error).message);
        }
      }
      // ArkTS 的 throw 只接受 Error 类型，catch 到的值需显式收窄。
      const failure: Error = error as Error;
      throw failure;
    } finally {
      connectInFlight = false;
    }
  }

  /**
   * 释放保活/预热的 VPN 扩展进程（App 退到后台、或保活窗口到期时调用）。
   * 已连接、连接流程正在进行、或用户仍想保持连接时都不动它。
   *
   * 注意 isConnected() 把「查询失败(null)」折叠成了 false，这里不能直接用：
   * 一次瞬时的 getAllNets 失败就会把活着的隧道 stopVpnExtensionAbility 掉，
   * 表现为「放着放着 VPN 自己断了」。必须显式判 === false。
   */
  static async releaseWarmCore(context: common.UIAbilityContext, reason: string): Promise<void> {
    cancelCoreRelease();
    if (connectInFlight) {
      return;
    }
    let released: boolean = false;
    try {
      const active = await isOwnVpnActive();
      if (active !== false) {
        // true = 隧道还在；null = 系统查询失败，状态未知，一律不动手。
        return;
      }
      const intent = await new VpnSessionStore(context).read();
      if (intent.desired) {
        // 用户意图仍是连接（可能正在自动恢复），不能主动销毁扩展。
        return;
      }
      await vpnExtension.stopVpnExtensionAbility(VpnControlService.vpnWant(context, false));
      released = true;
      hilog.info(0x0000, TAG, '[timing] 释放预热内核（%{public}s）', reason);
    } catch (error) {
      hilog.warn(0x0000, TAG, '释放预热内核失败: %{public}s', (error as Error).message);
    } finally {
      if (released) {
        resetWarmUp();
      }
    }
  }

  /** 断开。返回非致命警告，由调用方决定如何提示。 */
  static async stop(context: common.UIAbilityContext): Promise<string[]> {
    const warnings: string[] = [];
    try {
      await new VpnSessionStore(context).write({ desired: false, profileId: '' });
    } catch (error) {
      throw new Error('保存断开状态失败: ' + (error as Error).message);
    }
    const client = ClashClient.getInstance();
    try {
      if (client.getState() === ClashClientState.Connected) {
        await client.request(RpcMethod.StopClash, [], 10000);
      }
    } catch (error) {
      warnings.push('停止内核失败: ' + (error as Error).message);
    }
    await client.disconnect();
    await backgroundKeeper.stop(context);
    // 断开后不立刻销毁扩展：保留 KEEP_CORE_WARM_MS，期间再连接只剩「连 Socket + 建 TUN」。
    // 到期后自动销毁并作废预热状态（见 scheduleCoreRelease）。
    VpnControlService.scheduleCoreRelease(context);
    return warnings;
  }

  private static vpnWant(context: common.UIAbilityContext, includeRequestId: boolean): Want {
    if (includeRequestId) {
      return {
        bundleName: context.applicationInfo.name,
        abilityName: 'ClashVpnAbility',
        parameters: { requestId: Date.now() }
      };
    }
    return {
      bundleName: context.applicationInfo.name,
      abilityName: 'ClashVpnAbility'
    };
  }

  /**
   * 内核里应用的运行参数是否已经和本次要用的参数一致。
   * mode / mixed-port / 国内直连只在 Load 时合并进配置，参数变了就必须重载。
   */
  private static async isOptionsApplied(client: ClashClient,
    settings: RuntimeCoreSettings): Promise<boolean> {
    try {
      const raw = await client.request(RpcMethod.QueryTunnelState, [], 5000);
      const state = JSON.parse(raw) as TunnelStateResponse;
      return state.optionsSig === optionsSignature(settings);
    } catch (error) {
      return false;
    }
  }

  /** 到期后销毁保活的内核扩展进程，释放内存并作废预热状态。 */
  private static scheduleCoreRelease(context: common.UIAbilityContext): void {
    cancelCoreRelease();
    releaseTimer = setTimeout(() => {
      releaseTimer = -1;
      void (async (): Promise<void> => {
        try {
          await vpnExtension.stopVpnExtensionAbility(VpnControlService.vpnWant(context, false));
        } catch (error) {
          hilog.warn(0x0000, TAG, '释放保活内核失败: %{public}s', (error as Error).message);
        }
        resetWarmUp();
      })();
    }, KEEP_CORE_WARM_MS);
  }

  /** VPN 扩展进程刚拉起时 LocalSocket 服务端可能尚未就绪，短轮询重试。 */
  private static async connectCore(client: ClashClient, context: common.UIAbilityContext): Promise<void> {
    let lastMessage = 'VPN 服务尚未就绪';
    for (let attempt = 0; attempt < CORE_CONNECT_RETRY; attempt++) {
      try {
        await client.connect(context);
        return;
      } catch (error) {
        lastMessage = (error as Error).message;
        await new Promise<void>((resolve: () => void) => setTimeout(resolve, CORE_CONNECT_DELAY_MS));
      }
    }
    throw new Error(lastMessage);
  }
}
