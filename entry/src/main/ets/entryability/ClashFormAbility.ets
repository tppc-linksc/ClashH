// ClashFormAbility：桌面服务卡片提供方
//
// 卡片 UI 在 FRS 进程，本 Ability 在提供方进程，二者只能靠 FormBindingData 通信。
// 提供方 10 秒无操作会被系统回收，所以这里不缓存 formId、不缓存状态，
// 每次生命周期回调都走 CardStateStore 重新读 filesDir + 系统 VPN 网卡。
//
// 系统按壁纸算出的反色字体颜色，只会在 onAddForm / onUpdateForm 的参数里下发，
// 由 CardInverseColorStore 落盘后供 UIAbility 侧的状态回刷共用。

import { Configuration, Want } from '@kit.AbilityKit';
import { FormExtensionAbility, formBindingData, formInfo } from '@kit.FormKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  buildBindingData, dimensionFromValue, initialSnapshot, pushToForm, refreshAllForms
} from '../service/CardStateStore';
import { CardInverseColorStore, inverseColorFromWant } from '../service/CardInverseColorStore';

const TAG = 'ClashFormAbility';

export default class ClashFormAbility extends FormExtensionAbility {
  onAddForm(want: Want): formBindingData.FormBindingData {
    // 必须用 IDENTITY_KEY；硬编码 form_id 会取到空值，导致后续 updateForm 静默失败。
    const params = want.parameters ?? {};
    const rawId = params[formInfo.FormParam.IDENTITY_KEY];
    const formId = rawId === undefined ? '' : String(rawId);
    const rawDimension = params[formInfo.FormParam.DIMENSION_KEY];
    const dimension = dimensionFromValue(rawDimension === undefined ? undefined : Number(rawDimension));
    const textColor = inverseColorFromWant(params);
    hilog.info(0x0000, TAG, '添加卡片 formId=%{public}s dimension=%{public}s', formId, dimension);

    const initial = initialSnapshot(formId, dimension, textColor);
    // onAddForm 必须同步返回；先落反色颜色，再异步补齐真实状态。
    void (async (): Promise<void> => {
      await new CardInverseColorStore(this.context).write(textColor);
      await pushToForm(this.context, formId, dimension, false);
    })().catch((error: Error) => {
      hilog.warn(0x0000, TAG, '首帧状态补齐失败: %{public}s', error.message);
    });
    return buildBindingData(initial);
  }

  /**
   * 定时刷新 / reloadAllForms 兜底会走到这里。
   * 不猜 wantParams 里的 dimension（可能缺失，猜错会把 2*2 卡片刷成 1*2），
   * 统一全量刷新，由 getPublishedRunningFormInfos 给出每张卡片的真实规格。
   */
  onUpdateForm(formId: string, wantParams?: Record<string, Object>): void {
    hilog.info(0x0000, TAG, '更新卡片 formId=%{public}s', formId);
    void (async (): Promise<void> => {
      // 系统刷新（如壁纸变化）会重新下发反色颜色，缓存后供全量回刷复用。
      const textColor = inverseColorFromWant(wantParams);
      if (textColor.length > 0) {
        await new CardInverseColorStore(this.context).write(textColor);
      }
      await refreshAllForms(this.context, false);
    })().catch((error: Error) => {
      hilog.warn(0x0000, TAG, '定时刷新失败: %{public}s', error.message);
    });
  }

  /**
   * 卡片上的 message 事件：只做一次状态重取，不拉起 UIAbility。
   * 卡片的隐形 TextClock 会周期性发 verifyVpn —— 这条由 FRS 驱动，
   * App 进程被硬杀之后依然有效，是卡片能脱离应用进程对账真实 VPN 状态的关键。
   */
  onFormEvent(formId: string, message: string): void {
    hilog.info(0x0000, TAG, '收到卡片事件 formId=%{public}s message=%{public}s', formId, message);
    void refreshAllForms(this.context, false).catch((error: Error) => {
      hilog.warn(0x0000, TAG, '刷新卡片失败: %{public}s', error.message);
    });
  }

  /** API 20：用户在桌面改变卡片尺寸时，按新规格立即重发数据。 */
  onSizeChanged(formId: string, newDimension: formInfo.FormDimension, newRect: formInfo.Rect): void {
    const dimension = dimensionFromValue(newDimension);
    hilog.info(0x0000, TAG, '卡片尺寸变更 formId=%{public}s dimension=%{public}s', formId, dimension);
    void pushToForm(this.context, formId, dimension, false).catch((error: Error) => {
      hilog.warn(0x0000, TAG, '尺寸变更后刷新失败: %{public}s', error.message);
    });
  }

  /** API 20：卡片被移动到其他桌面页/容器时同步一次状态。 */
  onFormLocationChanged(formId: string, newFormLocation: formInfo.FormLocation): void {
    hilog.info(0x0000, TAG, '卡片位置变更 formId=%{public}s', formId);
    void refreshAllForms(this.context, false).catch((error: Error) => {
      hilog.warn(0x0000, TAG, '位置变更后刷新失败: %{public}s', error.message);
    });
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    hilog.info(0x0000, TAG, '系统配置变更，刷新全部卡片');
    void refreshAllForms(this.context, false).catch((error: Error) => {
      hilog.warn(0x0000, TAG, '配置变更后刷新失败: %{public}s', error.message);
    });
  }

  onRemoveForm(formId: string): void {
    hilog.info(0x0000, TAG, '移除卡片 formId=%{public}s', formId);
  }
}
