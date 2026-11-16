// VpnDropNotice：自动恢复失败时给用户一条可点的说明通知。
//
// 只在「恢复失败」时发：恢复成功的短暂中断不该打扰用户。
// 全程 try/catch，通知权限被关或进程即将被挂起时都只是静默失败，
// 卡片上的「已断开 · 点此恢复」仍然是主路径。

import { common, WantAgent, wantAgent } from '@kit.AbilityKit';
import { notificationManager } from '@kit.NotificationKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG = 'VpnDropNotice';
const NOTICE_ID = 20261111;

/** 发布一条点击后拉起首页的通知，说明 VPN 为什么停了。 */
export async function publishVpnDropNotice(context: common.Context, reason: string): Promise<void> {
  try {
    const agent: WantAgent = await wantAgent.getWantAgent({
      wants: [{
        bundleName: context.applicationInfo.name,
        abilityName: 'EntryAbility'
      }],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: 0,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    });
    const request: notificationManager.NotificationRequest = {
      id: NOTICE_ID,
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_BASIC_TEXT,
        normal: {
          title: 'VPN 连接已中断',
          text: reason,
          additionalText: '点此恢复'
        }
      },
      wantAgent: agent
    };
    await notificationManager.publish(request);
    hilog.info(0x0000, TAG, '已发布断线说明通知');
  } catch (error) {
    hilog.warn(0x0000, TAG, '发布断线说明通知失败: %{public}s', (error as Error).message);
  }
}

/** 恢复成功后撤掉旧通知，避免用户看到一条已经过期的提示。 */
export async function cancelVpnDropNotice(): Promise<void> {
  try {
    await notificationManager.cancel(NOTICE_ID);
  } catch (error) {
    hilog.warn(0x0000, TAG, '撤销断线通知失败: %{public}s', (error as Error).message);
  }
}
