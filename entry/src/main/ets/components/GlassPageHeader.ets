import { SafeArea } from '../utils/SafeArea';

@Builder
function GlassHeaderEmpty() {
}

/** 根页面沉浸光感标题栏：覆盖状态栏 + 标题区，内容可从下方滚动穿过 */
@Component
export struct GlassPageHeader {
  title: string = '';
  @StorageLink(SafeArea.KEY_TOP) safeTopPx: number = 0;
  @BuilderParam trailing: () => void = GlassHeaderEmpty;

  static contentHeight(): number {
    return 56;
  }

  build() {
    Column() {
      Row({ space: 8 }) {
        Text(this.title)
          .fontSize(26)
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
    .backgroundColor('#59FFFBF8')
    .backdropBlur(28)
    .border({ width: { bottom: 1 }, color: '#0D000000' })
    .position({ x: 0, y: 0 })
  }
}
