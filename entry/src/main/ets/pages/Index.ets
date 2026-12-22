import { Breakpoint, Layout } from '../utils/Breakpoint';
import { MaterialCompat } from '../utils/MaterialCompat';
import { BusKeys, EventBus } from '../utils/EventBus';
import { AppContainer } from '../app/AppContainer';
import { BrowseParam, DocParam, MediaParam, Routes, SourceEditParam } from '../navigation/AppNav';
import { HomePage } from '../view/home/HomePage';
import { MediaStreamPage } from '../view/stream/MediaStreamPage';
import { IptvPage } from '../view/iptv/IptvPage';
import { SettingsPage } from '../view/settings/SettingsPage';
import { BrowsePage } from '../view/browse/BrowsePage';
import { SourceEditPage } from '../view/source/SourceEditPage';
import { TextPreviewPage } from '../view/preview/TextPreviewPage';
import { DocPreviewPage } from '../view/preview/DocPreviewPage';
import { FileInfoPage } from '../view/preview/FileInfoPage';
import { ImageViewerPage } from '../view/image/ImageViewerPage';
import { VideoPlayerPage } from '../view/video/VideoPlayerPage';
import { AudioPlayerPage } from '../view/audio/AudioPlayerPage';
import { Symbols } from '../components/Symbols';
import { Logger } from '../utils/Logger';
import { SafeArea } from '../utils/SafeArea';
import { AmbientBackground } from '../components/AmbientBackground';

interface TabBarItemConfig {
  index: number;
  title: string;
  icon: Resource;
  selected: boolean;
}

interface SideTabItemConfig {
  index: number;
  title: string;
  icon: Resource;
  selected: boolean;
}

/**
 * Tabs 的悬浮栏与沉浸材质属性自 API 26 起提供，
 * 低版本设备上这两个属性方法不存在，直接链式调用会抛
 * "undefined is not callable"，因此放到 AttributeModifier 里按版本调用。
 */
class TabBarMaterialModifier implements AttributeModifier<TabsAttribute> {
  private hidden: boolean = false;
  private sideBar: boolean = false;
  private bottomMargin: number = 0;

  constructor(hidden: boolean, sideBar: boolean, bottomMargin: number) {
    this.hidden = hidden;
    this.sideBar = sideBar;
    this.bottomMargin = bottomMargin;
  }

  applyNormalAttribute(instance: TabsAttribute): void {
    if (!MaterialCompat.supported()) {
      return;
    }
    if (this.hidden || this.sideBar) {
      instance.barFloatingStyle(undefined);
      instance.systemMaterial(undefined);
      return;
    }
    instance.barFloatingStyle({
      barBottomMargin: this.bottomMargin,
      systemMaterial: MaterialCompat.immersive()
    });
    instance.systemMaterial(MaterialCompat.immersive());
  }
}

@Entry
@Component
struct Index {
  private libStack: NavPathStack = new NavPathStack();
  private streamStack: NavPathStack = new NavPathStack();
  private iptvStack: NavPathStack = new NavPathStack();
  @State @Watch('onLayoutStateChanged') currentTab: number = 0;
  /** 当前 Tab 是否已进入二级页面（有 Navigation 目的地） */
  @State @Watch('onLayoutStateChanged') secondaryPage: boolean = false;
  @State breakpoint: Breakpoint = Breakpoint.SM;
  @State forceTv: boolean = false;
  /** 侧边导航当前焦点索引（-1 表示无焦点），用于遥控/键盘焦点高亮 */
  @State sideFocusIndex: number = -1;
  /** 沉浸式全屏下，状态栏/导航条避让高度（px，来自 AppStorage；使用时转 vp） */
  @StorageLink(SafeArea.KEY_TOP) safeTopPx: number = 0;
  @StorageLink(SafeArea.KEY_BOTTOM) @Watch('onLayoutStateChanged') safeBottomPx: number = 0;
  /** 视频全屏播放期间不使用安全区 padding，画面直接铺满窗口 */
  @StorageLink(SafeArea.KEY_VIDEO_FULLSCREEN) videoFullscreen: boolean = false;
  /** 播放器页面全屏期间隐藏底部 TabBar */
  @StorageLink(SafeArea.KEY_PLAYER_IMMERSIVE) @Watch('onLayoutStateChanged') playerImmersive: boolean = false;
  private onSettingsChanged: () => void = () => {
    this.applySettings();
  };
  /** 最近一次测量到的窗口宽度（vp），用于设置变化时立即重算断点 */
  private lastWidthVp: number = 0;
  private onTabSettingChanged: () => void = () => {
    this.switchToDefaultTab();
    this.refreshSecondaryForCurrent();
  };

  private switchToDefaultTab(): void {
    const defaultTab: string = AppContainer.get().settings().defaultTab;
    this.currentTab = defaultTab === 'stream' ? 1 : (defaultTab === 'iptv' ? 2 : 0);
  }

  private refreshSecondaryForCurrent(): void {
    if (this.currentTab === 1) {
      this.refreshSecondary(this.streamStack);
    } else if (this.currentTab === 2) {
      this.refreshSecondary(this.iptvStack);
    } else if (this.currentTab === 0) {
      this.refreshSecondary(this.libStack);
    } else {
      this.secondaryPage = false;
    }
  }

  aboutToAppear(): void {
    this.switchToDefaultTab();
    this.syncContentBottom();
    this.applySettings();
    this.configureStack(this.libStack);
    this.configureStack(this.streamStack);
    this.configureStack(this.iptvStack);
    EventBus.on(BusKeys.SETTINGS_CHANGED, this.onSettingsChanged);
    EventBus.on(BusKeys.TAB_CHANGED, this.onTabSettingChanged);
  }

  /** 监听各 Tab 的路由栈：进入二级页面立即隐藏 TabBar */
  private configureStack(stack: NavPathStack): void {
    stack.setInterception({
      willShow: (from: NavDestinationContext | NavBar, to: NavDestinationContext | NavBar,
        operation: NavigationOperation, isAnimated: boolean): void => {
        if (operation === NavigationOperation.PUSH || operation === NavigationOperation.REPLACE) {
          this.secondaryPage = true;
        } else {
          this.refreshSecondary(stack);
        }
      },
      didShow: (from: NavDestinationContext | NavBar, to: NavDestinationContext | NavBar,
        operation: NavigationOperation, isAnimated: boolean): void => {
        this.refreshSecondary(stack);
      }
    });
  }

  private refreshSecondary(stack: NavPathStack): void {
    this.secondaryPage = stack.size() > 0;
  }

  /** lg/tv 断点使用左侧导航栏（官方建议：底部导航在 840vp 以上挪移到侧边） */
  private useSideBar(): boolean {
    // 以真实窗口宽度为准：开启「强制大屏布局」时断点会变成 tv，
    // 但窄屏设备不应被挤进侧栏，仍保留底部导航。
    if (this.lastWidthVp > 0) {
      return this.lastWidthVp >= 840;
    }
    return Layout.useSideBar(this.breakpoint);
  }

  private barHidden(): boolean {
    if (this.playerImmersive) {
      return true;
    }
    if (this.useSideBar()) {
      // 侧边导航常驻，进入二级页面也不隐藏，方便随时切换模块
      return false;
    }
    // 存储库在宽屏使用 Split：右侧详情仍保留 TabBar，方便随时切换到其他模块
    const splitLibrary: boolean = this.currentTab === 0 && Layout.useSplit(this.breakpoint);
    return this.secondaryPage && !splitLibrary;
  }

  /** 底部 TabBar 与侧边导航共用的切换逻辑 */
  private selectTab(index: number): void {
    this.currentTab = index;
    if (index === 1) {
      this.refreshSecondary(this.streamStack);
    } else if (index === 2) {
      this.refreshSecondary(this.iptvStack);
    } else if (index === 0) {
      this.refreshSecondary(this.libStack);
    } else {
      this.secondaryPage = false;
    }
  }

  aboutToDisappear(): void {
    EventBus.off(BusKeys.SETTINGS_CHANGED, this.onSettingsChanged);
    EventBus.off(BusKeys.TAB_CHANGED, this.onTabSettingChanged);
    AppContainer.get().shutdown();
  }

  private applySettings(): void {
    try {
      this.forceTv = AppContainer.get().settings().forceTvLayout;
      if (this.lastWidthVp > 0) {
        const next: Breakpoint = Layout.ofWidth(this.lastWidthVp, this.forceTv);
        if (next !== this.breakpoint) {
          this.breakpoint = next;
          this.syncContentBottom();
        }
      }
    } catch (err) {
      Logger.warn('Index', '读取设置失败');
    }
  }

  private navMode(): NavigationMode {
    if (this.playerImmersive) {
      return NavigationMode.Stack;
    }
    // 宽屏已经使用左侧模块导航，页面内部不再使用 Split：
    // 否则根页面会把内容挤进狭窄的 navBar，右侧留出大面积空白。
    return NavigationMode.Stack;
  }

  private navWidth(): number {
    return this.breakpoint === Breakpoint.TV ? 320 : 300;
  }

  private onLayoutStateChanged(): void {
    this.syncContentBottom();
  }

  /** 发布当前页面内容底部避让高度（px）：底部 TabBar 高度 + 底部手势区；侧边导航时只需避让手势区 */
  private syncContentBottom(): void {
    let bottomPx: number = this.safeBottomPx;
    if (!this.useSideBar() && !this.barHidden()) {
      bottomPx += this.getUIContext().vp2px(64);
    }
    AppStorage.setOrCreate<number>(SafeArea.KEY_CONTENT_BOTTOM, bottomPx);
  }

  @Builder
  tabBarItem($$: TabBarItemConfig) {
    Column() {
      Column({ space: 3 }) {
        SymbolGlyph($$.icon)
          .fontSize($$.selected ? 22 : 20)
          .fontColor([$$.selected ? $r('app.color.brand') : $r('app.color.text_secondary')])
        Text($$.title)
          .fontSize(10)
          .fontWeight($$.selected ? FontWeight.Medium : FontWeight.Normal)
          .fontColor($$.selected ? $r('app.color.brand') : $r('app.color.text_secondary'))
      }
      .padding({ left: 16, right: 16, top: 7, bottom: 7 })
      .borderRadius(20)
      .backgroundColor($$.selected ? $r('app.color.tab_selected_bg') : Color.Transparent)
      .border({ width: 1, color: $$.selected ? $r('app.color.tab_selected_border') : Color.Transparent })
      .animation({ duration: 220, curve: Curve.EaseOut })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  sideTabItem(item: SideTabItemConfig) {
    Row({ space: 12 }) {
      SymbolGlyph(item.icon)
        .fontSize(item.selected ? 22 : 20)
        .fontColor([item.selected ? $r('app.color.brand') : $r('app.color.text_secondary')])
      Text(item.title)
        .fontSize(16)
        .fontWeight(item.selected ? FontWeight.Medium : FontWeight.Normal)
        .fontColor(item.selected ? $r('app.color.brand') : $r('app.color.text_primary'))
        .layoutWeight(1)
      if (item.selected) {
        Column()
          .width(4)
          .height(20)
          .borderRadius(2)
          .backgroundColor($r('app.color.brand'))
      }
    }
    .width('100%')
    .height(58)
    .padding({ left: 16, right: 14 })
    .borderRadius(16)
    .backgroundColor(item.selected ? $r('app.color.tab_selected_bg') :
      (this.sideFocusIndex === item.index ? $r('app.color.brand_soft') : Color.Transparent))
    .border({
      width: this.sideFocusIndex === item.index ? 2 : 0,
      color: $r('app.color.focus_stroke')
    })
    .margin({ left: 10, right: 10, bottom: 8 })
    .focusable(true)
    .focusOnTouch(false)
    .onFocus(() => {
      this.sideFocusIndex = item.index;
    })
    .onBlur(() => {
      if (this.sideFocusIndex === item.index) {
        this.sideFocusIndex = -1;
      }
    })
    .onClick(() => this.selectTab(item.index))
  }

  @Builder
  sideRail() {
    Column() {
      Column({ space: 4 }) {
        Row({ space: 8 }) {
          SymbolGlyph(Symbols.storage())
            .fontSize(22)
            .fontColor([$r('app.color.brand')])
          Text('TomatoTV')
            .fontSize(20)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
        }
        .width('100%')
        Text('大屏模式')
          .fontSize(11)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: this.getUIContext().px2vp(this.safeTopPx) + 22, bottom: 22 })
      .alignItems(HorizontalAlign.Start)

      this.sideTabItem({ index: 0, title: '存储库', icon: Symbols.storage(), selected: this.currentTab === 0 })
      this.sideTabItem({ index: 1, title: '流媒体', icon: Symbols.stream(), selected: this.currentTab === 1 })
      this.sideTabItem({ index: 2, title: 'IPTV', icon: Symbols.tv(), selected: this.currentTab === 2 })
      this.sideTabItem({ index: 3, title: '设置', icon: Symbols.settings(), selected: this.currentTab === 3 })

      Blank()

      if (Layout.focusDriven(this.breakpoint, this.forceTv)) {
        Text('方向键移动焦点 · OK 确认')
          .fontSize(11)
          .fontColor($r('app.color.text_tertiary'))
          .width('100%')
          .padding({ left: 20, right: 20, bottom: this.getUIContext().px2vp(this.safeBottomPx) + 18 })
      }
    }
    .width(Layout.sideBarWidth(this.breakpoint))
    .height('100%')
    .backgroundColor($r('app.color.tabbar_glass'))
    .backdropBlur(24)
    .border({ width: { right: 1 }, color: $r('app.color.divider') })
  }

  build() {
    Stack() {
      AmbientBackground()
      Row() {
        if (this.useSideBar() && !this.playerImmersive) {
          this.sideRail()
        }
      Tabs({ barPosition: BarPosition.End, index: $$this.currentTab }) {
      TabContent() {
        Navigation(this.libStack) {
          HomePage({ stack: this.libStack, breakpoint: this.breakpoint })
        }
        .navDestination(this.libPageMap)
        .mode(this.navMode())
        .hideTitleBar(true)
        .navBarWidth(this.navWidth())
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
      }
      .tabBar(this.tabBarItem({ index: 0, title: '存储库', icon: Symbols.storage(), selected: this.currentTab === 0 }))

      TabContent() {
        Navigation(this.streamStack) {
          MediaStreamPage({ stack: this.streamStack, breakpoint: this.breakpoint })
        }
        .navDestination(this.streamPageMap)
        .mode(this.navMode())
        .hideTitleBar(true)
        .navBarWidth(this.navWidth())
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
      }
      .tabBar(this.tabBarItem({ index: 1, title: '流媒体', icon: Symbols.stream(), selected: this.currentTab === 1 }))

      TabContent() {
        Navigation(this.iptvStack) {
          IptvPage({ stack: this.iptvStack, breakpoint: this.breakpoint })
        }
        .navDestination(this.iptvPageMap)
        .mode(this.navMode())
        .hideTitleBar(true)
        .navBarWidth(this.navWidth())
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
      }
      .tabBar(this.tabBarItem({ index: 2, title: 'IPTV', icon: Symbols.tv(), selected: this.currentTab === 2 }))

      TabContent() {
        Column() {
          SettingsPage({ breakpoint: this.breakpoint })
        }
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
      }
      .tabBar(this.tabBarItem({ index: 3, title: '设置', icon: Symbols.settings(), selected: this.currentTab === 3 }))
    }
    .barPosition(BarPosition.End)
    .barMode(BarMode.Fixed)
    .barOverlap(!this.useSideBar())
    .barHeight(this.useSideBar() ? 0 : (this.barHidden() ? 0 : 64))
    .barBackgroundColor(this.useSideBar() ? Color.Transparent : $r('app.color.tabbar_glass'))
    .barBackgroundBlurStyle(this.useSideBar() ? BlurStyle.NONE : BlurStyle.Thin)
    .attributeModifier(new TabBarMaterialModifier(this.barHidden(), this.useSideBar(),
      8 + this.getUIContext().px2vp(this.safeBottomPx)))
    .scrollable(!this.barHidden() && !this.useSideBar())
    .layoutWeight(1)
    .height('100%')
    .backgroundColor(Color.Transparent)
    .onChange((index: number) => {
      this.selectTab(index);
    })
      }
      .width('100%')
      .height('100%')
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.surface'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
    .onAreaChange((_oldValue: Area, newValue: Area) => {
      // 断点必须按窗口宽度计算：若按 Tabs 区域（侧栏出现后变窄）计算，
      // 840vp 附近会出现“侧栏出现→宽度变小→退回底部导航”的来回震荡。
      const width: number = Number(newValue.width);
      if (Number.isFinite(width) && width > 0) {
        this.lastWidthVp = width;
        const next: Breakpoint = Layout.ofWidth(width, this.forceTv);
        if (next !== this.breakpoint) {
          this.breakpoint = next;
          // 断点变化会切换底部 TabBar / 侧边导航，需要重算内容底部避让
          this.syncContentBottom();
        }
      }
    })
  }

  @Builder
  libPageMap(name: string, param: object) {
    this.pageMapFor(this.libStack, name, param)
  }

  @Builder
  streamPageMap(name: string, param: object) {
    this.pageMapFor(this.streamStack, name, param)
  }

  @Builder
  iptvPageMap(name: string, param: object) {
    this.pageMapFor(this.iptvStack, name, param)
  }

  @Builder
  pageMapFor(stack: NavPathStack, name: string, param: object) {
    if (name === Routes.BROWSE) {
      BrowsePage({ stack: stack, param: param as BrowseParam, breakpoint: this.breakpoint })
    } else if (name === Routes.SOURCE_EDIT) {
      SourceEditPage({ stack: stack, param: param as SourceEditParam, breakpoint: this.breakpoint })
    } else if (name === Routes.TEXT_PREVIEW) {
      TextPreviewPage({ stack: stack, param: param as DocParam, breakpoint: this.breakpoint })
    } else if (name === Routes.DOC_PREVIEW) {
      DocPreviewPage({ stack: stack, param: param as DocParam, breakpoint: this.breakpoint })
    } else if (name === Routes.FILE_INFO) {
      FileInfoPage({ stack: stack, param: param as DocParam, breakpoint: this.breakpoint })
    } else if (name === Routes.IMAGE_VIEWER) {
      ImageViewerPage({ stack: stack, param: param as MediaParam })
    } else if (name === Routes.VIDEO) {
      VideoPlayerPage({ stack: stack, param: param as MediaParam })
    } else if (name === Routes.AUDIO) {
      AudioPlayerPage({ stack: stack, param: param as MediaParam })
    }
  }

}
