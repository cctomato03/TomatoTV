import { promptAction } from '@kit.ArkUI';
import { util } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';
import { AppContainer } from '../../app/AppContainer';
import { IptvChannel, IptvStore } from '../../data/store/IptvStore';
import { PlayHistoryRecord, PlayHistoryScope, PlayHistoryStore } from '../../data/store/PlayHistoryStore';
import { EpgIndex, EpgRepository } from '../../media/EpgRepository';
import { Breakpoint, Layout } from '../../utils/Breakpoint';
import { BusKeys, EventBus } from '../../utils/EventBus';
import { MediaParam, Routes } from '../../navigation/AppNav';
import { PreviewKind } from '../../model/FileKinds';
import { EmptyState } from '../../components/EmptyState';
import { Symbols } from '../../components/Symbols';
import { GlassPageHeader } from '../../components/GlassPageHeader';
import { AmbientBackground } from '../../components/AmbientBackground';
import { IptvParser } from '../../utils/IptvParser';
import { Logger } from '../../utils/Logger';
import { WindowTheme } from '../../utils/WindowTheme';
import { SafeArea } from '../../utils/SafeArea';
import { MaterialCompat } from '../../utils/MaterialCompat';

const MAX_PLAYLIST_BYTES: number = 8 * 1024 * 1024;

interface IptvGroup {
  name: string;
  channels: IptvChannel[];
}

interface IptvCardItem {
  channel: IptvChannel;
  key: string;
  autoFocus: boolean;
}

/** IPTV：添加 m3u/m3u8/txt 播放列表，卡片展示频道 */
@Component
export struct IptvPage {
  stack: NavPathStack = new NavPathStack();
  @Prop breakpoint: Breakpoint = Breakpoint.SM;
  @State channels: IptvChannel[] = [];
  @State loading: boolean = false;
  @State epg: EpgIndex = EpgRepository.empty();
  /** 展开的分类名称（默认只展开第一个） */
  @State expandedGroups: string[] = [];
  /** 大屏左侧选中的分类 */
  @State selectedGroup: string = '';
  /** 遥控/键盘焦点高亮：频道卡片与分类行 */
  @State focusedKey: string = '';
  @State focusedGroup: string = '';
  @State historyVisible: boolean = false;
  @State historyRecords: PlayHistoryRecord[] = [];
  @StorageLink(SafeArea.KEY_TOP) safeTopPx: number = 0;
  @StorageLink(SafeArea.KEY_CONTENT_BOTTOM) contentBottomPx: number = 0;

  private container: AppContainer = AppContainer.get();
  private store: IptvStore = new IptvStore();
  private historyStore: PlayHistoryStore = new PlayHistoryStore();
  private loadedUrl: string = '';
  private onSettingsChanged: () => void = () => {
    this.loadEpg();
    this.loadFromSettings();
  };

  aboutToAppear(): void {
    WindowTheme.light();
    const context = this.container.context();
    if (context !== null) {
      this.store.init(context);
      this.historyStore.init(context);
    }
    this.channels = this.store.list();
    this.syncExpandedGroups();
    this.loadEpg();
    this.loadFromSettings();
    EventBus.on(BusKeys.SETTINGS_CHANGED, this.onSettingsChanged);
  }

  aboutToDisappear(): void {
    EventBus.off(BusKeys.SETTINGS_CHANGED, this.onSettingsChanged);
  }

  private async loadEpg(): Promise<void> {
    const url: string = this.container.settings().epgUrl;
    if (url.length === 0) {
      this.epg = EpgRepository.empty();
      return;
    }
    this.epg = await EpgRepository.load(url);
  }

  /** 读取设置里配置的播放入口并解析 */
  private async loadFromSettings(): Promise<void> {
    const url: string = this.container.settings().iptvUrl;
    if (url.length === 0) {
      if (this.channels.length > 0) {
        this.store.replaceAll([]);
        this.channels = [];
        this.expandedGroups = [];
      }
      this.loadedUrl = '';
      return;
    }
    if (url === this.loadedUrl && this.channels.length > 0) {
      return;
    }
    await this.loadFromUrl(url);
  }

  private async loadFromUrl(url: string): Promise<void> {
    this.loading = true;
    try {
      const content: string = await IptvPage.fetchText(url);
      if (content.length === 0) {
        promptAction.showToast({ message: '读取播放列表失败，请检查链接或网络' });
        return;
      }
      const parsed: IptvChannel[] = IptvParser.parse(content);
      Logger.info('IptvPage', `播放列表长度=${content.length} 解析频道=${parsed.length}`);
      if (parsed.length === 0) {
        Logger.warn('IptvPage', `未解析到频道，内容开头：${content.substring(0, 200)}`);
        promptAction.showToast({ message: '未解析到频道，请检查文件格式' });
        return;
      }
      this.store.replaceAll(parsed);
      this.channels = this.store.list();
      this.loadedUrl = url;
      this.expandedGroups = [];
      this.syncExpandedGroups();
      if (this.container.settings().epgUrl.length === 0) {
        const autoEpg: string = IptvParser.epgUrl(content);
        if (autoEpg.length > 0) {
          this.epg = await EpgRepository.load(autoEpg);
        }
      }
    } catch (err) {
      Logger.warn('IptvPage', '解析 IPTV 列表失败');
      promptAction.showToast({ message: '解析失败，请稍后重试' });
    } finally {
      this.loading = false;
    }
  }

  private groups(): IptvGroup[] {
    const result: IptvGroup[] = [];
    for (const channel of this.channels) {
      const name: string = channel.group.length > 0 ? channel.group : '未分类';
      let group: IptvGroup | null = null;
      for (const item of result) {
        if (item.name === name) {
          group = item;
          break;
        }
      }
      if (group === null) {
        group = { name: name, channels: [] };
        result.push(group);
      }
      group.channels.push(channel);
    }
    return result;
  }

  private syncExpandedGroups(): void {
    const groups: IptvGroup[] = this.groups();
    if (groups.length === 0) {
      this.expandedGroups = [];
      this.selectedGroup = '';
      return;
    }
    if (this.expandedGroups.length === 0) {
      this.expandedGroups = [groups[0].name];
    }
    let exists: boolean = false;
    for (const group of groups) {
      if (group.name === this.selectedGroup) {
        exists = true;
        break;
      }
    }
    if (!exists) {
      this.selectedGroup = groups[0].name;
    }
  }

  private isWide(): boolean {
    return Layout.isWide(this.breakpoint);
  }

  private isTv(): boolean {
    try {
      return Layout.focusDriven(this.breakpoint, this.container.settings().forceTvLayout);
    } catch (err) {
      return Layout.focusDriven(this.breakpoint, false);
    }
  }

  private selectedChannels(): IptvGroup | null {
    for (const group of this.groups()) {
      if (group.name === this.selectedGroup) {
        return group;
      }
    }
    return null;
  }

  private cardWidthFor(columns: number): string {
    const count: number = columns < 2 ? 2 : columns;
    return `${(100 / count) - 2}%`;
  }

  private isExpanded(name: string): boolean {
    return this.expandedGroups.indexOf(name) >= 0;
  }

  private toggleGroup(name: string): void {
    if (this.isExpanded(name)) {
      const next: string[] = [];
      for (const item of this.expandedGroups) {
        if (item !== name) {
          next.push(item);
        }
      }
      this.expandedGroups = next;
      return;
    }
    this.expandedGroups = this.expandedGroups.concat([name]);
  }

  private logoOf(channel: IptvChannel): string {
    if (channel.logo !== undefined && channel.logo.length > 0) {
      return channel.logo;
    }
    if (channel.tvgId !== undefined && channel.tvgId.length > 0) {
      const byId: string | undefined = this.epg.byId.get(channel.tvgId);
      if (byId !== undefined && byId.length > 0) {
        return byId;
      }
    }
    const target: string = IptvPage.normalizeName(channel.name);
    const byName: string | undefined = this.epg.byName.get(target);
    if (byName !== undefined) {
      return byName;
    }
    let bestKey: string = '';
    let bestLogo: string = '';
    this.epg.byName.forEach((logo: string, key: string) => {
      if (key.length >= 2 && (target.indexOf(key) >= 0 || key.indexOf(target) >= 0) &&
        key.length > bestKey.length) {
        bestKey = key;
        bestLogo = logo;
      }
    });
    return bestLogo;
  }

  private static normalizeName(value: string): string {
    return value.toLowerCase().replace(/[\s\-_.,，。·:：'"“”‘’!！?？()（）\[\]【】]/g, '');
  }

  private static async fetchText(url: string): Promise<string> {
    const request: http.HttpRequest = http.createHttp();
    try {
      const headers: Record<string, string> = {
        'User-Agent': 'Mozilla/5.0 (Linux; HarmonyOS) AppleWebKit/537.36',
        'Accept': 'text/plain, application/x-mpegurl, application/vnd.apple.mpegurl, */*',
        'Accept-Encoding': 'identity'
      };
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        usingProtocol: http.HttpProtocol.HTTP1_1,
        connectTimeout: 12000,
        readTimeout: 25000,
        header: headers
      });
      Logger.info('IptvPage', `播放列表响应 code=${response.responseCode}`);
      if (response.responseCode !== 200) {
        return '';
      }
      const body: string = IptvPage.decodeBody(response.result);
      return body.length > MAX_PLAYLIST_BYTES ? body.substring(0, MAX_PLAYLIST_BYTES) : body;
    } catch (err) {
      Logger.warn('IptvPage', '下载 IPTV 列表失败');
      return '';
    } finally {
      request.destroy();
    }
  }

  private static decodeBody(result: string | Object | ArrayBuffer): string {
    if (typeof result === 'string') {
      return result as string;
    }
    if (result instanceof ArrayBuffer) {
      try {
        const decoder: util.TextDecoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
        return decoder.decodeWithStream(new Uint8Array(result));
      } catch (err) {
        Logger.warn('IptvPage', '解码播放列表失败');
        return '';
      }
    }
    return '';
  }

  private openChannel(channel: IptvChannel): void {
    const limit: number = this.container.settings().iptvHistoryLimit;
    if (limit > 0) {
      const record: PlayHistoryRecord = {
        key: `iptv|${channel.url}`,
        title: channel.name,
        path: channel.url,
        sourceId: '',
        streamUrl: channel.url,
        hideToolbar: true,
        playedAt: Date.now()
      };
      this.historyStore.add(PlayHistoryScope.IPTV, record, limit);
    }
    const param: MediaParam = {
      sourceId: '',
      path: channel.url,
      name: channel.name,
      kind: PreviewKind.VIDEO,
      size: 0,
      streamUrl: channel.url,
      hideToolbar: true
    };
    this.stack.pushPathByName(Routes.VIDEO, param);
  }

  private openHistory(): void {
    this.historyRecords = this.historyStore.list(PlayHistoryScope.IPTV);
    this.historyVisible = true;
  }

  private playHistory(record: PlayHistoryRecord): void {
    const param: MediaParam = {
      sourceId: '',
      path: record.path,
      name: record.title,
      kind: PreviewKind.VIDEO,
      size: 0,
      streamUrl: record.streamUrl,
      hideToolbar: true
    };
    this.historyVisible = false;
    this.stack.pushPathByName(Routes.VIDEO, param);
  }

  private deleteHistory(record: PlayHistoryRecord): void {
    this.historyStore.remove(PlayHistoryScope.IPTV, record.key);
    this.historyRecords = this.historyStore.list(PlayHistoryScope.IPTV);
  }

  private clearHistory(): void {
    this.historyStore.clear(PlayHistoryScope.IPTV);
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

  private columns(): number {
    const columns: number = Layout.gridColumns(this.breakpoint);
    return columns < 2 ? 2 : columns;
  }

  private selectedChannelList(): IptvChannel[] {
    const group: IptvGroup | null = this.selectedChannels();
    return group === null ? [] : group.channels;
  }

  private cardColumns(): number {
    const columns: number = this.columns();
    return this.isWide() ? Math.max(2, columns - 1) : columns;
  }

  @Builder
  channelCard($$: IptvCardItem) {
    Column({ space: 8 }) {
      Row() {
        if (this.logoOf($$.channel).length > 0) {
          Image(this.logoOf($$.channel))
            .width('100%')
            .height(52)
            .objectFit(ImageFit.Contain)
        } else {
          SymbolGlyph(Symbols.tv())
            .fontSize(30)
            .fontColor([$r('app.color.brand')])
        }
      }
      .width('100%')
      .height(52)
      .padding(6)
      .borderRadius(12)
      .linearGradient({ angle: 135, colors: [[$r('app.color.surface'), 0], [$r('app.color.brand_soft'), 1]] })
      .justifyContent(FlexAlign.Center)
      .alignItems(VerticalAlign.Center)

      Text($$.channel.name)
        .fontSize(14)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .maxLines(2)
        .textAlign(TextAlign.Center)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .width('100%')
    }
    .width(this.cardWidthFor(this.cardColumns()))
    .height(118)
    .padding({ left: 10, right: 10, top: 10, bottom: 8 })
    .margin({ bottom: 8 })
    .alignItems(HorizontalAlign.Center)
    .backgroundColor($r('app.color.glass_card'))
    .borderRadius(18)
    .border({
      width: this.focusedKey === $$.key ? 2 : 1,
      color: this.focusedKey === $$.key ? $r('app.color.focus_stroke') : $r('app.color.divider')
    })
    .shadow({ radius: 14, color: '#14000000', offsetX: 0, offsetY: 5 })
    .focusable(true)
    .focusOnTouch(false)
    .defaultFocus($$.autoFocus)
    .onFocus(() => {
      this.focusedKey = $$.key;
    })
    .onBlur(() => {
      if (this.focusedKey === $$.key) {
        this.focusedKey = '';
      }
    })
    .onClick(() => this.openChannel($$.channel))
  }

  @Builder
  groupHeader(group: IptvGroup) {
    Row({ space: 8 }) {
      Text(group.name)
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
      Text(`${group.channels.length}`)
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
      SymbolGlyph(Symbols.forward())
        .fontSize(16)
        .fontColor([$r('app.color.text_secondary')])
        .rotate({ angle: this.isExpanded(group.name) ? 90 : 0 })
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 12, bottom: this.isExpanded(group.name) ? 0 : 12 })
    .onClick(() => this.toggleGroup(group.name))
  }

  @Builder
  narrowGroups() {
    Scroll() {
      Column({ space: 12 }) {
        Column().height(this.headerHeightVp())
        ForEach(this.groups(), (group: IptvGroup) => {
          Column({ space: 10 }) {
            this.groupHeader(group)
            if (this.isExpanded(group.name)) {
              Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
                ForEach(group.channels, (channel: IptvChannel, index: number) => {
                  this.channelCard({
                    channel: channel,
                    key: `${group.name}_${channel.url}_${index}`,
                    autoFocus: index === 0 && this.isTv()
                  })
                }, (channel: IptvChannel, index: number) => `${group.name}_${channel.url}_${index}`)
              }
              .width('100%')
              .padding({ left: 12, right: 12, bottom: 4 })
            }
          }
          .width('100%')
          .backgroundColor($r('app.color.surface_card'))
          .borderRadius($r('app.float.radius_card'))
        }, (group: IptvGroup) => group.name)
        Column().height(this.getUIContext().px2vp(this.contentBottomPx) + 8)
      }
      .width('100%')
      .padding({ left: 16, right: 16, bottom: 16 })
    }
    .width('100%')
    .layoutWeight(1)
    .align(Alignment.Top)
    .scrollBar(BarState.Auto)
  }

  @Builder
  wideLayout() {
    Row({ space: 12 }) {
      Column({ space: 8 }) {
        Text('分类')
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .width('100%')
          .padding({ left: 4, top: 12, bottom: 4 })
        Scroll() {
          Column({ space: 4 }) {
            ForEach(this.groups(), (group: IptvGroup) => {
              Row({ space: 8 }) {
                Text(group.name)
                  .fontSize(14)
                  .fontColor(this.selectedGroup === group.name ? $r('app.color.brand') :
                    $r('app.color.text_primary'))
                  .maxLines(1)
                  .textOverflow({ overflow: TextOverflow.Ellipsis })
                  .layoutWeight(1)
                Text(`${group.channels.length}`)
                  .fontSize(11)
                  .fontColor($r('app.color.text_secondary'))
              }
              .width('100%')
              .padding({ left: 10, right: 10, top: 10, bottom: 10 })
              .borderRadius(10)
              .backgroundColor(this.selectedGroup === group.name ? $r('app.color.brand_soft') :
                (this.focusedGroup === group.name ? $r('app.color.surface_card') : Color.Transparent))
              .border({
                width: this.focusedGroup === group.name ? 2 : 0,
                color: $r('app.color.focus_stroke')
              })
              .focusable(true)
              .focusOnTouch(false)
              .defaultFocus(this.selectedGroup === group.name && this.isTv())
              .onFocus(() => {
                this.focusedGroup = group.name;
              })
              .onBlur(() => {
                if (this.focusedGroup === group.name) {
                  this.focusedGroup = '';
                }
              })
              .onClick(() => {
                this.selectedGroup = group.name;
              })
            }, (group: IptvGroup) => group.name)
          }
          .width('100%')
        }
        .layoutWeight(1)
        .align(Alignment.Top)
        .scrollBar(BarState.Off)
      }
      .width(this.breakpoint === Breakpoint.TV ? 260 : 220)
      .height('100%')
      .padding({ left: 8, right: 8, bottom: 8 })
      // 沉浸光感分类栏：半透明玻璃底 + 实时模糊，与侧边导航保持同一视觉语言
      .backgroundColor($r('app.color.tabbar_glass'))
      .backdropBlur(24)
      .borderRadius($r('app.float.radius_card'))
      .border({ width: 1, color: $r('app.color.divider') })

      Column({ space: 8 }) {
        if (this.selectedChannels() !== null) {
          Row({ space: 8 }) {
            Text(this.selectedGroup)
              .fontSize(18)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('app.color.text_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
          .width('100%')
          .padding({ left: 4, top: 12, bottom: 4 })

          Scroll() {
            Flex({ wrap: FlexWrap.Wrap, justifyContent: FlexAlign.SpaceBetween }) {
              ForEach(this.selectedChannelList(),
                (channel: IptvChannel, index: number) => {
                  this.channelCard({
                    channel: channel,
                    key: `${this.selectedGroup}_${channel.url}_${index}`,
                    autoFocus: index === 0 && this.isTv()
                  })
                }, (channel: IptvChannel, index: number) => `${this.selectedGroup}_${channel.url}_${index}`)
            }
            .width('100%')
            .padding({ bottom: 4 })
          }
          .layoutWeight(1)
          .width('100%')
          .align(Alignment.Top)
          .scrollBar(BarState.Auto)
        } else {
          Column() {
            Text('请选择左侧分类')
              .fontSize(14)
              .fontColor($r('app.color.text_secondary'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        }
      }
      .layoutWeight(1)
      .height('100%')
    }
    .width('100%')
    .layoutWeight(1)
    // 与标题栏留出 12vp 间距，避免分类栏/频道区紧贴标题栏
    .padding({ left: 16, right: 16, top: this.headerHeightVp() + 12, bottom: 16 })
    .alignItems(VerticalAlign.Top)
  }

  private headerHeightVp(): number {
    return this.getUIContext().px2vp(this.safeTopPx) + GlassPageHeader.contentHeight();
  }

  build() {
    Stack({ alignContent: Alignment.Top }) {
      AmbientBackground()

    Column() {
      if (this.loading) {
        Column({ space: 12 }) {
          LoadingProgress().width(40).height(40).color($r('app.color.brand'))
          Text('正在解析播放列表…')
            .fontSize(13)
            .fontColor($r('app.color.text_secondary'))
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.channels.length === 0) {
        Column() {
          EmptyState({
            icon: Symbols.tv(),
            title: '还没有 IPTV 频道',
            description: '请到「设置 → IPTV」中添加 m3u / m3u8 / txt 播放列表链接'
          })
        }
        .width('100%')
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.isWide()) {
        this.wideLayout()
      } else {
        this.narrowGroups()
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.Transparent)

      GlassPageHeader({ title: 'IPTV' }) {
        Button({ type: ButtonType.Circle }) {
          SymbolGlyph(Symbols.history())
            .fontSize(20)
            .fontColor([$r('app.color.text_primary')])
        }
        .width(40)
        .height(40)
        .backgroundColor($r('app.color.surface_card'))
        .onClick(() => this.openHistory())
        .accessibilityText('IPTV 播放记录')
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
  historySheet() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Text('IPTV 播放记录')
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
                  Text(`${IptvPage.timeLabel(record.playedAt)} · ${record.path}`)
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
