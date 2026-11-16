// ClashCard：ArkTS 动态桌面卡片
//
// 已接入「背板透明卡片」开放能力：系统不再画实色背板，壁纸透过卡片显示。
//
// 能力边界（2026-11 查证，别再把力气花在错的方向）：
//   1) transparencyEnabled 只负责「背板让位」+ 下发反色字色，**不提供任何玻璃材质**；
//      官方《ArkTS背板透明卡片》里示例卡片根就是 Color.Transparent。
//   2) 首方卡片（如「小艺服务」）的折射/边缘高光/光扫来自系统应用专属材质：
//      form_config 的 visualEffectType: lightAnimationEffect + HdsVisualComponent，
//      或 immersiveMaterial + hdsMaterial.systemMaterial —— 两者都是
//      (for System Applications Only)，必须系统应用证书，三方卡片用不了。
//   3) BlurStyle 只封装「模糊半径 + 蒙版色 + 蒙版透明度 + 饱和度 + 亮度」，不含高光/折射；
//      而且 backgroundBlurStyle 的 options 在 ArkTS 卡片里「暂不支持使用」。
//      上一版在卡面挂 BACKGROUND_ULTRA_THICK 实测只出一层灰蒙版（把壁纸色相洗掉），
//      壁纸并没有被磨砂 —— 所以这一版把它删了。
//   4) enableBlurBackground 是「模糊背板」，API 23 起仅旗舰机型生效，其余机型静默忽略。
//      配置保留：支持机型上能白拿一层真模糊，不支持也没有副作用。
//
// 现在的做法：根容器透明 + 中性半透明底（保可读）+ 自绘光感层（见 GlassSheen）。
// 文字/图标色一律跟主题资源走：系统反色是按壁纸算的、不随主题变，
// 会和按主题走的蒙层打架（浅色主题下变成浅底浅字），见字段区的注释。
//
// 两个坑：
//   · form_config / 材质相关改动必须「移除卡片再重新添加」才生效，重装 HAP 不刷新旧实例；
//   · 卡片里拿不到任何「背景采样」能力（没有 backdrop 可模糊），也没有折射类公开 API，
//     「翻页材质跟着变」更不可能 —— 这是平台天花板，不是写法问题。
//
// 内容：
//   1*2：大字订阅名 + 小字当前节点 + 右侧火箭。
//   2*2：顶行订阅名 + 同行右侧火箭；下面固定 3 行节点（名 + 延迟）；底部「+N」与测速按钮。
//        不再有 ClashH 品牌行 / 更新时间行 / 刷新按钮。
//
// 交互：
//   内容根容器（覆盖整卡）= router 进应用；火箭 = call 切 VPN；测速按钮 = call 测延迟。
//   节点行 **不切换节点**，点击就是进应用（卡片内切节点会和 router 抢点击，且不支持滑动）。
//
// 点击分区的关键：所有可点组件必须是 **Stack 的兄弟节点**，且小按钮只占自身尺寸。
// 上一版把「全卡进应用热区」放在内容层下面、又用覆盖全卡的 Column 包住火箭，
// ArkUI 命中测试不会把点击交给下层兄弟，导致点卡片毫无反应。现在外层放测速按钮、
// 中层放火箭、底层放整卡内容，三者互为兄弟，不存在父子冒泡。
//
// 卡片运行在 FRS 渲染进程，不能 import 应用模块；数据全部来自 FormBindingData，
// 动作全部走 postCardAction。

let cardStorage: LocalStorage = new LocalStorage();

@Entry(cardStorage)
@Component
struct ClashCard {
  @LocalStorageProp('formId') formId: string = '';
  @LocalStorageProp('dimension') dimension: string = '1*2';
  @LocalStorageProp('connected') connected: boolean = false;
  /** 用户想连但系统 VPN 已被停止：卡片给「已断开 · 点此恢复」而不是静默翻灯。 */
  @LocalStorageProp('dropped') dropped: boolean = false;
  /** 正在自动恢复：短暂显示「恢复中…」。 */
  @LocalStorageProp('reconnecting') reconnecting: boolean = false;
  @LocalStorageProp('busy') busy: boolean = false;
  @LocalStorageProp('delayBusy') delayBusy: boolean = false;
  @LocalStorageProp('profileName') profileName: string = '--';
  @LocalStorageProp('nodeName') nodeName: string = '--';
  @LocalStorageProp('nodeCount') nodeCount: number = 0;
  @LocalStorageProp('nodeCountText') nodeCountText: string = '';
  @LocalStorageProp('nodeName1') nodeName1: string = '';
  @LocalStorageProp('nodeDelay1') nodeDelay1: number = -1;
  @LocalStorageProp('nodeCurrent1') nodeCurrent1: boolean = false;
  @LocalStorageProp('nodeName2') nodeName2: string = '';
  @LocalStorageProp('nodeDelay2') nodeDelay2: number = -1;
  @LocalStorageProp('nodeCurrent2') nodeCurrent2: boolean = false;
  @LocalStorageProp('nodeName3') nodeName3: string = '';
  @LocalStorageProp('nodeDelay3') nodeDelay3: number = -1;
  @LocalStorageProp('nodeCurrent3') nodeCurrent3: boolean = false;

  /*
   * 关于系统下发的反色字色（HOST_BG_INVERSE_COLOR_KEY → mTextColor）：真机验证过——
   * 它是按**壁纸**算的，不随系统深/浅色主题变；而本卡片的蒙层是按主题走的。
   * 两者一旦不一致（浅色主题 + 系统仍给浅色字）就是浅底浅字，直接不可读。
   * 现在卡片是一块有厚度的半透明板（浅色主题浅底 / 深色主题深底），
   * 所以字色、图标色一律跟着主题资源走，界面与文字永远成对出现。
   */

  /** call 事件：不弹界面，后台拉起 EntryAbility 执行 VPN 切换。 */
  private toggleVpn(): void {
    if (this.busy) {
      return;
    }
    postCardAction(this, {
      action: 'call',
      abilityName: 'EntryAbility',
      params: {
        method: 'toggleVpnFromCard',
        formId: this.formId
      }
    });
  }

  /** call 事件：只测屏上 3 个节点，测完由 EntryAbility 回刷卡片。 */
  private testDelay(): void {
    if (this.delayBusy) {
      return;
    }
    postCardAction(this, {
      action: 'call',
      abilityName: 'EntryAbility',
      params: {
        method: 'testCardDelays',
        formId: this.formId
      }
    });
  }

  /** router 事件：拉起 EntryAbility 到前台并回到首页。 */
  private openApp(): void {
    postCardAction(this, {
      action: 'router',
      abilityName: 'EntryAbility',
      params: { targetPage: 'home' }
    });
  }

  private delayText(delay: number): string {
    if (this.delayBusy) {
      return '···';
    }
    return delay > 0 ? `${delay} ms` : '--';
  }

  private delayColor(delay: number): Resource {
    if (delay <= 0) {
      return $r('app.color.text_tertiary');
    }
    // 卡片专用色：全局 success/warning/error 在深色壁纸上太暗，深浅各配一套。
    if (delay < 120) {
      return $r('app.color.card_delay_good');
    }
    if (delay < 300) {
      return $r('app.color.card_delay_mid');
    }
    return $r('app.color.card_delay_bad');
  }

  /**
   * 卡片表面：透明底 + 中性半透明蒙层 + 投影。
   *
   * 不挂 backgroundBlurStyle 的原因见文件头第 3 条：
   * 卡片里没有 backdrop 可采样，它只会给一层「降饱和度 + 灰蒙版」，反而把壁纸色相洗掉。
   * 蒙层用中性近黑/近白（不带蓝灰），保留壁纸的暖色；投影负责把卡片从壁纸上「托起来」，
   * 这是首方卡片边缘有体积感的一半原因（另一半是它们的专属材质高光）。
   */
  @Styles
  glassSurface() {
    .backgroundColor($r('app.color.card_glass_bg'))
    .borderRadius(20)
    .border({ width: 1, color: $r('app.color.card_glass_rim') })
    .shadow({ radius: 24, color: $r('app.color.card_glass_shadow'), offsetX: 0, offsetY: 10 })
  }

  /**
   * 自绘光感层：三方卡片拿不到系统材质的折射/边缘高光，只能用纯视觉手段近似。
   *
   * 只用一道 135° 斜向光（左上最亮 → 右下透明，四段插值收得平滑）：
   * 上一版在顶边又叠了一条 1vp 高光线，真机上是「边框一道 + 高光一道」= 两条平行亮线，
   * 观感像双层卡片，已删除。玻璃上沿的亮边现在只由边框 + 这道渐变共同形成。
   *
   * 这层是纯装饰，压在内容下面（先于内容声明），并显式 hitTestBehavior(None)，
   * 不参与命中测试，不会和「整卡进应用 / 火箭 / 测速」抢点击。
   * 代价：它是静态的，翻页/拖动不会跟着壁纸变 —— 系统材质那层刷新感是平台专属。
   */
  @Builder
  GlassSheen() {
    Row()
      .width('100%')
      .height('100%')
      .borderRadius(20)
      .clip(true)
      .linearGradient({
        angle: 135,
        colors: [
          [$r('app.color.card_sheen_start'), 0.0],
          [$r('app.color.card_sheen_mid'), 0.34],
          [$r('app.color.card_sheen_end'), 0.62],
          [$r('app.color.card_sheen_end'), 1.0]
        ]
      })
      .hitTestBehavior(HitTestMode.None)
  }

  build() {
    Stack() {
      if (this.dimension === '2*2') {
        this.LargeCardLayout()
      } else {
        this.WideCardLayout()
      }
      this.StateHeartbeat()
    }
    .width('100%')
    .height('100%')
  }

  /**
   * 隐形状态对账时钟。
   *
   * 进程被系统硬杀时，onDestroy / netLost / 长时任务取消都收不到，卡片会一直停在
   * 上次推送的「已连接」。ArkTS 卡片不支持 setInterval，但 TextClock.onDateChange
   * 从 API 11 起在卡片里可用、分钟级回调、由系统（FRS）驱动、不占定时刷新配额，
   * 是 App 进程全死之后唯一还能主动触发 onFormEvent 的通道。
   *
   * 只在卡片自认为「已连接」时对账：断开/恢复中状态本身已经是正确或可操作状态，
   * 不需要轮询。每 3 分钟发一次 message，由 onFormEvent 重查系统 VPN 网卡。
   * 尺寸必须 >0 且 opacity=0，否则被判定为不可见、onDateChange 不会回调；
   * hitTestBehavior(None) 保证不抢点击。
   */
  @Builder
  StateHeartbeat() {
    TextClock()
      .width(2)
      .height(2)
      .fontSize(1)
      .opacity(0)
      .hitTestBehavior(HitTestMode.None)
      .onDateChange((value: number): void => {
        if (!this.connected) {
          return;
        }
        const minutes: number = Math.floor(value / 60);
        if (minutes % 3 !== 0) {
          return;
        }
        postCardAction(this, {
          action: 'message',
          params: { method: 'verifyVpn' }
        });
      })
  }

  /** 1*2：光感层 / 整卡内容 / 右侧火箭互为兄弟，互不包裹，点击各自命中。 */
  @Builder
  WideCardLayout() {
    Stack({ alignContent: Alignment.End }) {
      this.GlassSheen()
      this.WideContent()
      this.RocketMark(34, 14, 0)
    }
    .width('100%')
    .height('100%')
    .glassSurface()
  }

  /**
   * 2*2：外层 BottomEnd 放测速按钮，中层 TopEnd 放火箭，底层整卡内容进应用。
   * 三层容器都是 100%×100%，只有小尺寸子组件受 alignContent 影响。
   */
  @Builder
  LargeCardLayout() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      this.GlassSheen()
      Stack({ alignContent: Alignment.TopEnd }) {
        this.LargeContent()
        this.RocketMark(34, 14, 14)
      }
      .width('100%')
      .height('100%')

      this.TestDelayButton()
    }
    .width('100%')
    .height('100%')
    .glassSurface()
  }

  /** 唯一的状态载体，也是唯一能切换 VPN 的热区；只占自身尺寸，不铺满卡片。 */
  @Builder
  RocketMark(size: number, rightMargin: number, topMargin: number) {
    Stack() {
      Circle({ width: size, height: size })
        .fill(this.connected ? $r('app.color.brand') : $r('app.color.card_rocket_off_bg'))
      Image($r('app.media.ic_rocket'))
        .width(size * 0.6)
        .height(size * 0.6)
        .fillColor(this.connected ? $r('app.color.container_background') : $r('app.color.text_tertiary'))
    }
    .width(size)
    .height(size)
    .margin({ right: rightMargin, top: topMargin })
    .onClick(() => {
      this.toggleVpn()
    })
  }

  /** 2*2 右下角测速按钮。与整卡内容互为兄弟，点它不会连带触发 router 进应用。 */
  @Builder
  TestDelayButton() {
    Row() {
      if (this.delayBusy) {
        Text($r('app.string.card_testing'))
          .fontSize(11)
          .fontColor($r('app.color.text_tertiary'))
      } else {
        Text($r('app.string.card_test_delay'))
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.brand'))
      }
    }
    .height(26)
    .padding({ left: 12, right: 12 })
    .borderRadius(13)
    .backgroundColor($r('app.color.button_container_background'))
    .border({ width: 1, color: $r('app.color.card_glass_border') })
    .margin({ right: 14, bottom: 12 })
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.testDelay()
    })
  }

  /**
   * 小字状态行，优先级：恢复中 > 手动切换中 > 已断开待恢复 > 节点名。
   * busy 必须压过 dropped：从「已断开」点火箭重连时应该显示「切换中…」。
   * 「恢复中」与「已断开」都给出可操作的文案，避免出现「状态莫名变了」却没有解释。
   */
  @Builder
  NodeLine(size: number) {
    if (this.reconnecting) {
      Text($r('app.string.card_reconnecting'))
        .fontSize(size)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    } else if (this.busy) {
      Text($r('app.string.card_busy'))
        .fontSize(size)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    } else if (this.dropped) {
      // 1*2 卡片横向空间紧，比节点名小 1fp，避免「已断开 · 点此…」被截断。
      Text($r('app.string.card_dropped_hint'))
        .fontSize(size - 1)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    } else {
      Text(this.nodeName)
        .fontSize(size)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
    }
  }

  /** 1*2 内容：整块可点进应用；右侧留白给火箭。 */
  @Builder
  WideContent() {
    Row() {
      Column({ space: 3 }) {
        Text(this.profileName)
          .fontSize(15)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        this.NodeLine(11)
      }
      .layoutWeight(1)
      .height('100%')
      .padding({ right: 42 })
      .alignItems(HorizontalAlign.Start)
      .justifyContent(FlexAlign.Center)
    }
    .width('100%')
    .height('100%')
    .padding({ left: 16, right: 16 })
    .alignItems(VerticalAlign.Center)
    .onClick(() => {
      this.openApp()
    })
  }

  /** 2*2 内容：顶行订阅名，下面固定 3 行节点；整块可点进应用。 */
  @Builder
  LargeContent() {
    Column({ space: 6 }) {
      Text(this.profileName)
        .fontSize(17)
        .fontWeight(FontWeight.Bold)
        .fontColor($r('app.color.text_primary'))
        .width('100%')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .padding({ right: 48, top: 2, bottom: 2 })

      // 固定 3 行、等高：节点不足时用「—」占位，列表高度不塌，也不会显得空。
      Column({ space: 6 }) {
        this.NodeRow(this.nodeName1, this.nodeDelay1, this.nodeCurrent1)
        this.NodeRow(this.nodeName2, this.nodeDelay2, this.nodeCurrent2)
        this.NodeRow(this.nodeName3, this.nodeDelay3, this.nodeCurrent3)
      }
      .width('100%')
      .layoutWeight(1)

      Row({ space: 6 }) {
        if (this.nodeCountText.length > 0) {
          Text(this.nodeCountText)
            .fontSize(10)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.brand'))
        }
        if (this.reconnecting) {
          Text($r('app.string.card_reconnecting'))
            .fontSize(10)
            .fontColor($r('app.color.text_tertiary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        } else if (this.dropped) {
          Text($r('app.string.card_dropped_hint'))
            .fontSize(9)
            .fontColor($r('app.color.text_tertiary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        } else if (this.nodeCount === 0) {
          Text($r('app.string.card_no_nodes'))
            .fontSize(10)
            .fontColor($r('app.color.text_tertiary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        } else {
          Text($r('app.string.card_enter_hint'))
            .fontSize(10)
            .fontColor($r('app.color.text_tertiary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
        }
      }
      .width('100%')
      .height(20)
      .padding({ right: 62 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .height('100%')
    .padding(14)
    .alignItems(HorizontalAlign.Start)
    .onClick(() => {
      this.openApp()
    })
  }

  /** 单行节点：左侧状态点 + 节点名 + 右侧延迟；当前节点整行高亮。 */
  @Builder
  NodeRow(name: string, delay: number, current: boolean) {
    Row({ space: 8 }) {
      Circle({ width: 5, height: 5 })
        .fill(current ? $r('app.color.brand') : $r('app.color.text_tertiary'))
      if (name.length > 0) {
        Text(name)
          .fontSize(12)
          .fontWeight(current ? FontWeight.Medium : FontWeight.Normal)
          .fontColor(current ? $r('app.color.text_primary') : $r('app.color.text_secondary'))
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.delayText(delay))
          .fontSize(11)
          .fontColor(this.delayColor(delay))
      } else {
        Text('—')
          .fontSize(12)
          .fontColor($r('app.color.text_tertiary'))
          .layoutWeight(1)
        Text('—')
          .fontSize(11)
          .fontColor($r('app.color.text_tertiary'))
      }
    }
    .width('100%')
    .layoutWeight(1)
    .padding({ left: 10, right: 10 })
    .borderRadius(10)
    .backgroundColor(current ?
      $r('app.color.selected_background') : $r('app.color.button_container_background'))
    .alignItems(VerticalAlign.Center)
  }
}
