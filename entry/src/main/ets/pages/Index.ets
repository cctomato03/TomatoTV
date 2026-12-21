import { uiMaterial } from '@kit.ArkUI';
import { Breakpoint, Layout } from '../utils/Breakpoint';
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

  private barHidden(): boolean {
    if (this.playerImmersive) {
      return true;
    }
    // 存储库在宽屏使用 Split：右侧详情仍保留 TabBar，方便随时切换到其他模块
    const splitLibrary: boolean = this.currentTab === 0 && Layout.useSplit(this.breakpoint);
    return this.secondaryPage && !splitLibrary;
  }

  aboutToDisappear(): void {
    EventBus.off(BusKeys.SETTINGS_CHANGED, this.onSettingsChanged);
    EventBus.off(BusKeys.TAB_CHANGED, this.onTabSettingChanged);
    AppContainer.get().shutdown();
  }

  private applySettings(): void {
    try {
      this.forceTv = AppContainer.get().settings().forceTvLayout;
    } catch (err) {
      Logger.warn('Index', '读取设置失败');
    }
  }

  private navMode(): NavigationMode {
    if (this.playerImmersive) {
      return NavigationMode.Stack;
    }
    return Layout.useSplit(this.breakpoint) ? NavigationMode.Split : NavigationMode.Stack;
  }

  private navWidth(): number {
    return this.breakpoint === Breakpoint.TV ? 320 : 300;
  }

  private floatingTabStyle(): FloatingTabBarStyle | undefined {
    if (this.barHidden()) {
      return undefined;
    }
    return {
      barBottomMargin: 8 + this.getUIContext().px2vp(this.safeBottomPx),
      systemMaterial: new uiMaterial.ImmersiveMaterial({})
    };
  }

  private onLayoutStateChanged(): void {
    this.syncContentBottom();
  }

  /** 发布当前页面内容底部避让高度（px）：TabBar 高度 + 底部手势区 */
  private syncContentBottom(): void {
    let bottomPx: number = this.safeBottomPx;
    if (!this.barHidden()) {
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

  build() {
    Stack() {
      AmbientBackground()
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
        .mode(NavigationMode.Stack)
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
        .mode(NavigationMode.Stack)
        .hideTitleBar(true)
        .navBarWidth(this.navWidth())
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
      }
      .tabBar(this.tabBarItem({ index: 2, title: 'IPTV', icon: Symbols.tv(), selected: this.currentTab === 2 }))

      TabContent() {
        Column() {
          SettingsPage()
        }
        .width('100%')
        .height('100%')
        .backgroundColor(Color.Transparent)
      }
      .tabBar(this.tabBarItem({ index: 3, title: '设置', icon: Symbols.settings(), selected: this.currentTab === 3 }))
    }
    .barPosition(BarPosition.End)
    .barMode(BarMode.Fixed)
    .barOverlap(true)
    .barHeight(this.barHidden() ? 0 : 64)
    .barFloatingStyle(this.floatingTabStyle())
    .barBackgroundColor($r('app.color.tabbar_glass'))
    .barBackgroundBlurStyle(BlurStyle.Thin)
    .systemMaterial(new uiMaterial.ImmersiveMaterial({}))
    .scrollable(!this.barHidden())
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Transparent)
    .onChange((index: number) => {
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
    })
    .onAreaChange((_oldValue: Area, newValue: Area) => {
      const width: number = Number(newValue.width);
      if (Number.isFinite(width) && width > 0) {
        this.breakpoint = Layout.ofWidth(width, this.forceTv);
      }
    })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.surface'))
    .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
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
      SourceEditPage({ stack: stack, param: param as SourceEditParam })
    } else if (name === Routes.TEXT_PREVIEW) {
      TextPreviewPage({ stack: stack, param: param as DocParam })
    } else if (name === Routes.DOC_PREVIEW) {
      DocPreviewPage({ stack: stack, param: param as DocParam })
    } else if (name === Routes.FILE_INFO) {
      FileInfoPage({ stack: stack, param: param as DocParam })
    } else if (name === Routes.IMAGE_VIEWER) {
      ImageViewerPage({ stack: stack, param: param as MediaParam })
    } else if (name === Routes.VIDEO) {
      VideoPlayerPage({ stack: stack, param: param as MediaParam })
    } else if (name === Routes.AUDIO) {
      AudioPlayerPage({ stack: stack, param: param as MediaParam })
    }
  }

}
