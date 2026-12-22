import { FileSource, SourceFactory, SourceType } from '../model/FileSource';
import { Symbols } from './Symbols';

/** 来源卡片（规范 §7.2）：类型图标 + 名称 + 类型标签 + 地址 + 编辑入口 */
@Component
export struct SourceCard {
  source: FileSource = SourceFactory.blank(SourceType.LOCAL);
  tvMode: boolean = false;
  autoFocus: boolean = false;
  onOpen: (source: FileSource) => void = () => {
  };
  onEdit: (source: FileSource) => void = () => {
  };
  onDelete: (source: FileSource) => void = () => {
  };
  @State focused: boolean = false;

  build() {
    Row({ space: 12 }) {
      Column() {
        SymbolGlyph(Symbols.forSource(this.source.type))
          .fontSize(24)
          .fontColor([$r('app.color.brand')])
      }
      .width(50)
      .height(50)
      .borderRadius(17)
      .linearGradient({ angle: 135, colors: [[$r('app.color.brand_soft'), 0], [$r('app.color.surface_card'), 1]] })
      .shadow({ radius: 10, color: '#26E54835', offsetX: 0, offsetY: 4 })
      .justifyContent(FlexAlign.Center)

      Column({ space: 4 }) {
        Row({ space: 8 }) {
          Text(this.source.name.length > 0 ? this.source.name : '未命名存储')
            .fontSize(17)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)
          Text(SourceFactory.typeLabel(this.source.type))
            .fontSize(11)
            .fontColor($r('app.color.brand'))
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .backgroundColor($r('app.color.brand_soft'))
            .borderRadius(8)
        }
        .width('100%')

        Text(SourceFactory.displayAddress(this.source))
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (this.source.builtIn) {
        Text('内置')
          .fontSize(11)
          .fontColor($r('app.color.text_tertiary'))
      }

      if (this.tvMode) {
        // 遥控器没有长按：提供一个可见、可聚焦的更多操作入口
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph(Symbols.more())
            .fontSize(18)
            .fontColor([$r('app.color.text_secondary')])
        }
        .width(40)
        .height(40)
        .backgroundColor($r('app.color.surface_card'))
        .focusable(true)
        .focusOnTouch(false)
        .bindMenu(this.menuBuilder())
        .accessibilityText('更多操作')
      }

      SymbolGlyph(Symbols.forward())
        .fontSize(18)
        .fontColor([$r('app.color.text_tertiary')])
    }
    .width('100%')
    .padding(16)
    .borderRadius(22)
    .backgroundColor($r('app.color.glass_card'))
    .border({
      width: this.focused ? 2 : 1,
      color: this.focused ? $r('app.color.focus_stroke') : $r('app.color.tab_selected_border')
    })
    .shadow({ radius: 18, color: '#14000000', offsetX: 0, offsetY: 6 })
    .scale({ x: this.focused ? 1.02 : 1, y: this.focused ? 1.02 : 1 })
    .animation({ duration: 200, curve: Curve.EaseOut })
    .focusable(true)
    .focusOnTouch(false)
    .defaultFocus(this.autoFocus)
    .onFocus(() => {
      this.focused = true;
    })
    .onBlur(() => {
      this.focused = false;
    })
    .onClick(() => this.onOpen(this.source))
    .bindContextMenu(this.menuBuilder(), ResponseType.LongPress)
  }

  @Builder
  menuBuilder() {
    Menu() {
      MenuItem({ content: '编辑' })
        .onClick(() => this.onEdit(this.source))
      if (!this.source.builtIn) {
        MenuItem({ content: '删除' })
          .onClick(() => this.onDelete(this.source))
      }
    }
  }
}
