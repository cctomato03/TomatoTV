import { promptAction } from '@kit.ArkUI';
import { AppContainer } from '../../app/AppContainer';
import { BusKeys, EventBus } from '../../utils/EventBus';
import { CachePage } from '../cache/CachePage';
import { WindowTheme } from '../../utils/WindowTheme';

const APP_VERSION: string = '1.0.0';

/** 设置（规范 §7.13） */
@Component
export struct SettingsPage {
  @State forceTvLayout: boolean = false;
  @State cacheLimitMb: number = 512;
  @State epgUrl: string = '';
  @State iptvUrl: string = '';
  private container: AppContainer = AppContainer.get();

  aboutToAppear(): void {
    WindowTheme.light();
    const settings = this.container.settings();
    this.forceTvLayout = settings.forceTvLayout;
    this.cacheLimitMb = settings.cacheLimitMb;
    this.epgUrl = settings.epgUrl;
    this.iptvUrl = settings.iptvUrl;
  }

  private saveEpgUrl(): void {
    this.container.settingsStore.setEpgUrl(this.epgUrl);
    EventBus.emit(BusKeys.SETTINGS_CHANGED);
    promptAction.showToast({ message: 'EPG 地址已保存' });
  }

  private saveIptvUrl(): void {
    const url: string = this.iptvUrl.trim();
    if (url.length === 0) {
      promptAction.showToast({ message: '请输入 IPTV 播放列表链接' });
      return;
    }
    this.container.settingsStore.setIptvUrl(url);
    this.iptvUrl = url;
    EventBus.emit(BusKeys.SETTINGS_CHANGED);
    promptAction.showToast({ message: 'IPTV 源已保存并开始解析' });
  }

  build() {
    Scroll() {
      Column({ space: 20 }) {
          this.section('大屏与智慧屏')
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
          .padding(12)
          .backgroundColor($r('app.color.surface_card'))
          .borderRadius($r('app.float.radius_small'))

          this.section('IPTV')
          Column({ space: 8 }) {
            Text('IPTV 播放列表链接')
              .fontSize(15)
              .fontColor($r('app.color.text_primary'))
              .width('100%')
            TextInput({ text: this.iptvUrl, placeholder: 'https://example.com/playlist.m3u' })
              .height(42)
              .fontSize(13)
              .backgroundColor($r('app.color.surface'))
              .borderRadius($r('app.float.radius_small'))
              .onChange((value: string) => {
                this.iptvUrl = value;
              })
              .onSubmit(() => this.saveIptvUrl())
            Row({ space: 8 }) {
              Button('添加并解析')
                .type(ButtonType.Capsule)
                .height(38)
                .backgroundColor($r('app.color.brand'))
                .fontColor(Color.White)
                .onClick(() => this.saveIptvUrl())
            }
            .width('100%')
            .justifyContent(FlexAlign.End)
            Text('支持 m3u / m3u8 / txt，保存后 IPTV 页面会按分类展示频道。')
              .fontSize(12)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')

            Divider()
              .color($r('app.color.surface'))

            Text('EPG 地址')
              .fontSize(15)
              .fontColor($r('app.color.text_primary'))
              .width('100%')
            TextInput({ text: this.epgUrl, placeholder: 'https://example.com/epg.xml' })
              .height(42)
              .fontSize(13)
              .backgroundColor($r('app.color.surface'))
              .borderRadius($r('app.float.radius_small'))
              .onChange((value: string) => {
                this.epgUrl = value;
              })
              .onSubmit(() => this.saveEpgUrl())
              .onBlur(() => this.saveEpgUrl())
            Text('用于解析 XMLTV 电子节目单中的频道台标，IPTV 卡片会优先使用播放列表中的台标，缺失时从 EPG 匹配。')
              .fontSize(12)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')
          }
          .width('100%')
          .padding(12)
          .backgroundColor($r('app.color.surface_card'))
          .borderRadius($r('app.float.radius_small'))
          .alignItems(HorizontalAlign.Start)

          this.section('存储')
          CachePage()

          Row({ space: 12 }) {
            Column({ space: 2 }) {
              Text(`缓存上限 ${this.cacheLimitMb} MB`)
                .fontSize(15)
                .fontColor($r('app.color.text_primary'))
              Text('超出后按最近使用时间清理')
                .fontSize(12)
                .fontColor($r('app.color.text_secondary'))
            }
            .alignItems(HorizontalAlign.Start)
            .layoutWeight(1)
          }
          .width('100%')
          .padding(12)
          .backgroundColor($r('app.color.surface_card'))
          .borderRadius($r('app.float.radius_small'))

          Slider({ value: this.cacheLimitMb, min: 64, max: 4096, step: 64 })
            .width('100%')
            .selectedColor($r('app.color.brand'))
            .onChange((value: number, mode: SliderChangeMode) => {
              this.cacheLimitMb = Math.round(value);
              if (mode === SliderChangeMode.End) {
                this.container.settingsStore.setCacheLimitMb(value);
                this.container.cache?.pruneToLimit(value);
                promptAction.showToast({ message: `缓存上限已设为 ${Math.round(value)} MB` });
              }
            })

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
          .padding(12)
          .backgroundColor($r('app.color.surface_card'))
          .borderRadius($r('app.float.radius_small'))
        }
        .width('100%')
        .padding(16)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .backgroundColor($r('app.color.surface'))
  }

  @Builder
  section(title: string) {
    Text(title)
      .fontSize(13)
      .fontColor($r('app.color.text_secondary'))
      .width('100%')
  }

}
