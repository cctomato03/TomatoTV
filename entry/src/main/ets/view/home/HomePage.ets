import { promptAction } from '@kit.ArkUI';
import { abilityAccessCtrl, common } from '@kit.AbilityKit';
import { motion } from '@kit.MultimodalAwarenessKit';
import { AppContainer } from '../../app/AppContainer';
import { FileSource, SourceType } from '../../model/FileSource';
import { Breakpoint, Layout } from '../../utils/Breakpoint';
import { BusKeys, EventBus } from '../../utils/EventBus';
import { BrowseParam, Routes, SourceEditParam } from '../../navigation/AppNav';
import { SourceCard } from '../../components/SourceCard';
import { Symbols } from '../../components/Symbols';
import { Logger } from '../../utils/Logger';
import { WindowTheme } from '../../utils/WindowTheme';

/** 首页（规范 §7.2）：标题 + 来源卡片 + 固定“添加存储”主按钮 */
@Component
export struct HomePage {
  stack: NavPathStack = new NavPathStack();
  @Prop breakpoint: Breakpoint = Breakpoint.SM;
  @State sources: FileSource[] = [];
  @State tvMode: boolean = false;
  /** 添加按钮位置：false 右侧，true 左侧（跟随智感握姿自动切换） */
  @State fabLeft: boolean = false;
  private container: AppContainer = AppContainer.get();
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

  /** 左滑露出的操作区：编辑 / 删除（内置来源不可删除） */
  @Builder
  swipeActions(source: FileSource) {
    Row({ space: 10 }) {
      Button('编辑')
        .type(ButtonType.Capsule)
        .height('72%')
        .padding({ left: 18, right: 18 })
        .fontSize(14)
        .fontColor(Color.White)
        .backgroundColor($r('app.color.brand'))
        .onClick(() => this.editSource(source))
        .accessibilityText('编辑存储')
      if (!source.builtIn) {
        Button('删除')
          .type(ButtonType.Capsule)
          .height('72%')
          .padding({ left: 18, right: 18 })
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

  build() {
    Stack({ alignContent: Alignment.Bottom }) {
      Column() {
        Row({ space: 8 }) {
          Text('存储库')
            .fontSize(30)
            .fontWeight(FontWeight.Bold)
            .fontColor($r('app.color.text_primary'))
          Blank()
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })

        if (this.sources.length === 0) {
          Blank()
        } else {
          List({ space: 12 }) {
            ForEach(this.sources, (item: FileSource) => {
              ListItem() {
                SourceCard({
                  source: item,
                  tvMode: Layout.focusDriven(this.breakpoint, this.tvMode),
                  onOpen: (source: FileSource) => this.openSource(source),
                  onEdit: (source: FileSource) => this.editSource(source),
                  onDelete: (source: FileSource) => this.confirmDelete(source)
                })
              }
              .padding({ left: 16, right: 16 })
              .swipeAction({ end: this.swipeActions(item), edgeEffect: SwipeEdgeEffect.Spring })
            }, (item: FileSource) => item.id)
          }
          .width('100%')
          .layoutWeight(1)
          .scrollBar(BarState.Auto)
          .cachedCount(6)
        }
      }
      .width('100%')
      .height('100%')
      .padding({ bottom: 84 })
      .backgroundColor($r('app.color.surface'))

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
      .padding({ left: 16, right: 16, bottom: 16 })
      .hitTestBehavior(HitTestMode.Transparent)
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.surface'))
  }

}
