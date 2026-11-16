// HomePage：首页（仪表盘）
// 布局：问候 -> 连接控制 -> 流量 -> 当前节点

import { HomeViewModel, HomeState } from '../viewmodel/HomeViewModel';
import { BreakpointFunction2D, isWidePhoneBreakpoint } from '../common/breakpoint/BreakPointSystem2D';
import { common } from '@kit.AbilityKit';
import { backgroundKeeper } from '../service/BackgroundKeeper';
import { recoverVpnIfNeeded } from '../service/VpnRecovery';
import { VpnControlService } from '../service/VpnControlService';
import { refreshAllCards } from '../service/CardStateStore';
import { warmUpCore } from '../service/CoreSession';
import { ProfileRepository } from '../service/ProfileRepository';

// 首页内容宽度：窄屏满宽，宽屏居中限宽
const PageWidth = BreakpointFunction2D<string>({
  ['xs']: { ['hsm']: '100%', ['hmd']: '100%', ['hlg']: '100%' },
  ['sm']: { ['hsm']: '100%', ['hmd']: '100%', ['hlg']: '100%' },
  ['wide']: { ['hsm']: '100%', ['hmd']: '100%', ['hlg']: '100%' },
  ['md']: { ['hsm']: '100%', ['hmd']: '100%', ['hlg']: '100%' },
  ['lg']: { ['hsm']: '720vp', ['hmd']: '720vp', ['hlg']: '720vp' },
  ['xl']: { ['hsm']: '840vp', ['hmd']: '840vp', ['hlg']: '840vp' },
});

@Component
export struct HomePage {
  @StorageLink('currentWidthBreakpoint') widthBp: number = 1;
  @StorageLink('currentHeightBreakpoint') heightBp: number = 1;
  @StorageLink('ClashH.foregroundEpoch') @Watch('onForegroundEpoch') foregroundEpoch: number = 0;
  @StorageLink('ClashH.appForeground') @Watch('onAppForegroundChanged') appForeground: boolean = true;
  @StorageLink('ClashH.networkLossEpoch') @Watch('onNetworkLoss') networkLossEpoch: number = 0;
  @Prop @Watch('onActiveChanged') active: boolean = true;

  private vm: HomeViewModel = new HomeViewModel();
  private recovering: boolean = false;
  private warmUpStarted: boolean = false;
  private lastRecoveryAttempt: number = 0;
  @State state: HomeState = {
    connected: false, connecting: false,
    up: 0, down: 0, upTotal: 0, downTotal: 0,
    currentNode: '', currentProfile: '', version: ''
  };

  aboutToAppear(): void {
    this.vm.onStateChange = (s: HomeState) => {
      this.state = {
        connected: s.connected, connecting: this.state.connecting,
        up: s.up, down: s.down, upTotal: s.upTotal, downTotal: s.downTotal,
        currentNode: s.currentNode, currentProfile: s.currentProfile, version: s.version
      };
    };
    if (this.active && this.appForeground) {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.vm.start(context);
    }
    if (this.appForeground) {
      this.recoverIfNeeded();
      this.warmUpCoreInBackground();
    }
  }

  /**
   * 首页一出现就在后台预热内核（拉扩展 + 连 Socket + 应用配置），
   * 用户点「连接」时就只剩建 TUN 一步。失败无副作用，连接流程会自己重来。
   */
  private warmUpCoreInBackground(): void {
    if (this.warmUpStarted) {
      return;
    }
    this.warmUpStarted = true;
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    void (async (): Promise<void> => {
      try {
        const store = await new ProfileRepository(context).list();
        if (store.current.length > 0) {
          warmUpCore(context, store.current);
        }
      } catch (error) {
        console.warn('[HomePage] 预热读取配置失败: ' + (error as Error).message);
      }
    })();
  }

  onActiveChanged(): void {
    if (this.active && this.appForeground) {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.vm.start(context);
      this.recoverIfNeeded();
      this.refreshWarmUp();
    } else {
      this.vm.stop();
    }
  }

  /**
   * 断开后回到前台时重新预热一次。
   * 一次进程内只预热一次（warmUpCore 内部幂等），断开时会 resetWarmUp，
   * 所以这里可以在每次「重新可见且未连接」时安全地再触发一次。
   */
  private refreshWarmUp(): void {
    if (this.state.connected) {
      return;
    }
    this.warmUpStarted = false;
    this.warmUpCoreInBackground();
  }

  aboutToDisappear(): void {
    this.vm.stop();
  }

  onForegroundEpoch(): void {
    if (this.appForeground) {
      this.recoverIfNeeded();
    }
  }

  onAppForegroundChanged(): void {
    if (this.appForeground) {
      if (this.active) {
        const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
        this.vm.start(context);
      }
      this.recoverIfNeeded();
    } else {
      this.vm.stop();
    }
  }

  onNetworkLoss(): void {
    this.recoverIfNeeded();
  }

  /** 回到 App 后先核对系统 VPN，再依据上次用户意图自动恢复。 */
  private async recoverIfNeeded(): Promise<void> {
    if (this.recovering || this.state.connecting) {
      return;
    }
    this.recovering = true;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await this.vm.refreshNow();
      if (this.state.connected) {
        await backgroundKeeper.start(context);
        return;
      }
      if (Date.now() - this.lastRecoveryAttempt < (this.appForeground ? 5000 : 30000)) {
        return;
      }
      this.lastRecoveryAttempt = Date.now();
      // 与 netLost / continuousTaskCancel / 冷启动共用同一入口：
      // 先推「恢复中…」，恢复失败才让卡片落到「已断开 · 点此恢复」。
      await recoverVpnIfNeeded(context);
      await this.vm.refreshNow();
    } catch (error) {
      console.error('[HomePage] 自动恢复检查失败: ' + (error as Error).message);
    } finally {
      this.recovering = false;
    }
  }

  async onToggleConnect(): Promise<void> {
    if (this.recovering || this.state.connecting) {
      return;
    }
    if (this.state.connected) {
      await this.stopVpn();
    } else {
      await this.startVpn();
    }
  }

  // 连接/断开的完整流程收敛到 VpnControlService，桌面卡片 call 事件复用同一套语义。
  private async startVpn(automatic: boolean = false): Promise<void> {
    this.updateConnecting(true);
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      await VpnControlService.start(context, automatic);
      await this.vm.refreshNow();
    } catch (e) {
      if (!automatic) {
        this.toast('启动失败: ' + (e as Error).message);
      } else {
        console.error('[HomePage] 自动恢复失败: ' + (e as Error).message);
      }
    } finally {
      this.updateConnecting(false);
      void refreshAllCards(context, false);
    }
  }

  private async stopVpn(): Promise<void> {
    this.updateConnecting(true);
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      const warnings = await VpnControlService.stop(context);
      warnings.forEach((warning: string) => this.toast(warning));
    } catch (e) {
      this.toast((e as Error).message);
    } finally {
      this.updateConnecting(false);
      await this.vm.refreshNow();
      void refreshAllCards(context, false);
    }
  }

  private updateConnecting(connecting: boolean): void {
    this.state = {
      connected: this.state.connected,
      connecting,
      up: this.state.up,
      down: this.state.down,
      upTotal: this.state.upTotal,
      downTotal: this.state.downTotal,
      currentNode: this.state.currentNode,
      currentProfile: this.state.currentProfile,
      version: this.state.version
    };
  }

  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message });
    } catch (error) {
      console.warn('[HomePage] 显示提示失败: ' + (error as Error).message);
    }
  }

  formatSpeed(b: number): string {
    if (b < 1024) return b.toFixed(0) + ' B/s';
    if (b < 1024 * 1024) return (b / 1024).toFixed(1) + ' KB/s';
    if (b < 1024 * 1024 * 1024) return (b / 1024 / 1024).toFixed(1) + ' MB/s';
    return (b / 1024 / 1024 / 1024).toFixed(2) + ' GB/s';
  }

  formatBytes(b: number): string {
    if (b < 1024) return b.toFixed(0) + ' B';
    if (b < 1024 * 1024) return (b / 1024).toFixed(1) + ' KB';
    if (b < 1024 * 1024 * 1024) return (b / 1024 / 1024).toFixed(1) + ' MB';
    return (b / 1024 / 1024 / 1024).toFixed(2) + ' GB';
  }

  build() {
    Scroll() {
      Column({ space: 12 }) {
        // 顶栏问候 + 头像（单次）
        Row() {
          Column({ space: 4 }) {
            Text($r('app.string.home_greeting')).fontSize(22).fontWeight(FontWeight.Bold).fontColor($r('app.color.text_primary'))
            Text(this.state.currentProfile || $r('app.string.home_no_profile')).fontSize(13).fontColor($r('app.color.text_tertiary')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
          }.alignItems(HorizontalAlign.Start).layoutWeight(1)
          Image($r('app.media.box_cat_round')).width(44).height(44).borderRadius(22)
        }.width('100%').alignItems(VerticalAlign.Center)

        // 连接控制卡片（按钮 + 状态）
        Row() {
          Column({ space: 4 }) {
            Text(this.state.connected ? (this.state.currentNode || '已连接') :
              (this.state.currentProfile || $r('app.string.home_no_profile'))).fontSize(15).fontWeight(FontWeight.Medium).fontColor($r('app.color.text_primary')).maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
            Text(this.state.connected ? '已连接' : '未连接').fontSize(11).fontColor($r('app.color.text_tertiary'))
          }.layoutWeight(1).alignItems(HorizontalAlign.Start).justifyContent(FlexAlign.Center)
          Button(this.state.connecting ? $r('app.string.home_connecting') :
            (this.state.connected ? $r('app.string.home_disconnect') : $r('app.string.home_connect')))
            .type(ButtonType.Capsule).height(36).fontSize(14).fontWeight(FontWeight.Medium)
            .backgroundColor(this.state.connected ? $r('app.color.error') : $r('app.color.brand'))
            .fontColor(Color.White).padding({ left: 20, right: 20 })
            .enabled(!this.state.connecting)
            .onClick(() => this.onToggleConnect())
        }
        .padding(16).width('100%').borderRadius(16)
        .backgroundColor($r('app.color.container_background'))
        .alignItems(VerticalAlign.Center)

        // 阔直板手机优先使用横向信息带；普通手机保持更易读的纵向卡片。
        if (isWidePhoneBreakpoint(this.widthBp)) {
          Row({ space: 12 }) {
            this.TrafficCard()
            this.CurrentNodeCard(true)
          }.width('100%').alignItems(VerticalAlign.Center)
        } else {
          this.TrafficCard()
          this.CurrentNodeCard(false)
        }

        // 版本信息
        Text(this.state.version || '--')
          .fontSize(11).fontColor($r('app.color.text_tertiary')).width('100%').textAlign(TextAlign.Center)
      }
      .padding(16)
      .width(PageWidth(this.widthBp, this.heightBp))
      .constraintSize({ maxWidth: 840 })
    }
    .width('100%').height('100%').backgroundColor($r('app.color.background'))
    .align(Alignment.Top).scrollBar(BarState.Off)
  }

  @Builder
  private TrafficCard() {
    Column({ space: 10 }) {
      Row({ space: 4 }) {
        Text($r('app.string.home_traffic'))
          .fontSize(14).fontWeight(FontWeight.Medium).layoutWeight(1)
        // 资源对象不能直接和字符串拼接（会变成 [object Object]），标题与数值分开渲染。
        Text($r('app.string.home_total'))
          .fontSize(11).fontColor($r('app.color.text_tertiary'))
          .maxLines(1)
        Text(this.formatBytes(this.state.upTotal + this.state.downTotal))
          .fontSize(11).fontColor($r('app.color.text_tertiary'))
          .maxLines(1)
      }.width('100%').alignItems(VerticalAlign.Center)
      Row() {
        Column({ space: 4 }) {
          Text(this.formatSpeed(this.state.up))
            .fontSize(isWidePhoneBreakpoint(this.widthBp) ? 17 : 20)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.speed_up_icon'))
            .maxLines(1)
          Text($r('app.string.home_upload'))
            .fontSize(11).fontColor($r('app.color.text_tertiary'))
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
        Column({ space: 4 }) {
          Text(this.formatSpeed(this.state.down))
            .fontSize(isWidePhoneBreakpoint(this.widthBp) ? 17 : 20)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.speed_down_icon'))
            .maxLines(1)
          Text($r('app.string.home_download'))
            .fontSize(11).fontColor($r('app.color.text_tertiary'))
        }.layoutWeight(1).alignItems(HorizontalAlign.Start)
      }.width('100%')
    }
    .padding(16)
    .width(isWidePhoneBreakpoint(this.widthBp) ? undefined : '100%')
    .layoutWeight(isWidePhoneBreakpoint(this.widthBp) ? 3 : 0)
    .backgroundColor($r('app.color.container_background'))
    .borderRadius(16)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  private CurrentNodeCard(compact: boolean) {
    if (compact) {
      Column({ space: 8 }) {
        SymbolGlyph($r('sys.symbol.wifi_router_fill'))
          .fontSize(22).fontColor([$r('app.color.brand')])
        Text($r('app.string.home_current_node'))
          .fontSize(12).fontWeight(FontWeight.Medium)
        Text(this.state.currentNode || '--')
          .fontSize(12).fontColor($r('app.color.text_secondary'))
          .maxLines(2).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .padding(14)
      .layoutWeight(2)
      .justifyContent(FlexAlign.Center)
      .backgroundColor($r('app.color.container_background'))
      .borderRadius(16)
    } else {
      Row() {
        Text($r('app.string.home_current_node'))
          .fontSize(14).fontWeight(FontWeight.Medium).layoutWeight(1)
        Text(this.state.currentNode || '--')
          .fontSize(13).fontColor($r('app.color.text_secondary'))
          .maxLines(1).textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .padding(16).width('100%')
      .backgroundColor($r('app.color.container_background')).borderRadius(16)
      .alignItems(VerticalAlign.Center)
    }
  }
}
