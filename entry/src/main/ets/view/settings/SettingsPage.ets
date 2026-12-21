import { promptAction, uiMaterial } from '@kit.ArkUI';
import { AppContainer } from '../../app/AppContainer';
import { AudioPlayMode } from '../../media/MediaTypes';
import { BusKeys, EventBus } from '../../utils/EventBus';
import { Symbols } from '../../components/Symbols';
import { GlassPageHeader } from '../../components/GlassPageHeader';
import { AmbientBackground } from '../../components/AmbientBackground';
import { SourceCacheStat } from '../../data/cache/RemoteCache';
import { Fmt } from '../../utils/Format';
import { ImageMemoryCache } from '../../utils/ImageMemoryCache';
import { ThumbnailService } from '../../utils/ThumbnailService';
import { WindowTheme } from '../../utils/WindowTheme';
import { SafeArea } from '../../utils/SafeArea';

const APP_VERSION: string = '1.0.0';

interface SettingRowItem {
  title: string;
  value: string;
  onTap: () => void;
}

/** 设置（规范 §7.13） */
@Component
export struct SettingsPage {
  @State forceTvLayout: boolean = false;
  @State epgUrl: string = '';
  @State iptvUrl: string = '';
  @State videoAutoPlayNext: boolean = true;
  @State playMode: string = AudioPlayMode.LIST;
  @State defaultTab: string = 'library';
  @State storageHistoryLimit: number = 50;
  @State iptvHistoryLimit: number = 50;
  /** none / iptv / epg */
  @State sheetMode: string = 'none';
  @State draftUrl: string = '';
  @State cacheFileCount: number = 0;
  @State cacheTotalBytes: number = 0;
  @State cacheSources: SourceCacheStat[] = [];
  @StorageLink(SafeArea.KEY_TOP) safeTopPx: number = 0;
  @StorageLink(SafeArea.KEY_CONTENT_BOTTOM) contentBottomPx: number = 0;
  private container: AppContainer = AppContainer.get();

  aboutToAppear(): void {
    WindowTheme.light();
    const settings = this.container.settings();
    this.forceTvLayout = settings.forceTvLayout;
    this.epgUrl = settings.epgUrl;
    this.iptvUrl = settings.iptvUrl;
    this.videoAutoPlayNext = settings.videoAutoPlayNext;
    this.playMode = settings.playMode;
    this.defaultTab = settings.defaultTab;
    this.storageHistoryLimit = settings.storageHistoryLimit;
    this.iptvHistoryLimit = settings.iptvHistoryLimit;
    this.refreshCache();
  }

  private openSheet(mode: string): void {
    this.sheetMode = mode;
    this.draftUrl = mode === 'iptv' ? this.iptvUrl : this.epgUrl;
  }

  private closeSheet(): void {
    this.sheetMode = 'none';
  }

  private saveSheet(): void {
    const url: string = this.draftUrl.trim();
    if (url.length > 0 && url.indexOf('://') < 0) {
      promptAction.showToast({ message: '请输入正确的链接地址' });
      return;
    }
    if (this.sheetMode === 'iptv') {
      if (url.length === 0) {
        promptAction.showToast({ message: '请输入 IPTV 播放列表链接' });
        return;
      }
      this.container.settingsStore.setIptvUrl(url);
      this.iptvUrl = url;
      promptAction.showToast({ message: 'IPTV 源已保存并开始解析' });
    } else if (this.sheetMode === 'epg') {
      this.container.settingsStore.setEpgUrl(url);
      this.epgUrl = url;
      promptAction.showToast({ message: 'EPG 地址已保存' });
    }
    EventBus.emit(BusKeys.SETTINGS_CHANGED);
    this.sheetMode = 'none';
  }

  private openCache(): void {
    this.refreshCache();
    this.sheetMode = 'cache';
  }

  private refreshCache(): void {
    const cache = this.container.cache;
    if (cache === null) {
      this.cacheFileCount = 0;
      this.cacheTotalBytes = 0;
      this.cacheSources = [];
      return;
    }
    const stats = cache.stats();
    this.cacheFileCount = stats.fileCount;
    this.cacheTotalBytes = stats.totalBytes;
    this.cacheSources = cache.statsBySource();
  }

  private sourceName(sourceId: string): string {
    const sources = this.container.sources();
    for (const source of sources) {
      if (source.id === sourceId) {
        return source.name;
      }
    }
    return '已删除的存储';
  }

  private clearSourceCache(sourceId: string): void {
    this.container.cache?.clearSource(sourceId);
    this.refreshCache();
    EventBus.emit(BusKeys.CACHE_CHANGED);
    promptAction.showToast({ message: '已清理该存储的缓存' });
  }

  private clearAllCache(): void {
    this.container.cache?.clearAll();
    ImageMemoryCache.get().clearAll();
    ThumbnailService.get().clear();
    this.refreshCache();
    EventBus.emit(BusKeys.CACHE_CHANGED);
    promptAction.showToast({ message: '缓存已清理' });
  }

  private playModeIndex(): number {
    if (this.playMode === AudioPlayMode.SINGLE) {
      return 1;
    }
    if (this.playMode === AudioPlayMode.SHUFFLE) {
      return 2;
    }
    return 0;
  }

  private setPlayModeByIndex(index: number): void {
    const mode: string = index === 1 ? AudioPlayMode.SINGLE :
      (index === 2 ? AudioPlayMode.SHUFFLE : AudioPlayMode.LIST);
    this.playMode = mode;
    this.container.settingsStore.setPlayMode(mode);
  }

  private defaultTabIndex(): number {
    if (this.defaultTab === 'stream') {
      return 1;
    }
    if (this.defaultTab === 'iptv') {
      return 2;
    }
    return 0;
  }

  private setDefaultTabByIndex(index: number): void {
    const tab: string = index === 1 ? 'stream' : (index === 2 ? 'iptv' : 'library');
    this.defaultTab = tab;
    this.container.settingsStore.setDefaultTab(tab);
    EventBus.emit(BusKeys.TAB_CHANGED);
    promptAction.showToast({ message: '已切换默认模块' });
  }

  private headerHeightVp(): number {
    return this.getUIContext().px2vp(this.safeTopPx) + GlassPageHeader.contentHeight();
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      AmbientBackground()

      Scroll() {
      Column({ space: 16 }) {
        Column().height(this.headerHeightVp())

        this.section('播放')
        Column() {
          Row({ space: 12 }) {
            Column({ space: 2 }) {
              Text('视频自动连播')
                .fontSize(15)
                .fontColor($r('app.color.text_primary'))
              Text('同目录视频播完后自动播放下一部')
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.videoAutoPlayNext })
              .selectedColor($r('app.color.brand'))
              .onChange((isOn: boolean) => {
                this.videoAutoPlayNext = isOn;
                this.container.settingsStore.setVideoAutoPlayNext(isOn);
              })
          }
          .width('100%')
          .padding(16)

          this.divider()

          Row({ space: 12 }) {
            Text('音频播放模式')
              .fontSize(15)
              .fontColor($r('app.color.text_primary'))
              .layoutWeight(1)
            Select([{ value: '列表循环' }, { value: '单曲循环' }, { value: '随机播放' }])
              .selected(this.playModeIndex())
              .value(AudioPlayMode.label(this.playMode))
              .width(140)
              .onSelect((index: number) => this.setPlayModeByIndex(index))
          }
          .width('100%')
          .padding(16)
        }
        .width('100%')
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius($r('app.float.radius_card'))

        this.section('历史记录')
        Column() {
          Column({ space: 6 }) {
            Row() {
              Text('存储库播放记录上限')
                .fontSize(15)
                .fontColor($r('app.color.text_primary'))
                .layoutWeight(1)
              Text(this.storageHistoryLimit === 0 ? '不记录' : `${this.storageHistoryLimit} 条`)
                .fontSize(13)
                .fontColor($r('app.color.text_secondary'))
            }
            .width('100%')
            Slider({ value: this.storageHistoryLimit, min: 0, max: 300, step: 10 })
              .width('100%')
              .selectedColor($r('app.color.brand'))
              .onChange((value: number, mode: SliderChangeMode) => {
                this.storageHistoryLimit = Math.round(value);
                if (mode === SliderChangeMode.End) {
                  this.container.settingsStore.setStorageHistoryLimit(value);
                }
              })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 8 })

          this.divider()

          Column({ space: 6 }) {
            Row() {
              Text('IPTV 播放记录上限')
                .fontSize(15)
                .fontColor($r('app.color.text_primary'))
                .layoutWeight(1)
              Text(this.iptvHistoryLimit === 0 ? '不记录' : `${this.iptvHistoryLimit} 条`)
                .fontSize(13)
                .fontColor($r('app.color.text_secondary'))
            }
            .width('100%')
            Slider({ value: this.iptvHistoryLimit, min: 0, max: 300, step: 10 })
              .width('100%')
              .selectedColor($r('app.color.brand'))
              .onChange((value: number, mode: SliderChangeMode) => {
                this.iptvHistoryLimit = Math.round(value);
                if (mode === SliderChangeMode.End) {
                  this.container.settingsStore.setIptvHistoryLimit(value);
                }
              })
          }
          .width('100%')
          .padding({ left: 16, right: 16, top: 14, bottom: 8 })

          Text('设置为 0 时不记录；调整后仅影响之后新增的记录。')
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .width('100%')
            .padding({ left: 16, right: 16, bottom: 14 })
        }
        .width('100%')
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius($r('app.float.radius_card'))

        this.section('界面')
        Column() {
          Row({ space: 12 }) {
            Column({ space: 2 }) {
              Text('强制大屏布局')
                .fontSize(15)
                .fontColor($r('app.color.text_primary'))
              Text('按智慧屏形态显示：大卡片、焦点导航')
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Toggle({ type: ToggleType.Switch, isOn: this.forceTvLayout })
              .selectedColor($r('app.color.brand'))
              .onChange((isOn: boolean) => {
                this.forceTvLayout = isOn;
                this.container.settingsStore.setForceTvLayout(isOn);
                EventBus.emit(BusKeys.SETTINGS_CHANGED);
              })
          }
          .width('100%')
          .padding(16)

          this.divider()

          Row({ space: 12 }) {
            Column({ space: 2 }) {
              Text('启动默认模块')
                .fontSize(15)
                .fontColor($r('app.color.text_primary'))
              Text('下次启动时默认进入的页面')
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
            Select([{ value: '存储库' }, { value: '流媒体' }, { value: 'IPTV' }])
              .selected(this.defaultTabIndex())
              .value(this.defaultTab === 'stream' ? '流媒体' :
                (this.defaultTab === 'iptv' ? 'IPTV' : '存储库'))
              .width(120)
              .onSelect((index: number) => this.setDefaultTabByIndex(index))
          }
          .width('100%')
          .padding(16)
        }
        .width('100%')
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius($r('app.float.radius_card'))

        this.section('IPTV')
        Column() {
          this.settingRow({
            title: '播放列表源',
            value: this.iptvUrl.length > 0 ? this.iptvUrl : '未设置',
            onTap: () => this.openSheet('iptv')
          })
          this.divider()
          this.settingRow({
            title: 'EPG 地址',
            value: this.epgUrl.length > 0 ? this.epgUrl : '未设置',
            onTap: () => this.openSheet('epg')
          })
          this.divider()
          Text('支持 m3u / m3u8 / txt 播放列表；EPG（XMLTV）用于补充频道台标。')
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .width('100%')
            .padding({ left: 16, right: 16, top: 10, bottom: 14 })
        }
        .width('100%')
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius($r('app.float.radius_card'))

        this.section('存储')
        Column() {
          this.settingRow({
            title: '缓存',
            value: `${this.cacheFileCount} 个文件 · ${Fmt.size(this.cacheTotalBytes)}`,
            onTap: () => this.openCache()
          })
        }
        .width('100%')
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius($r('app.float.radius_card'))

        this.section('关于')
        Column({ space: 6 }) {
          Row() {
            Text('TomatoTV')
              .fontSize(15)
              .fontColor($r('app.color.text_primary'))
              .layoutWeight(1)
            Text(`版本 ${APP_VERSION}`)
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
          }
          .width('100%')
          Text('HarmonyOS NEXT 原生实现的本地与网络文件管理器。开源许可：Apache-2.0')
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .width('100%')
        }
        .width('100%')
        .padding(16)
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius($r('app.float.radius_card'))

        Column().height(this.getUIContext().px2vp(this.contentBottomPx) + 8)
      }
      .width('100%')
      .padding({ left: 16, right: 16, top: 8, bottom: 8 })
      .alignItems(HorizontalAlign.Start)
    }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .backgroundColor(Color.Transparent)

      GlassPageHeader({ title: '设置' })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.surface'))
    .bindSheet(this.sheetMode !== 'none', this.settingSheet(), {
      height: this.sheetMode === 'cache' ? 560 : 360,
      dragBar: true,
      showClose: false,
      systemMaterial: new uiMaterial.ImmersiveMaterial(),
      onDisappear: () => {
        this.sheetMode = 'none';
      }
    })
  }

  @Builder
  section(title: string) {
    Row({ space: 8 }) {
      Column()
        .width(4)
        .height(14)
        .borderRadius(2)
        .linearGradient({ angle: 180, colors: [['#E54835', 0], ['#8B7CF6', 1]] })
      Text(title)
        .fontSize(13)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_secondary'))
    }
    .width('100%')
    .padding({ left: 4 })
  }

  @Builder
  divider() {
    Divider()
      .strokeWidth(1)
      .color($r('app.color.surface'))
      .margin({ left: 16, right: 16 })
  }

  @Builder
  settingRow($$: SettingRowItem) {
    Row({ space: 12 }) {
      Column({ space: 3 }) {
        Text($$.title)
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .width('100%')
        Text($$.value)
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      SymbolGlyph(Symbols.forward())
        .fontSize(16)
        .fontColor([$r('app.color.text_tertiary')])
    }
    .width('100%')
    .padding(16)
    .focusable(true)
    .onClick($$.onTap)
  }

  @Builder
  settingSheet() {
    if (this.sheetMode === 'cache') {
      this.cacheSheet()
    } else {
      this.urlSheet()
    }
  }

  @Builder
  cacheSheet() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Text('缓存管理')
          .fontSize(18)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
        if (this.cacheSources.length > 0) {
          Button('清空全部')
            .height(32)
            .fontSize(13)
            .backgroundColor($r('app.color.surface_card'))
            .fontColor($r('app.color.brand'))
            .onClick(() => this.clearAllCache())
        }
      }
      .width('100%')

      Text(`${this.cacheFileCount} 个文件 · 共 ${Fmt.size(this.cacheTotalBytes)}`)
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')

      if (this.cacheSources.length === 0) {
        Column({ space: 8 }) {
          SymbolGlyph(Symbols.trash())
            .fontSize(36)
            .fontColor([$r('app.color.text_tertiary')])
          Text('暂无缓存')
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        List({ space: 8 }) {
          ForEach(this.cacheSources, (stat: SourceCacheStat) => {
            ListItem() {
              Row({ space: 8 }) {
                Column({ space: 3 }) {
                  Text(this.sourceName(stat.sourceId))
                    .fontSize(14)
                    .fontColor($r('app.color.text_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                  Text(`${stat.fileCount} 个文件 · ${Fmt.size(stat.totalBytes)}`)
                    .fontSize(11)
                    .fontColor($r('app.color.text_secondary'))
                    .width('100%')
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                Button('清理')
                  .type(ButtonType.Capsule)
                  .height(32)
                  .fontSize(12)
                  .backgroundColor($r('app.color.surface_card'))
                  .fontColor($r('app.color.brand'))
                  .onClick(() => this.clearSourceCache(stat.sourceId))
              }
              .width('100%')
              .padding({ left: 12, right: 8, top: 10, bottom: 10 })
              .backgroundColor($r('app.color.surface_card'))
              .borderRadius($r('app.float.radius_small'))
            }
          }, (stat: SourceCacheStat) => stat.sourceId)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
      }

      Text('缓存只写入应用私有目录，清理后远程文件会在下次打开时重新加载。')
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding(16)
    .alignItems(HorizontalAlign.Start)
  }

  @Builder
  urlSheet() {
    Column({ space: 16 }) {
      Text(this.sheetMode === 'iptv' ? 'IPTV 播放列表' : 'EPG 地址')
        .fontSize(18)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .width('100%')

      TextInput({
        text: this.draftUrl,
        placeholder: this.sheetMode === 'iptv' ? 'https://example.com/playlist.m3u' :
          'https://example.com/epg.xml'
      })
        .height(44)
        .fontSize(14)
        .backgroundColor($r('app.color.surface_card'))
        .borderRadius($r('app.float.radius_small'))
        .onChange((value: string) => {
          this.draftUrl = value;
        })

      Text(this.sheetMode === 'iptv' ?
        '保存后 IPTV 页面会重新拉取并解析频道。' :
        '用于解析 XMLTV 频道台标，播放列表自带台标时优先使用列表内台标。')
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .width('100%')

      Row({ space: 12 }) {
        Button('取消')
          .type(ButtonType.Capsule)
          .height(42)
          .layoutWeight(1)
          .backgroundColor($r('app.color.surface_card'))
          .fontColor($r('app.color.text_primary'))
          .onClick(() => this.closeSheet())
        Button(this.sheetMode === 'iptv' ? '保存并解析' : '保存')
          .type(ButtonType.Capsule)
          .height(42)
          .layoutWeight(1)
          .backgroundColor($r('app.color.brand'))
          .fontColor(Color.White)
          .onClick(() => this.saveSheet())
      }
      .width('100%')
    }
    .width('100%')
    .height('100%')
    .padding({ left: 20, right: 20, top: 12, bottom: 20 })
    .alignItems(HorizontalAlign.Start)
  }
}
