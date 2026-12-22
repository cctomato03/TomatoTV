import { promptAction } from '@kit.ArkUI';
import { abilityAccessCtrl, common } from '@kit.AbilityKit';
import { motion } from '@kit.MultimodalAwarenessKit';
import { AppContainer } from '../../app/AppContainer';
import { FileSource, SourceType } from '../../model/FileSource';
import { PreviewKind } from '../../model/FileKinds';
import { PlayHistoryRecord, PlayHistoryScope, PlayHistoryStore } from '../../data/store/PlayHistoryStore';
import { Breakpoint, Layout } from '../../utils/Breakpoint';
import { BusKeys, EventBus } from '../../utils/EventBus';
import { BrowseParam, MediaParam, Routes, SourceEditParam } from '../../navigation/AppNav';
import { SourceCard } from '../../components/SourceCard';
import { Symbols } from '../../components/Symbols';
import { GlassPageHeader } from '../../components/GlassPageHeader';
import { AmbientBackground } from '../../components/AmbientBackground';
import { Logger } from '../../utils/Logger';
import { WindowTheme } from '../../utils/WindowTheme';
import { SafeArea } from '../../utils/SafeArea';
import { MaterialCompat } from '../../utils/MaterialCompat';

/** 首页（规范 §7.2）：标题 + 来源卡片 + 固定“添加存储”主按钮 */
@Component
export struct HomePage {
  stack: NavPathStack = new NavPathStack();
  @Prop breakpoint: Breakpoint = Breakpoint.SM;
  @State sources: FileSource[] = [];
  @State tvMode: boolean = false;
  /** 添加按钮位置：false 右侧，true 左侧（跟随智感握姿自动切换） */
  @State fabLeft: boolean = false;
  @State historyVisible: boolean = false;
  @State historyRecords: PlayHistoryRecord[] = [];
  @State continueRecord: PlayHistoryRecord | null = null;
  @StorageLink(SafeArea.KEY_TOP) safeTopPx: number = 0;
  @StorageLink(SafeArea.KEY_CONTENT_BOTTOM) contentBottomPx: number = 0;
  private container: AppContainer = AppContainer.get();
  private historyStore: PlayHistoryStore = new PlayHistoryStore();
  private onSourcesChanged: () => void = () => {
    this.reload();
  };
  private onHoldingHandChanged = (status: motion.HoldingHandStatus): void => {
    if (status === motion.HoldingHandStatus.LEFT_HAND_HELD) {
      this.fabLeft = true;
    } else if (status === motion.HoldingHandStatus.RIGHT_HAND_HELD) {
      this.fabLeft = false;
    }
  };

  aboutToAppear(): void {
    WindowTheme.light();
    this.reload();
    const context: common.UIAbilityContext | null = this.container.context();
    if (context !== null) {
      this.historyStore.init(context);
    }
    this.loadContinue();
    EventBus.on(BusKeys.SOURCES_CHANGED, this.onSourcesChanged);
    this.startHandTracking();
  }

  aboutToDisappear(): void {
    EventBus.off(BusKeys.SOURCES_CHANGED, this.onSourcesChanged);
    this.stopHandTracking();
  }

  private async startHandTracking(): Promise<void> {
    if (!canIUse('SystemCapability.MultimodalAwareness.Motion')) {
      return;
    }
    const context: common.UIAbilityContext | null = this.container.context();
    if (context !== null) {
      try {
        const atManager: abilityAccessCtrl.AtManager = abilityAccessCtrl.createAtManager();
        await atManager.requestPermissionsFromUser(context, ['ohos.permission.DETECT_GESTURE']);
      } catch (err) {
        Logger.warn('HomePage', '申请握姿权限失败');
      }
    }
    try {
      motion.on('holdingHandChanged', this.onHoldingHandChanged);
      Logger.info('HomePage', '已订阅智感握姿');
    } catch (err) {
      Logger.warn('HomePage', '订阅智感握姿失败');
    }
  }

  private stopHandTracking(): void {
    if (!canIUse('SystemCapability.MultimodalAwareness.Motion')) {
      return;
    }
    try {
      motion.off('holdingHandChanged');
    } catch (err) {
      Logger.warn('HomePage', '取消订阅智感握姿失败');
    }
  }

  private reload(): void {
    try {
      this.sources = this.container.sources();
      this.tvMode = this.container.settings().forceTvLayout;
    } catch (err) {
      Logger.error('HomePage', '读取来源失败', err as Error);
    }
  }

  private openSource(source: FileSource): void {
    const param: BrowseParam = { sourceId: source.id, path: '', title: source.name };
    this.stack.pushPathByName(Routes.BROWSE, param);
  }

  private editSource(source: FileSource): void {
    const param: SourceEditParam = { sourceId: source.id, initialType: source.type, isNew: false };
    this.stack.pushPathByName(Routes.SOURCE_EDIT, param);
  }

  private addSource(): void {
    const param: SourceEditParam = { sourceId: '', initialType: SourceType.WEBDAV, isNew: true };
    this.stack.pushPathByName(Routes.SOURCE_EDIT, param);
  }

  private loadContinue(): void {
    this.historyRecords = this.historyStore.list(PlayHistoryScope.STORAGE);
    this.continueRecord = this.historyRecords.length > 0 ? this.historyRecords[0] : null;
  }

  private playContinue(): void {
    const record: PlayHistoryRecord | null = this.continueRecord;
    if (record !== null) {
      this.playHistory(record);
    }
  }

  private openHistory(): void {
    this.historyRecords = this.historyStore.list(PlayHistoryScope.STORAGE);
    this.historyVisible = true;
  }

  private playHistory(record: PlayHistoryRecord): void {
    const param: MediaParam = {
      sourceId: record.sourceId,
      path: record.path,
      name: record.title,
      kind: PreviewKind.VIDEO,
      size: 0
    };
    this.historyVisible = false;
    this.stack.pushPathByName(Routes.VIDEO, param);
  }

  private deleteHistory(record: PlayHistoryRecord): void {
    this.historyStore.remove(PlayHistoryScope.STORAGE, record.key);
    this.historyRecords = this.historyStore.list(PlayHistoryScope.STORAGE);
  }

  private clearHistory(): void {
    this.historyStore.clear(PlayHistoryScope.STORAGE);
    this.historyRecords = [];
  }

  private static timeLabel(timestamp: number): string {
    const date: Date = new Date(timestamp);
    const month: string = date.getMonth() + 1 < 10 ? `0${date.getMonth() + 1}` :
      `${date.getMonth() + 1}`;
    const day: string = date.getDate() < 10 ? `0${date.getDate()}` : `${date.getDate()}`;
    const hour: string = date.getHours() < 10 ? `0${date.getHours()}` : `${date.getHours()}`;
    const minute: string = date.getMinutes() < 10 ? `0${date.getMinutes()}` : `${date.getMinutes()}`;
    return `${month}-${day} ${hour}:${minute}`;
  }

  private confirmDelete(source: FileSource): void {
    AlertDialog.show({
      title: '删除存储',
      message: `确定删除「${source.name}」？该操作不会删除远端文件。`,
      autoCancel: true,
      primaryButton: {
        value: '取消',
        action: () => {
        }
      },
      secondaryButton: {
        value: '删除',
        fontColor: $r('app.color.brand'),
        action: () => {
          this.deleteSource(source);
        }
      }
    });
  }

  private deleteSource(source: FileSource): void {
    this.container.sourceStore.remove(source.id).then(() => {
      this.container.invalidateSource(source.id).then(() => {
        this.reload();
        EventBus.emit(BusKeys.SOURCES_CHANGED);
        promptAction.showToast({ message: '已删除' });
      });
    }).catch((err: Error) => {
      Logger.error('HomePage', '删除来源失败', err);
      promptAction.showToast({ message: '删除失败，请稍后重试' });
    });
  }

  private duplicateSource(source: FileSource): void {
    this.container.sourceStore.duplicate(source).then((stored: FileSource) => {
      this.reload();
      EventBus.emit(BusKeys.SOURCES_CHANGED);
      promptAction.showToast({ message: `已创建副本「${stored.name}」` });
    }).catch((err: Error) => {
      Logger.error('HomePage', '复制来源失败', err);
      promptAction.showToast({ message: '复制失败，请稍后重试' });
    });
  }

  /** 左滑露出的操作区：复制 / 编辑 / 删除（内置来源不可删除） */
  @Builder
  swipeActions(source: FileSource) {
    Row({ space: 8 }) {
      Button('复制')
        .type(ButtonType.Capsule)
        .height('72%')
        .padding({ left: 14, right: 14 })
        .fontSize(14)
        .fontColor($r('app.color.brand'))
        .backgroundColor($r('app.color.brand_soft'))
        .onClick(() => this.duplicateSource(source))
        .accessibilityText('复制存储配置')
      Button('编辑')
        .type(ButtonType.Capsule)
        .height('72%')
        .padding({ left: 14, right: 14 })
        .fontSize(14)
        .fontColor(Color.White)
        .backgroundColor($r('app.color.brand'))
        .onClick(() => this.editSource(source))
        .accessibilityText('编辑存储')
      if (!source.builtIn) {
        Button('删除')
          .type(ButtonType.Capsule)
          .height('72%')
          .padding({ left: 14, right: 14 })
          .fontSize(14)
          .fontColor($r('app.color.brand'))
          .backgroundColor($r('app.color.surface_card'))
          .onClick(() => this.confirmDelete(source))
          .accessibilityText('删除存储')
      }
    }
    .height('100%')
    .padding({ left: 12, right: 16 })
    .alignItems(VerticalAlign.Center)
  }

  private headerHeightVp(): number {
    return this.getUIContext().px2vp(this.safeTopPx) + GlassPageHeader.contentHeight();
  }

  private isWide(): boolean {
    return Layout.isWide(this.breakpoint);
  }

  /** 大屏来源卡片列模板：卡片较宽，列数少于文件网格 */
  private cardTemplate(): string {
    const columns: number = Layout.cardColumns(this.breakpoint);
    let template: string = '';
    for (let i = 0; i < columns; i++) {
      template += i === 0 ? '1fr' : ' 1fr';
    }
    return template;
  }

  @Builder
  narrowSourceList() {
    List({ space: 12 }) {
      ListItem() {
        Column().height(this.headerHeightVp())
      }
      if (this.continueRecord !== null) {
        ListItem() {
          this.continueCard()
        }
        .padding({ left: 16, right: 16 })
      }
      ForEach(this.sources, (item: FileSource, index: number) => {
        ListItem() {
          SourceCard({
            source: item,
            tvMode: Layout.focusDriven(this.breakpoint, this.tvMode),
            autoFocus: index === 0 && Layout.focusDriven(this.breakpoint, this.tvMode),
            onOpen: (source: FileSource) => this.openSource(source),
            onEdit: (source: FileSource) => this.editSource(source),
            onDelete: (source: FileSource) => this.confirmDelete(source)
          })
        }
        .padding({ left: 16, right: 16 })
        .swipeAction({ end: this.swipeActions(item), edgeEffect: SwipeEdgeEffect.Spring })
      }, (item: FileSource) => item.id)
      ListItem() {
        Column().height(this.getUIContext().px2vp(this.contentBottomPx) + 16)
      }
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Auto)
    .cachedCount(6)
  }

  /** 大屏使用重复布局：卡片按断点分 2/3 列，充分利用横向空间 */
  @Builder
  wideSourceGrid() {
    Column({ space: 12 }) {
      if (this.continueRecord !== null) {
        this.continueCard()
      }
      Grid() {
        ForEach(this.sources, (item: FileSource, index: number) => {
          GridItem() {
            SourceCard({
              source: item,
              tvMode: Layout.focusDriven(this.breakpoint, this.tvMode),
              autoFocus: index === 0 && Layout.focusDriven(this.breakpoint, this.tvMode),
              onOpen: (source: FileSource) => this.openSource(source),
              onEdit: (source: FileSource) => this.editSource(source),
              onDelete: (source: FileSource) => this.confirmDelete(source)
            })
          }
        }, (item: FileSource) => item.id)
      }
      .columnsTemplate(this.cardTemplate())
      .columnsGap(12)
      .rowsGap(12)
      .layoutWeight(1)
      .scrollBar(BarState.Auto)
      .cachedCount(8)
    }
    .width('100%')
    .layoutWeight(1)
    // 顶部额外留 12vp，避免第一行卡片紧贴标题栏下边缘；底部留出悬浮按钮高度
    .padding({ left: 16, right: 16, top: this.headerHeightVp() + 12,
      bottom: this.getUIContext().px2vp(this.contentBottomPx) + 88 })
    .alignItems(HorizontalAlign.Start)
  }

  /** 无来源时的空状态：图标 + 引导文案 + 主按钮 */
  @Builder
  emptyState() {
    Column() {
      Column().height(this.headerHeightVp())
      Column({ space: 12 }) {
        Column() {
          SymbolGlyph(Symbols.storage())
            .fontSize(46)
            .fontColor([$r('app.color.brand')])
        }
        .width(96)
        .height(96)
        .borderRadius(32)
        .linearGradient({ angle: 135, colors: [[$r('app.color.brand_soft'), 0], [$r('app.color.surface_card'), 1]] })
        .justifyContent(FlexAlign.Center)

        Text('还没有存储')
          .fontSize(18)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
        Text('添加一个本地或网络存储，开始浏览你的媒体文件')
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .textAlign(TextAlign.Center)

        Button('添加存储')
          .type(ButtonType.Capsule)
          .height(42)
          .padding({ left: 28, right: 28 })
          .fontSize(15)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.brand'))
          .margin({ top: 8 })
          .focusable(true)
          .onClick(() => this.addSource())
          .accessibilityText('添加存储')
      }
      .width('100%')
      .layoutWeight(1)
      .justifyContent(FlexAlign.Center)
      .padding({ left: this.isWide() ? 0 : 32, right: this.isWide() ? 0 : 32 })
      .constraintSize({ maxWidth: 520 })
    }
    .width('100%')
    .layoutWeight(1)
  }

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      AmbientBackground()

      Column() {
        if (this.sources.length === 0) {
          this.emptyState()
        } else if (this.isWide()) {
          this.wideSourceGrid()
        } else {
          this.narrowSourceList()
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor(Color.Transparent)

      GlassPageHeader({ title: '存储库' }) {
        Row({ space: 8 }) {
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph(Symbols.history())
              .fontSize(20)
              .fontColor([$r('app.color.text_primary')])
          }
          .width(40)
          .height(40)
          .backgroundColor($r('app.color.surface_card'))
          .focusable(true)
          .onClick(() => this.openHistory())
          .accessibilityText('存储库播放记录')
        }
      }

      // 与手机一致的悬浮添加按钮：大屏同样浮在列表上，避免标题栏与列表重复出现添加入口
      if (this.sources.length > 0) {
        Row() {
          if (!this.fabLeft) {
            Blank()
          }
          Button({ type: ButtonType.Circle }) {
            SymbolGlyph(Symbols.plus())
              .fontSize(28)
              .fontColor([Color.White])
          }
          .width(56)
          .height(56)
          .backgroundColor($r('app.color.brand'))
          .shadow({ radius: 16, color: '#40000000', offsetX: 0, offsetY: 4 })
          .focusable(true)
          .onClick(() => this.addSource())
          .accessibilityText('添加存储，会跟随握持手自动切换到左右两侧')
          if (this.fabLeft) {
            Blank()
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, bottom: this.getUIContext().px2vp(this.contentBottomPx) + 16 })
        .hitTestBehavior(HitTestMode.Transparent)
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.surface'))
    .bindSheet(this.historyVisible, this.historySheet(), {
      height: 520,
      preferType: this.isWide() ? SheetType.CENTER : SheetType.BOTTOM,
      dragBar: true,
      showClose: false,
      systemMaterial: MaterialCompat.immersive(),
      onDisappear: () => {
        this.historyVisible = false;
      }
    })
  }

  @Builder
  continueCard() {
    Column({ space: 12 }) {
      Row({ space: 6 }) {
        SymbolGlyph(Symbols.play())
          .fontSize(14)
          .fontColor([$r('app.color.brand')])
        Text('继续播放')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.brand'))
        Blank()
        Text('最近观看')
          .fontSize(11)
          .fontColor($r('app.color.text_secondary'))
      }
      .width('100%')

      Row({ space: 12 }) {
        Column() {
          SymbolGlyph(Symbols.video())
            .fontSize(26)
            .fontColor([Color.White])
        }
        .width(52)
        .height(52)
        .borderRadius(16)
        .linearGradient({ angle: 135, colors: [['#E54835', 0], ['#F08A5D', 1]] })
        .justifyContent(FlexAlign.Center)

        Column({ space: 4 }) {
          Text(this.continueRecord !== null ? this.continueRecord.title : '')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
          Text(this.continueRecord !== null ? this.continueRecord.path : '')
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        SymbolGlyph(Symbols.forward())
          .fontSize(18)
          .fontColor([$r('app.color.brand')])
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding(16)
    .backgroundColor($r('app.color.glass_card'))
    .borderRadius(22)
    .border({ width: 1, color: $r('app.color.tab_selected_border') })
    .shadow({ radius: 20, color: '#1AE54835', offsetX: 0, offsetY: 8 })
    .onClick(() => this.playContinue())
  }

  @Builder
  historySheet() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Text('播放记录')
          .fontSize(18)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .layoutWeight(1)
        if (this.historyRecords.length > 0) {
          Button('清空')
            .height(32)
            .fontSize(13)
            .backgroundColor($r('app.color.surface_card'))
            .fontColor($r('app.color.brand'))
            .onClick(() => this.clearHistory())
        }
      }
      .width('100%')

      if (this.historyRecords.length === 0) {
        Column({ space: 8 }) {
          SymbolGlyph(Symbols.history())
            .fontSize(36)
            .fontColor([$r('app.color.text_tertiary')])
          Text('暂无播放记录')
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        List({ space: 8 }) {
          ForEach(this.historyRecords, (record: PlayHistoryRecord) => {
            ListItem() {
              Row({ space: 8 }) {
                Column({ space: 3 }) {
                  Text(record.title)
                    .fontSize(14)
                    .fontColor($r('app.color.text_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                  Text(`${HomePage.timeLabel(record.playedAt)} · ${record.path}`)
                    .fontSize(11)
                    .fontColor($r('app.color.text_secondary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
                .onClick(() => this.playHistory(record))

                Button({ type: ButtonType.Circle }) {
                  SymbolGlyph(Symbols.trash())
                    .fontSize(18)
                    .fontColor([$r('app.color.text_secondary')])
                }
                .width(36)
                .height(36)
                .backgroundColor(Color.Transparent)
                .onClick(() => this.deleteHistory(record))
                .accessibilityText('删除记录')
              }
              .width('100%')
              .padding({ left: 12, right: 8, top: 10, bottom: 10 })
              .backgroundColor($r('app.color.surface_card'))
              .borderRadius($r('app.float.radius_small'))
            }
          }, (record: PlayHistoryRecord) => record.key)
        }
        .width('100%')
        .layoutWeight(1)
        .scrollBar(BarState.Auto)
      }
    }
    .width('100%')
    .height('100%')
    .padding(16)
    .alignItems(HorizontalAlign.Start)
  }

}
