import { SafeArea } from '../utils/SafeArea';
import { Symbols } from './Symbols';

@Builder
function GlassHeaderEmpty() {
}

/** 根页面沉浸光感标题栏：覆盖状态栏 + 标题区，内容可从下方滚动穿过 */
@Component
export struct GlassPageHeader {
  title: string = '';
  titleSize: number = 26;
  showBack: boolean = false;
  onBack: () => void = () => {
  };
  @StorageLink(SafeArea.KEY_TOP) safeTopPx: number = 0;
  @BuilderParam trailing: () => void = GlassHeaderEmpty;

  static contentHeight(): number {
    return 56;
  }

  build() {
    Column() {
      Row({ space: 8 }) {
        if (this.showBack) {
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph(Symbols.back())
              .fontSize(20)
              .fontColor([$r('app.color.text_primary')])
          }
          .width(40)
          .height(40)
          .backgroundColor($r('app.color.surface_card'))
          .onClick(() => this.onBack())
          .accessibilityText('返回')
        }
        Text(this.title)
          .fontSize(this.titleSize)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        this.trailing()
      }
      .width('100%')
      .height(GlassPageHeader.contentHeight())
      .padding({ left: 16, right: 16 })
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding({ top: this.getUIContext().px2vp(this.safeTopPx) })
    .backgroundColor($r('app.color.glass_header'))
    .backdropBlur(28)
    .border({ width: { bottom: 1 }, color: $r('app.color.divider') })
    .position({ x: 0, y: 0 })
  }
}
