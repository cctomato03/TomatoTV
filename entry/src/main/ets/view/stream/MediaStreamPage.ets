import { promptAction } from '@kit.ArkUI';
import { AppContainer } from '../../app/AppContainer';
import { StreamHistoryStore, StreamLink } from '../../data/store/StreamHistoryStore';
import { Breakpoint } from '../../utils/Breakpoint';
import { MediaParam, Routes } from '../../navigation/AppNav';
import { PreviewKind } from '../../model/FileKinds';
import { Symbols } from '../../components/Symbols';
import { GlassPageHeader } from '../../components/GlassPageHeader';
import { AmbientBackground } from '../../components/AmbientBackground';
import { IptvParser } from '../../utils/IptvParser';
import { PairingForm, PairingPage, PairingServer, PairingSession } from '../../utils/PairingServer';
import { QrCode } from '../../utils/QrCode';
import { QrView } from '../../components/QrView';
import { Logger } from '../../utils/Logger';
import { WindowTheme } from '../../utils/WindowTheme';
import { SafeArea } from '../../utils/SafeArea';

/** 流媒体（规范扩展）：输入网络流地址后跳转视频播放页 */
@Component
export struct MediaStreamPage {
  stack: NavPathStack = new NavPathStack();
  @Prop breakpoint: Breakpoint = Breakpoint.SM;
  @State url: string = '';
  @State focused: boolean = false;
  @State history: StreamLink[] = [];
  @State pairingVisible: boolean = false;
  @State pairingUrl: string = '';
  @State pairingError: string = '';
  @State qrMatrix: boolean[][] = [];
  @StorageLink(SafeArea.KEY_TOP) safeTopPx: number = 0;
  @StorageLink(SafeArea.KEY_CONTENT_BOTTOM) contentBottomPx: number = 0;

  private container: AppContainer = AppContainer.get();
  private historyStore: StreamHistoryStore = new StreamHistoryStore();
  private inputController: TextInputController = new TextInputController();
  private pairingServer: PairingServer | null = null;

  aboutToAppear(): void {
    WindowTheme.light();
    const context = this.container.context();
    if (context !== null) {
      this.historyStore.init(context);
    }
    this.history = this.historyStore.list();
    // 进入页面不自动弹出键盘
    setTimeout(() => {
      this.getUIContext().getFocusController().clearFocus();
    }, 80);
  }

  aboutToDisappear(): void {
    this.stopPairing();
  }

  private openPairing(): void {
    this.pairingError = '';
    this.qrMatrix = [];
    this.pairingUrl = '';
    this.pairingVisible = true;
    const page: PairingPage = {
      title: 'TomatoTV 流媒体地址',
      hint: '填写网络流媒体地址后提交，提交后本链接失效。',
      label: '流媒体地址',
      placeholder: 'https://example.com/live.m3u8'
    };
    const server: PairingServer = new PairingServer((form: PairingForm) => {
      this.url = form.url.trim();
    }, () => {
      promptAction.showToast({ message: '已填入流媒体地址，请核对后打开链接' });
      setTimeout(() => {
        this.pairingVisible = false;
        this.stopPairing();
      }, 400);
    }, page);
    this.pairingServer = server;
    server.start().then((session: PairingSession) => {
      this.pairingUrl = session.url;
      this.qrMatrix = QrCode.encode(session.url) ?? [];
      if (this.qrMatrix.length === 0) {
        this.pairingError = '地址过长，无法生成二维码，请手动输入下面的地址';
      }
    }).catch((err: Error) => {
      Logger.error('MediaStreamPage', '启动局域网服务失败', err);
      this.pairingError = '无法启动局域网服务，请检查网络后重试';
    });
  }

  private stopPairing(): void {
    const server: PairingServer | null = this.pairingServer;
    this.pairingServer = null;
    this.pairingUrl = '';
    this.qrMatrix = [];
    if (server !== null) {
      server.stop();
    }
  }

  private applyProtocol(protocol: string): void {
    const prefix: string = `${protocol.toLowerCase()}://`;
    const index: number = this.url.indexOf('://');
    this.url = index >= 0 ? prefix + this.url.substring(index + 3) : prefix + this.url;
  }

  private openUrl(): void {
    this.playUrl(this.url.trim(), true);
  }

  private playUrl(target: string, remember: boolean): void {
    if (target.length === 0) {
      promptAction.showToast({ message: '请输入流媒体地址' });
      return;
    }
    if (!IptvParser.isUrl(target)) {
      promptAction.showToast({ message: '地址格式不正确，请以 http(s)/rtsp/rtmp 等开头' });
      return;
    }
    const name: string = MediaStreamPage.nameOf(target);
    if (remember) {
      this.historyStore.add(name, target);
      this.history = this.historyStore.list();
    }
    const param: MediaParam = {
      sourceId: '',
      path: target,
      name: name,
      kind: PreviewKind.VIDEO,
      size: 0,
      streamUrl: target
    };
    this.stack.pushPathByName(Routes.VIDEO, param);
  }

  private removeHistory(url: string): void {
    this.historyStore.remove(url);
    this.history = this.historyStore.list();
  }

  private static nameOf(url: string): string {
    let clean: string = url;
    const query: number = clean.indexOf('?');
    if (query >= 0) {
      clean = clean.substring(0, query);
    }
    const slash: number = clean.lastIndexOf('/');
    let name: string = slash >= 0 ? clean.substring(slash + 1) : clean;
    if (name.length === 0) {
      name = '流媒体';
    }
    try {
      name = decodeURIComponent(name);
    } catch (err) {
      // 保留原始名称
    }
    return name;
  }

  private headerHeightVp(): number {
    return this.getUIContext().px2vp(this.safeTopPx) + GlassPageHeader.contentHeight();
  }

  /** 内容区最大宽度：标题栏与表单使用同一限宽，宽屏下保持左右对齐 */
  private contentMaxWidth(): number {
    if (this.breakpoint === Breakpoint.SM) {
      return 0;
    }
    return this.breakpoint === Breakpoint.TV ? 920 : 720;
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      AmbientBackground()

    Column() {
      Column() {
        Scroll() {
          Column() {
            Column().height(this.headerHeightVp() + 16)
            Column({ space: 12 }) {
              Row({ space: 4 }) {
                SymbolGlyph(Symbols.link())
                  .fontSize(18)
                  .fontColor([$r('app.color.text_secondary')])
                TextInput({ text: this.url, placeholder: 'https://example.com/live.m3u8',
                  controller: this.inputController })
                  .layoutWeight(1)
                  .height(44)
                  .fontSize(14)
                  .padding({ left: 0, right: 0 })
                  .backgroundColor(Color.Transparent)
                  .onChange((value: string) => {
                    this.url = value;
                  })
                  .onSubmit(() => {
                    this.inputController.stopEditing();
                  })
              }
              .width('100%')
              .padding({ left: 12, right: 12 })
              .backgroundColor($r('app.color.surface_card'))
              .borderRadius($r('app.float.radius_small'))
              .border({
                width: 1,
                color: this.focused ? $r('app.color.brand') : Color.Transparent
              })
              .onFocus(() => {
                this.focused = true;
              })
              .onBlur(() => {
                this.focused = false;
              })

              Row({ space: 8 }) {
                ForEach(['HTTP', 'RTSP', 'RTMP', 'UDP'], (protocol: string) => {
                  Text(protocol)
                    .fontSize(11)
                    .fontColor($r('app.color.brand'))
                    .padding({ left: 10, right: 10, top: 5, bottom: 5 })
                    .backgroundColor($r('app.color.glass_chip'))
                    .borderRadius(12)
                    .focusable(true)
                    .focusOnTouch(false)
                    .onClick(() => this.applyProtocol(protocol))
                }, (protocol: string) => protocol)
              }
              .width('100%')

              Button('打开链接')
                .type(ButtonType.Capsule)
                .height(46)
                .width('100%')
                .backgroundColor($r('app.color.brand'))
                .fontColor(Color.White)
                .focusable(true)
                .enabled(this.url.trim().length > 0)
                .onClick(() => this.openUrl())

              // 大屏上可用手机扫码填写地址，避免用遥控器/键盘输入长链接
              if (this.breakpoint !== Breakpoint.SM) {
                Button('手机扫码填写')
                  .type(ButtonType.Capsule)
                  .height(42)
                  .width('100%')
                  .backgroundColor($r('app.color.glass_chip'))
                  .fontColor($r('app.color.brand'))
                  .focusable(true)
                  .onClick(() => this.openPairing())
                  .accessibilityText('手机扫码填写流媒体地址')
              }
            }
            .width('100%')
            .padding(16)
            .backgroundColor($r('app.color.surface_card'))
            .borderRadius($r('app.float.radius_card'))

            Text('支持 HTTP(S)、RTSP、RTMP、UDP 等常见流媒体地址。')
              .fontSize(12)
              .fontColor($r('app.color.text_secondary'))
              .width('100%')
              .padding({ top: 12 })

            if (this.history.length > 0) {
              Column({ space: 8 }) {
                Text('最近链接')
                  .fontSize(13)
                  .fontColor($r('app.color.text_secondary'))
                  .width('100%')
                  .padding({ top: 16 })

                ForEach(this.history, (item: StreamLink, index: number) => {
                  Row({ space: 8 }) {
                    Column({ space: 2 }) {
                      Text(item.name)
                        .fontSize(14)
                        .fontColor($r('app.color.text_primary'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .width('100%')
                      Text(item.url)
                        .fontSize(11)
                        .fontColor($r('app.color.text_secondary'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .width('100%')
                    }
                    .layoutWeight(1)
                    .alignItems(HorizontalAlign.Start)
                    .onClick(() => {
                      this.url = item.url;
                    })

                    Button({ type: ButtonType.Circle }) {
                      SymbolGlyph(Symbols.trash())
                        .fontSize(18)
                        .fontColor([$r('app.color.text_secondary')])
                    }
                    .width(36)
                    .height(36)
                    .backgroundColor(Color.Transparent)
                    .onClick(() => this.removeHistory(item.url))
                    .accessibilityText('删除链接')
                  }
                  .width('100%')
                  .padding({ left: 12, right: 8, top: 10, bottom: 10 })
                  .backgroundColor($r('app.color.surface_card'))
                  .borderRadius($r('app.float.radius_small'))
                  .focusable(true)
                  .focusOnTouch(false)
                  .onClick(() => {
                    this.url = item.url;
                  })
                }, (item: StreamLink, index: number) => `${item.url}_${index}`)
              }
              .width('100%')
            }
            Column().height(this.getUIContext().px2vp(this.contentBottomPx) + 8)
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)
          .padding({ bottom: 20 })
        }
        .layoutWeight(1)
        .width('100%')
        .align(Alignment.Top)
        .scrollBar(BarState.Off)
      }
      .width('100%')
      .layoutWeight(1)
      .constraintSize({ maxWidth: this.breakpoint === Breakpoint.SM ? '100%' :
        (this.breakpoint === Breakpoint.TV ? 920 : 720) })
      .padding({ left: 16, right: 16 })
    }
    .width('100%')
    .height('100%')
    .justifyContent(FlexAlign.Start)
    .alignItems(HorizontalAlign.Center)
    .backgroundColor(Color.Transparent)

      GlassPageHeader({ title: '流媒体', maxContentWidth: this.contentMaxWidth() })
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.surface'))
    .bindSheet(this.pairingVisible, this.pairingSheet(), {
      height: 560,
      preferType: this.breakpoint === Breakpoint.SM ? SheetType.BOTTOM : SheetType.CENTER,
      dragBar: true,
      showClose: false,
      onDisappear: () => {
        this.pairingVisible = false;
        this.stopPairing();
      }
    })
  }

  @Builder
  pairingSheet() {
    Column({ space: 12 }) {
      Text('手机扫码填写')
        .fontSize(17)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .width('100%')

      if (this.qrMatrix.length > 0) {
        QrView({ matrix: this.qrMatrix, edge: 220 })
      } else if (this.pairingError.length > 0) {
        Text(this.pairingError)
          .fontSize(13)
          .fontColor($r('app.color.brand'))
          .width('100%')
          .textAlign(TextAlign.Center)
      } else {
        LoadingProgress()
          .width(36)
          .height(36)
          .color($r('app.color.brand'))
      }

      if (this.pairingUrl.length > 0) {
        Text(this.pairingUrl)
          .fontSize(13)
          .fontColor($r('app.color.text_primary'))
          .copyOption(CopyOptions.LocalDevice)
          .textAlign(TextAlign.Center)
          .width('100%')
      }

      Text('手机与大屏需在同一局域网；提交后本链接立即失效，关闭此窗口会停止服务。')
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .textAlign(TextAlign.Center)
        .width('100%')

      Button('关闭')
        .type(ButtonType.Capsule)
        .height(40)
        .width('100%')
        .backgroundColor($r('app.color.surface_card'))
        .fontColor($r('app.color.text_primary'))
        .focusable(true)
        .onClick(() => {
          this.pairingVisible = false;
          this.stopPairing();
        })
    }
    .width('100%')
    .padding(20)
    .alignItems(HorizontalAlign.Center)
  }

}
