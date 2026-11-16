// VpnRecovery：断线自动恢复的唯一入口。
//
// 为什么要有这一层：以前「检测到断线 → 重连 → 刷卡片」散落在 HomePage.recoverIfNeeded、
// EntryAbility.netLost、卡片 call 冷启动三条路上，互相不知道对方在跑，
// 于是会出现「卡片先停在旧状态、点一下过一会才追上」的割裂感。
// 现在所有路径都调 recoverVpnIfNeeded()，由进程内互斥保证同一时刻只有一次恢复。
//
// 语义（用户已确认）：意图=连接但网卡不在时，卡片先显示「恢复中…」并尝试自动重连；
// 只有恢复失败才落到「已断开 · 点此恢复」。恢复失败不会撤销 desired，
// 下次获得合法执行机会时还会再试。

import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { VpnSessionStore } from './VpnSessionStore';
import { isOwnVpnActive } from './VpnNetworkStatus';
import { VpnControlService } from './VpnControlService';
import {
  clearTransientFormFlags, pushReconnectingToForms, refreshAllCards
} from './CardStateStore';
import { cancelVpnDropNotice, publishVpnDropNotice } from './VpnDropNotice';

const TAG = 'VpnRecovery';

/** UIAbility 与 HomePage 在同一个进程，模块级标记即可互斥。 */
let recoveryInFlight: boolean = false;

export function isVpnRecovering(): boolean {
  return recoveryInFlight;
}

/**
 * 核对真实网卡 + 用户意图，必要时自动恢复，最后无论如何把卡片对齐到真实状态。
 * 可以在 onCreate / onForeground / netLost / continuousTaskCancel 里安全重复调用。
 */
export async function recoverVpnIfNeeded(context: common.UIAbilityContext): Promise<void> {
  if (recoveryInFlight || VpnControlService.isConnecting()) {
    return;
  }
  recoveryInFlight = true;
  try {
    const active = await isOwnVpnActive();
    // null = 系统查询失败，状态未知，不重连也不翻灯，等下一次触发。
    if (active !== false) {
      return;
    }
    const intent = await new VpnSessionStore(context).read();
    if (!intent.desired || intent.profileId.length === 0) {
      // 用户本来就没想连（或主动断开），只做状态对齐即可。
      return;
    }
    hilog.info(0x0000, TAG, '检测到 VPN 被系统停止且用户仍想连接，开始自动恢复');
    await pushReconnectingToForms(context);
    await cancelVpnDropNotice();
    // automatic=true：失败时保留 desired，不回滚连接意图。
    await VpnControlService.start(context, true);
    await cancelVpnDropNotice();
    hilog.info(0x0000, TAG, '自动恢复完成');
  } catch (error) {
    const message = (error as Error).message;
    hilog.warn(0x0000, TAG, '自动恢复失败（保留连接意图，等待下次机会）: %{public}s', message);
    // 只有真的恢复不了才打扰用户，并说明是系统停止而不是我们主动断开。
    await publishVpnDropNotice(context, '后台被系统停止，自动恢复未成功：' + message);
  } finally {
    recoveryInFlight = false;
    // 先把「恢复中」这个临时态清掉，再按真实网卡状态全量回刷。
    await clearTransientFormFlags(context);
    await refreshAllCards(context, false);
  }
}
