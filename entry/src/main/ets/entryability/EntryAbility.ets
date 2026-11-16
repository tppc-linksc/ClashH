// EntryAbility：应用入口
// 负责初始化断点系统、全局状态并加载主界面；
// 同时是桌面卡片 call 事件的后台接收端（点击卡片开关 VPN 时不拉起界面）。

import {
  AbilityConstant,
  common,
  Configuration,
  ConfigurationConstant,
  UIAbility,
  Want
} from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { connection, vpnExtension } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { rpc } from '@kit.IPCKit';
import { breakpointSystem } from '../common/breakpoint/BreakPointSystem';
import { VpnSessionStore } from '../service/VpnSessionStore';
import { VpnControlService } from '../service/VpnControlService';
import { pushBusyToForms, refreshAllCards, testCardDelays } from '../service/CardStateStore';
import { backgroundKeeper } from '../service/BackgroundKeeper';
import { recoverVpnIfNeeded } from '../service/VpnRecovery';
import { AppState } from 'proxy_core';

const TAG = 'EntryAbility';
const CARD_TOGGLE_METHOD = 'toggleVpnFromCard';
const CARD_DELAY_METHOD = 'testCardDelays';

/** call 事件回调必须同步返回一个实现 rpc.Parcelable 的对象。 */
class CardCallResult implements rpc.Parcelable {
  marshalling(dataOut: rpc.MessageSequence): boolean {
    dataOut.writeInt(0);
    return true;
  }

  unmarshalling(dataIn: rpc.MessageSequence): boolean {
    dataIn.readInt();
    return true;
  }
}

export default class EntryAbility extends UIAbility {
  private mainWindow?: window.Window;
  private vpnNetConnection?: connection.NetConnection;
  private vpnObserver?: vpnExtension.VpnObserver;
  private vpnAuthCallback?: (granted: boolean) => void;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x0000, TAG, 'onCreate');
    // 初始化全局应用状态
    AppState.init(this.context.filesDir);
    AppStorage.setOrCreate<number>('ClashH.foregroundEpoch', Date.now());
    AppStorage.setOrCreate<boolean>('ClashH.appForeground', true);
    AppStorage.setOrCreate<number>('ClashH.networkLossEpoch', 0);
    AppStorage.setOrCreate<number>('ClashH.openHomeEpoch', 0);
    this.startVpnNetworkObserver();
    this.registerContinuousTaskObserver();
    this.registerCardCommands();
    this.registerVpnAuthorizationObserver();
  }

  /**
   * launchType 为 singleton，且卡片的 call 事件常把 App 留在后台，
   * 之后再点卡片的 router 事件会走 onNewWant 而不是 onCreate。
   * 这里必须同时置位「回首页」标记，否则会出现首次能进、后续点击停在别的 Tab。
   */
  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x0000, TAG, 'onNewWant');
    // 不依赖 targetPage 参数：官方 FAQ 显示 router 参数在 onCreate / onNewWant 里
    // 的挂载位置可能不同（后者常包在 parameters.params 的 JSON 字符串里）。
    // 应用目前没有其它深链接入口，被再次拉起时回到首页就是期望行为。
    AppStorage.setOrCreate<number>('ClashH.openHomeEpoch', Date.now());
    AppStorage.setOrCreate<boolean>('ClashH.appForeground', true);
    AppStorage.setOrCreate<number>('ClashH.foregroundEpoch', Date.now());
  }

  onDestroy(): void {
    hilog.info(0x0000, TAG, 'onDestroy');
    this.vpnNetConnection?.unregister((error: BusinessError) => {
      if (error) {
        hilog.warn(0x0000, TAG, '注销 VPN 网络监听失败: %{public}s', error.message);
      }
    });
    this.vpnNetConnection = undefined;
    try {
      this.vpnObserver?.offAuthorizationResult(this.vpnAuthCallback);
    } catch (error) {
      hilog.warn(0x0000, TAG, '注销 VPN 授权监听失败: %{public}s', (error as Error).message);
    }
    this.vpnObserver = undefined;
    this.vpnAuthCallback = undefined;
    try {
      this.callee.off(CARD_TOGGLE_METHOD);
      this.callee.off(CARD_DELAY_METHOD);
    } catch (error) {
      hilog.warn(0x0000, TAG, '注销卡片命令失败: %{public}s', (error as Error).message);
    }
    backgroundKeeper.dispose();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(0x0000, TAG, 'onWindowStageCreate');
    try {
      this.mainWindow = windowStage.getMainWindowSync();
      this.updateSystemBarAppearance(this.context.config.colorMode);
    } catch (error) {
      hilog.warn(0x0000, TAG, '获取主窗口失败: %{public}s', JSON.stringify(error));
    }
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(0x0000, TAG, '加载首页失败: %{public}s', JSON.stringify(err));
        return;
      }
      // UIContext 就绪后使用实例级 MediaQuery（全局接口自 API 18 起已弃用）。
      breakpointSystem.start(windowStage.getMainWindowSync().getUIContext());
      hilog.info(0x0000, TAG, '首页加载成功');
    });
  }

  onWindowStageDestroy(): void {
    hilog.info(0x0000, TAG, 'onWindowStageDestroy');
    breakpointSystem.stop();
    this.mainWindow = undefined;
  }

  onConfigurationUpdate(config: Configuration): void {
    this.updateSystemBarAppearance(config.colorMode);
  }

  onForeground(): void {
    hilog.info(0x0000, TAG, 'onForeground');
    AppStorage.setOrCreate<boolean>('ClashH.appForeground', true);
    AppStorage.setOrCreate<number>('ClashH.foregroundEpoch', Date.now());
  }

  onBackground(): void {
    hilog.info(0x0000, TAG, 'onBackground');
    AppStorage.setOrCreate<boolean>('ClashH.appForeground', false);
    // 官方建议：前台不希望出现长时任务通知时，把申请推迟到 onBackground。
    // 前台进程本来不会被挂起，不需要保活；只有真正退到后台才申请。
    void (async (): Promise<void> => {
      if (await VpnControlService.isConnected()) {
        await backgroundKeeper.start(this.context, true);
      }
    })().catch((error: Error) => {
      hilog.warn(0x0000, TAG, '退后台申请长时任务失败: %{public}s', error.message);
    });
    // 预热/保活的内核进程不该跟着 App 常驻后台：退到后台就释放，回前台由 HomePage 重新预热。
    void VpnControlService.releaseWarmCore(this.context, 'app-background').catch((error: Error) => {
      hilog.warn(0x0000, TAG, '释放预热内核失败: %{public}s', error.message);
    });
  }

  /** 卡片开关、测速按钮都通过 call 事件落到后台，不拉起界面。 */
  private registerCardCommands(): void {
    try {
      this.callee.on(CARD_TOGGLE_METHOD, (data: rpc.MessageSequence): rpc.Parcelable => {
        const formId = this.readCardFormId(data);
        this.onCardToggle(formId);
        return new CardCallResult();
      });
      this.callee.on(CARD_DELAY_METHOD, (data: rpc.MessageSequence): rpc.Parcelable => {
        // 读一次把 MessageSequence 消费掉，避免残留数据影响后续解析。
        this.readCardFormId(data);
        this.onCardDelayTest();
        return new CardCallResult();
      });
      hilog.info(0x0000, TAG, '卡片 call 命令已注册');
    } catch (error) {
      hilog.warn(0x0000, TAG, '注册卡片命令失败: %{public}s', (error as Error).message);
    }
  }

  private readCardFormId(data: rpc.MessageSequence): string {
    try {
      const params = JSON.parse(data.readString()) as Record<string, string>;
      return params['formId'] ?? '';
    } catch (error) {
      return '';
    }
  }

  private onCardToggle(formId: string): void {
    hilog.info(0x0000, TAG, '卡片触发 VPN 切换 formId=%{public}s', formId);
    // 后台保活由 VpnControlService.toggle 在「连接」方向自行申请，避免与断开流程竞争。
    void this.runCardToggle(this.context);
  }

  private async runCardToggle(context: common.UIAbilityContext): Promise<void> {
    try {
      // 先推一个纯 busy 标记（不读文件、不发 RPC），让卡片在几十毫秒内就有反馈；
      // 之后再走完整回刷，把节点/状态补齐。
      await pushBusyToForms(context);
      await VpnControlService.toggle(context);
    } catch (error) {
      hilog.error(0x0000, TAG, '卡片切换 VPN 失败: %{public}s', (error as Error).message);
    } finally {
      await refreshAllCards(context, false);
    }
  }

  /** 2*2 卡片「测速」：只测屏上 3 个节点，前后各刷一次卡片给按钮反馈。 */
  private onCardDelayTest(): void {
    hilog.info(0x0000, TAG, '卡片触发延迟测速');
    void this.runCardDelayTest(this.context);
  }

  private async runCardDelayTest(context: common.UIAbilityContext): Promise<void> {
    try {
      await refreshAllCards(context, false, true);
      await testCardDelays(context);
    } catch (error) {
      hilog.warn(0x0000, TAG, '卡片测速流程失败: %{public}s', (error as Error).message);
    } finally {
      await refreshAllCards(context, false, false);
    }
  }

  /**
   * API 26 新增：监听首次 VPN 授权弹窗结果。
   * 从桌面卡片发起连接时用户可能在系统弹窗点「拒绝」，此时必须撤销连接意图，
   * 否则回到 App 会被自动恢复逻辑反复拉起，卡片也会一直停在错误状态。
   */
  private registerVpnAuthorizationObserver(): void {
    try {
      const observer = vpnExtension.createVpnObserver();
      this.vpnAuthCallback = (granted: boolean): void => {
        hilog.info(0x0000, TAG, 'VPN 授权结果: %{public}s', String(granted));
        if (!granted) {
          void this.onVpnAuthorizationRejected();
        }
      };
      observer.onAuthorizationResult(this.vpnAuthCallback);
      this.vpnObserver = observer;
    } catch (error) {
      hilog.warn(0x0000, TAG, '注册 VPN 授权监听失败: %{public}s', (error as Error).message);
    }
  }

  private async onVpnAuthorizationRejected(): Promise<void> {
    try {
      await new VpnSessionStore(this.context).write({ desired: false, profileId: '' });
    } catch (error) {
      hilog.warn(0x0000, TAG, '撤销连接意图失败: %{public}s', (error as Error).message);
    }
    await refreshAllCards(this.context, false);
  }

  private startVpnNetworkObserver(): void {
    try {
      const observer = connection.createNetConnection({
        netCapabilities: { bearerTypes: [connection.NetBearType.BEARER_VPN] }
      });
      observer.on('netLost', () => {
        hilog.info(0x0000, TAG, 'VPN 网卡消失，触发统一恢复');
        AppStorage.setOrCreate<number>('ClashH.networkLossEpoch', Date.now());
        // 恢复入口内部会判 intent.desired，用户主动断开时不会乱重连；
        // finally 里无条件把卡片对齐到真实状态。
        void recoverVpnIfNeeded(this.context);
      });
      observer.register((error: BusinessError) => {
        if (error) {
          hilog.warn(0x0000, TAG, '注册 VPN 网络监听失败: %{public}s', error.message);
        }
      });
      this.vpnNetConnection = observer;
    } catch (error) {
      hilog.warn(0x0000, TAG, '启动 VPN 网络监听失败: %{public}s', (error as Error).message);
    }
  }

  /**
   * DATA_TRANSFER 长时任务被系统/用户取消时，App 进程随时可能被挂起，
   * VPN 扩展会随之被系统停掉。这是「放着放着就断了」最典型的一条路径，
   * 必须在这里触发恢复，而不是等用户回来点卡片。
   */
  private registerContinuousTaskObserver(): void {
    backgroundKeeper.setCancelObserver((id: number, reason: number): void => {
      // reason=1 是用户侧取消（真机验证：划掉通知 = detailedReason 3）。
      // 此时 VPN 往往还连着，recoverVpnIfNeeded 不会重连，但后台保护已经没了，
      // 必须留一条清楚的日志，便于排查之后 30~44 分钟的「莫名断线」。
      hilog.warn(0x0000, TAG,
        '长时任务被取消 id=%{public}d reason=%{public}d（1=用户移除通知，2=系统回收）', id, reason);
      AppStorage.setOrCreate<number>('ClashH.networkLossEpoch', Date.now());
      void recoverVpnIfNeeded(this.context);
    });
  }

  /**
   * 保留系统状态信息，同时让状态栏、页面和底部手势区使用同一套主题背景。
   * 不启用全屏布局，避免标题、Dock 与挖孔/手势安全区发生重叠。
   */
  private updateSystemBarAppearance(colorMode?: ConfigurationConstant.ColorMode): void {
    if (!this.mainWindow) {
      return;
    }
    const isDark = colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    const backgroundColor = isDark ? '#FF000000' : '#FFF1F3F5';
    const contentColor = isDark ? '#FFFFFFFF' : '#FF1A1A1A';
    this.mainWindow.setWindowSystemBarProperties({
      statusBarColor: backgroundColor,
      statusBarContentColor: contentColor,
      isStatusBarLightIcon: isDark,
      navigationBarColor: backgroundColor,
      navigationBarContentColor: contentColor,
      isNavigationBarLightIcon: isDark,
      enableStatusBarAnimation: false,
      enableNavigationBarAnimation: false
    }).catch((error: object) => {
      hilog.warn(0x0000, TAG, '更新系统栏样式失败: %{public}s', JSON.stringify(error));
    });
  }
}
