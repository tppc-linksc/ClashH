// BackgroundKeeper：VPN 运行期间申请后台长时任务。
//
// 背景（2026-11-11 真机实测 + 官方文档）：
//   · 长时任务的通知是系统强制的、不可隐藏；用户划掉通知会立刻取消任务
//     （cancelReason=1 / detailedCancelReason=3），VPN 随之失去后台保护。
//     锁屏那条「正在运行数据传输任务，删除通知后任务将停止」就是这么来的。
//   · 官方明确建议：前台不希望出现该通知时，把申请推迟到 onBackground。
//     所以 start() 默认在前台「不申请」，由 EntryAbility.onBackground 强制申请。
//   · 尝试过 API 22+ 的 MODE_SPECIAL_SCENARIO_PROCESSING + 实况窗（通知更克制），
//     但它要求 ACL 权限 ohos.permission.KEEP_BACKGROUND_RUNNING_SYSTEM，
//     且三方应用不能直接创建 Live View。这里做探测 + 自动回退：
//     拿不到授权就静默退回 dataTransfer，保活行为不变、绝不中断 VPN。

import { common, WantAgent, wantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { notificationManager } from '@kit.NotificationKit';
import { BusinessError } from '@kit.BasicServicesKit';

const TAG = '[BackgroundKeeper]';

/** 与 module.json5 的 backgroundModes 对应；旧接口回退时用。 */
const BACKGROUND_MODES: string[] = ['dataTransfer'];

/**
 * 定期刷新实况窗的间隔。官方明确：DATA_TRANSFER 类型超过 10 分钟没有更新进度，
 * 系统就会取消长时任务（detailedReason=12 进度未更新），保活随之失效。
 * 取 8 分钟，留足余量。
 */
const NOTICE_REFRESH_INTERVAL_MS = 8 * 60 * 1000;

/** 长时任务取消观察者：id / reason 为 ContinuousTaskCancelInfo 的官方字段。 */
export type CancelObserver = (id: number, reason: number) => void;

class BackgroundKeeper {
  private active: boolean = false;
  private pending: boolean = false;
  private cancelRegistered: boolean = false;
  private cancelObserver?: CancelObserver;
  private cancelCallback?: (info: backgroundTaskManager.ContinuousTaskCancelInfo) => void;
  /** 是否走了特殊场景新接口。 */
  private specialScenario: boolean = false;
  /** 长时任务返回的通知 id，用于把系统那条通用文案换成自己的实况窗内容。 */
  private notificationId: number = -1;
  /** 自定义通知是否成功（失败则保持系统默认通知，不影响保活）。 */
  private customNotice: boolean = false;
  /** 定期刷新实况窗的定时器，避免 10 分钟无进度更新被系统取消任务。 */
  private noticeTimer: number = -1;

  /**
   * @param force 卡片在后台拉起连接、或 App 刚进入后台时必须传 true；
   *              否则前台会跳过申请，避免亮屏使用 App 时也弹通知。
   */
  async start(context: common.Context, force: boolean = false): Promise<void> {
    this.registerCancelObserver();
    if (!force && this.isAppForeground()) {
      console.info(TAG, '前台运行，暂不申请长时任务（亮屏不出现后台通知）');
      return;
    }
    if (this.active || this.pending) {
      return;
    }
    this.pending = true;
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
      this.specialScenario = await this.trySpecialScenario(context, agent);
      if (!this.specialScenario) {
        const result = await backgroundTaskManager.startBackgroundRunning(context, BACKGROUND_MODES, agent);
        this.notificationId = result.notificationId;
        // 把系统那条「正在运行数据传输任务，删除通知后任务将停止」换成自己的文案。
        // 失败（常见 202 系统 API 权限校验失败）就保留系统默认通知，绝不影响保活。
        await this.tryCustomNotice();
      }
      this.active = true;
      this.startNoticeTimer();
      console.info(TAG, this.specialScenario ?
        '长时任务已启动（特殊场景 / 实况窗）' : '长时任务已启动（dataTransfer 回退）');
    } catch (error) {
      const err = error as BusinessError;
      // 申请失败不应阻断连接流程，但后台运行可能不稳定。
      console.error(TAG, `长时任务启动失败 code=${err.code} msg=${err.message}`);
    } finally {
      this.pending = false;
    }
  }

  /** VPN 断开时调用。 */
  async stop(context: common.Context): Promise<void> {
    if (!this.active) {
      return;
    }
    try {
      await backgroundTaskManager.stopBackgroundRunning(context);
      console.info(TAG, '长时任务已停止');
    } catch (error) {
      const err = error as BusinessError;
      console.warn(TAG, `长时任务停止失败 code=${err.code} msg=${err.message}`);
    } finally {
      this.active = false;
      this.specialScenario = false;
      this.notificationId = -1;
      this.customNotice = false;
      this.stopNoticeTimer();
    }
  }

  isActive(): boolean {
    return this.active;
  }

  /** 注册取消观察者。EntryAbility 用它记录 reason 并触发恢复。 */
  setCancelObserver(observer: CancelObserver | undefined): void {
    this.cancelObserver = observer;
    if (observer !== undefined) {
      this.registerCancelObserver();
    }
  }

  /** 应用退出时注销，避免回调挂在已销毁的 Ability 上。 */
  dispose(): void {
    this.stopNoticeTimer();
    if (this.cancelRegistered && this.cancelCallback !== undefined) {
      try {
        backgroundTaskManager.off('continuousTaskCancel', this.cancelCallback);
      } catch (error) {
        console.warn(TAG, '注销长时任务取消监听失败: ' + (error as BusinessError).message);
      }
    }
    this.cancelRegistered = false;
    this.cancelCallback = undefined;
    this.cancelObserver = undefined;
  }

  /** 读不到前台标记时保守当作「前台」：宁可少申请一次，也不要亮屏弹通知。 */
  private isAppForeground(): boolean {
    try {
      return AppStorage.get<boolean>('ClashH.appForeground') ?? true;
    } catch (error) {
      return true;
    }
  }

  /**
   * 探测特殊场景长时任务（系统生成实况窗通知，比「正在运行数据传输任务」克制）。
   * 官方要求 MODE_SPECIAL_SCENARIO_PROCESSING 需 ACL 权限
   * ohos.permission.KEEP_BACKGROUND_RUNNING_SYSTEM 且要用户授权。
   * 任何一步不通过都返回 false，由调用方回退到 dataTransfer。
   */
  private async trySpecialScenario(context: common.Context, agent: WantAgent): Promise<boolean> {
    try {
      const request = new backgroundTaskManager.ContinuousTaskRequest();
      request.backgroundTaskModes = [
        backgroundTaskManager.BackgroundTaskMode.MODE_SPECIAL_SCENARIO_PROCESSING
      ];
      request.backgroundTaskSubmodes = [
        backgroundTaskManager.BackgroundTaskSubmode.SUBMODE_NORMAL_NOTIFICATION
      ];
      request.wantAgent = agent;
      if (!request.isModeSupported()) {
        console.warn(TAG, '特殊场景模式不被设备支持，回退 dataTransfer');
        return false;
      }
      const auth = await request.checkSpecialScenarioAuth(context);
      console.info(TAG, '特殊场景授权结果: ' + JSON.stringify(auth));
      const always = backgroundTaskManager.UserAuthResult.GRANTED_ALWAYS;
      const once = backgroundTaskManager.UserAuthResult.GRANTED_ONCE;
      if (auth !== always && auth !== once) {
        console.warn(TAG, '未获特殊场景授权（需 ACL KEEP_BACKGROUND_RUNNING_SYSTEM），回退 dataTransfer');
        return false;
      }
      const result = await backgroundTaskManager.startBackgroundRunning(context, request);
      console.info(TAG, '特殊场景长时任务已启动: ' + JSON.stringify(result));
      return true;
    } catch (error) {
      const err = error as BusinessError;
      console.warn(TAG, `特殊场景长时任务不可用(code=${err.code}, ${err.message})，回退 dataTransfer`);
      return false;
    }
  }

  /**
   * 把长时任务的通知换成自己的实况窗内容。
   *
   * 系统默认文案是「正在运行数据传输任务，删除通知后任务将停止」——
   * 这句话既暴露实现细节，又在明示「删了我就停」，用户看到就想划。
   * 换成「ClashH 代理已连接」这类信息性文案后，锁屏上那条就没那么碍眼了。
   *
   * 官方要求：更新长时任务通知必须用申请时返回的 notificationId、
   * LIVE_VIEW 渠道 + NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW 内容类型，
   * 且 dataTransfer 需要配 downloadTemplate 模板。
   * 任何一步失败（常见 202 系统 API 权限校验失败）都只是不生效，保活照旧。
   */
  private async tryCustomNotice(): Promise<void> {
    if (this.notificationId < 0) {
      return;
    }
    try {
      // downloadTemplate 会把 data.fileName 直接渲染成正文那行，
      // 留 senTemplate 会显示成「senTemplate」，所以这里换成正常文案。
      // 标题取 systemLiveView.title，副标题由 downloadTemplate 渲染 data.fileName。
      const data: Record<string, Object> = {
        'title': 'ClashH 代理已连接',
        'fileName': '后台运行中',
        'progressValue': 0
      };
      const request: notificationManager.NotificationRequest = {
        id: this.notificationId,
        content: {
          notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
          systemLiveView: {
            typeCode: 8,
            title: 'ClashH 代理已连接',
            text: '后台运行中'
          }
        },
        notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
        template: {
          name: 'downloadTemplate',
          data: data
        },
        updateOnly: true
      };
      await notificationManager.publish(request);
      this.customNotice = true;
      console.info(TAG, '长时任务通知已替换为自定义实况窗');
    } catch (error) {
      const err = error as BusinessError;
      this.customNotice = false;
      console.warn(TAG, `自定义长时任务通知失败(code=${err.code})，保留系统默认通知`);
    }
  }

  /** 定期刷新实况窗，保证 10 分钟内至少更新一次进度。 */
  private startNoticeTimer(): void {
    this.stopNoticeTimer();
    this.noticeTimer = setInterval(() => {
      if (!this.active || this.notificationId < 0) {
        return;
      }
      console.info(TAG, '定期刷新实况窗（避免 10 分钟无进度被取消）custom=' + this.customNotice);
      void this.tryCustomNotice();
    }, NOTICE_REFRESH_INTERVAL_MS);
  }

  private stopNoticeTimer(): void {
    if (this.noticeTimer >= 0) {
      clearInterval(this.noticeTimer);
      this.noticeTimer = -1;
    }
  }

  private registerCancelObserver(): void {
    if (this.cancelRegistered) {
      return;
    }
    this.cancelCallback = (info: backgroundTaskManager.ContinuousTaskCancelInfo): void => {
      // JSON.stringify 里会带上 API 26 的 detailedReason，便于区分用户划掉通知 / 系统低速回收。
      console.error(TAG, '长时任务被取消: ' + JSON.stringify(info));
      this.active = false;
      this.specialScenario = false;
      this.stopNoticeTimer();
      if (this.cancelObserver !== undefined) {
        this.cancelObserver(info.id, info.reason);
      }
    };
    try {
      backgroundTaskManager.on('continuousTaskCancel', this.cancelCallback);
      this.cancelRegistered = true;
      console.info(TAG, '已监听长时任务取消');
    } catch (error) {
      console.error(TAG, '注册长时任务取消监听失败: ' + (error as BusinessError).message);
      this.cancelCallback = undefined;
    }
  }
}

export const backgroundKeeper = new BackgroundKeeper();
