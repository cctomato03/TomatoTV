import { promptAction } from '@kit.ArkUI';
import { common, Want } from '@kit.AbilityKit';
import { fileUri } from '@kit.CoreFileKit';
import { AppContainer } from '../../app/AppContainer';
import { FileSource } from '../../model/FileSource';
import { FileKinds } from '../../model/FileKinds';
import { DocParam, NavDefaults } from '../../navigation/AppNav';
import { Fmt } from '../../utils/Format';
import { Symbols } from '../../components/Symbols';
import { Logger } from '../../utils/Logger';
import { WindowTheme } from '../../utils/WindowTheme';
import { GlassPageHeader } from '../../components/GlassPageHeader';
import { SafeArea } from '../../utils/SafeArea';
import { Breakpoint } from '../../utils/Breakpoint';

/** 文件信息 + 系统“打开方式”（规范 §6 其他类型路由） */
@Component
export struct FileInfoPage {
  @StorageLink(SafeArea.KEY_TOP) safeTopPx: number = 0;
  @StorageLink(SafeArea.KEY_CONTENT_BOTTOM) contentBottomPx: number = 0;
  stack: NavPathStack = new NavPathStack();
  param: DocParam = NavDefaults.doc();
  @Prop breakpoint: Breakpoint = Breakpoint.SM;
  private container: AppContainer = AppContainer.get();

  aboutToAppear(): void {
    WindowTheme.light();
  }

  private async openWithSystem(): Promise<void> {
    const context: common.UIAbilityContext = this.container.requireContext();
    const source: FileSource | null = this.container.findSource(this.param.sourceId);
    if (source === null) {
      promptAction.showToast({ message: '来源不存在' });
      return;
    }
    try {
      const localPath: string = await this.container.repository!.materializeToPath(source,
        {
          name: this.param.name,
          path: this.param.path,
          isDirectory: false,
          size: this.param.size,
          lastModified: 0,
          mimeType: '',
          kind: this.param.kind
        });
      const uri: string = localPath.startsWith('file://') ? localPath : fileUri.getUriFromPath(localPath);
      const want: Want = { action: 'ohos.want.action.viewData', uri: uri };
      await context.startAbility(want);
    } catch (err) {
      Logger.error('FileInfoPage', '打开文件失败', err as Error);
      promptAction.showToast({ message: '没有应用可以打开这个文件' });
    }
  }

  private headerHeightVp(): number {
    return this.getUIContext().px2vp(this.safeTopPx) + GlassPageHeader.contentHeight();
  }

  private sideInset(): number {
    if (this.breakpoint === Breakpoint.TV) {
      return 220;
    }
    if (this.breakpoint === Breakpoint.LG) {
      return 120;
    }
    return 16;
  }

  build() {
    NavDestination() {
      Stack({ alignContent: Alignment.Top }) {
      Scroll() {
        Column({ space: 12 }) {
          Column().height(this.headerHeightVp())
          Column({ space: 8 }) {
            SymbolGlyph(Symbols.forKind(this.param.kind))
              .fontSize(28)
              .fontColor([$r('app.color.brand')])
            Text(this.param.name)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .textAlign(TextAlign.Center)
          }
          .width('100%')
          .padding(24)
          .backgroundColor($r('app.color.surface_card'))
          .borderRadius($r('app.float.radius_card'))

          this.infoRow('类型', FileKinds.kindOf(this.param.name))
          this.infoRow('大小', Fmt.size(this.param.size))
          this.infoRow('路径', this.param.path)

          Button('用其他应用打开')
            .type(ButtonType.Capsule)
            .height(46)
            .width('100%')
            .backgroundColor($r('app.color.brand'))
            .fontColor(Color.White)
            .focusable(true)
            .onClick(() => {
              this.openWithSystem();
            })
        }
        .width('100%')
        .padding({ left: this.sideInset(), right: this.sideInset(), top: 16, bottom: 16 })
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .padding({ bottom: this.getUIContext().px2vp(this.contentBottomPx) })

      GlassPageHeader({ title: '文件信息', titleSize: 20, showBack: true,
        onBack: () => this.stack.pop() })
      }
    }
    .backgroundColor($r('app.color.surface'))
    .hideTitleBar(true)
  }

  @Builder
  infoRow(label: string, value: string) {
    Column({ space: 4 }) {
      Text(label)
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
      Text(value)
        .fontSize(14)
        .fontColor($r('app.color.text_primary'))
        .copyOption(CopyOptions.LocalDevice)
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding(12)
    .backgroundColor($r('app.color.surface_card'))
    .borderRadius($r('app.float.radius_small'))
  }
}
