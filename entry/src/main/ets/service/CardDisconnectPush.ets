// CardDisconnectPush：VPN 扩展被销毁时，尽力把「连接已不在」推给桌面卡片。
//
// 单独成文件、只依赖 FormKit，不 import CardStateStore / ClashClient：
// 扩展销毁窗口极短，越轻越有机会在系统回收进程前把 updateForm 发出去。
// 这是 best-effort：低内存直接杀进程时 onDestroy 不会回调，兜底靠
// form_config 的 updateDuration 被动刷新（由系统拉起 FormExtensionAbility，不依赖本进程）。

import { common } from '@kit.AbilityKit';
import { formBindingData, formProvider } from '@kit.FormKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { VpnSessionStore } from './VpnSessionStore';

const TAG = 'CardDisconnectPush';

export async function pushVpnGoneToForms(context: common.Context): Promise<void> {
  try {
    let desired = false;
    try {
      desired = (await new VpnSessionStore(context).read()).desired;
    } catch (error) {
      hilog.warn(0x0000, TAG, '读取连接意图失败: %{public}s', (error as Error).message);
    }
    const forms = await formProvider.getPublishedRunningFormInfos();
    for (const info of forms) {
      try {
        await formProvider.updateForm(info.formId,
          formBindingData.createFormBindingData({
            'connected': false,
            'dropped': desired,
            'busy': false,
            'reconnecting': false
          }));
      } catch (error) {
        hilog.warn(0x0000, TAG, '推送断开态失败 %{public}s: %{public}s',
          info.formId, (error as Error).message);
      }
    }
    hilog.info(0x0000, TAG, 'VPN 扩展销毁，已推送断开态 desired=%{public}s', String(desired));
  } catch (error) {
    hilog.warn(0x0000, TAG, '枚举卡片失败（断开态）: %{public}s', (error as Error).message);
  }
}
