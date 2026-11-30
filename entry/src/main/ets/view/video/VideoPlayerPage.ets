import { MediaParam, NavDefaults } from '../../navigation/AppNav';
import { AppContainer } from '../../app/AppContainer';
import { FileSource } from '../../model/FileSource';
import { FileEntry } from '../../model/FileEntry';
import { FileKinds } from '../../model/FileKinds';
import { PlayableMedia } from '../../data/fs/FileSystemClient';
import { MediaDefaults, PlaybackSpeeds, TrackOption, VideoState, ExternalSubtitle } from '../../media/MediaTypes';
import { IjkVideoEngine } from '../../media/IjkVideoEngine';
import { FfmpegProbe, FfmpegProbeResult } from '../../media/FfmpegProbe';
import { SubtitleCue, SubtitleParser } from '../../media/SubtitleParser';
import { MpegTsDuration } from '../../media/MpegTsDuration';
import { ClientByteReader } from '../../media/ClientByteReader';
import { Fmt } from '../../utils/Format';
import { Symbols } from '../../components/Symbols';
import { KeyCode } from '@kit.InputKit';
import { deviceInfo, BusinessError } from '@kit.BasicServicesKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { window } from '@kit.ArkUI';
import { Logger } from '../../utils/Logger';
import { WindowTheme } from '../../utils/WindowTheme';

const HIDE_DELAY_MS: number = 4000;
const SEEK_STEP_MS: number = 10000;
const TOOL_WIDTH: number = 78;
const TOOL_HEIGHT: number = 38;
/** 可自动挂载的外挂字幕后缀 */
const SUBTITLE_EXTENSIONS: string[] = ['srt', 'vtt', 'ass', 'ssa'];

/** 视频播放页（规范 §7.10）：XComponent 全屏画面 + 手势 seek + 倍速/音轨/字幕 */
@Component
export struct VideoPlayerPage {
  stack: NavPathStack = new NavPathStack();
  param: MediaParam = NavDefaults.media();

  @State videoState: VideoState = MediaDefaults.videoState('');
  @State controlsVisible: boolean = true;
  @State dragging: boolean = false;
  @State dragValue: number = 0;
  @State seekHint: string = '';
  @State speedLabel: string = '1x';
  @State pcrDurationMs: number = 0;

  /** ijk 引擎 id 必须与 XComponent id 一致 */
  private ijkEngine: IjkVideoEngine = new IjkVideoEngine('tomato_video_ijk');
  private ijkContext: object | undefined = undefined;
  private playable: PlayableMedia | null = null;
  private ijkStarted: boolean = false;
  private probeAudioTracks: TrackOption[] = [];
  private probeSubtitleTracks: TrackOption[] = [];
  private probeSelectedAudioId: number = -1;
  private probeHdrType: number = 0;
  private controller: XComponentController = new XComponentController();
  private externalLabel: string = '';
  private externalCues: SubtitleCue[] = [];
  private container: AppContainer = AppContainer.get();
  private hideTimer: number = -1;
  private opened: boolean = false;
  private usedStream: boolean = false;
  private landscapeRequested: boolean = false;
  private disposed: boolean = false;
  private pcrProbeTimer: number = -1;
  private pcrProbeAttempts: number = 0;

  /** 系统时长不可用（常见于 BDAV .m2ts）时用 PCR 探测结果驱动进度条（规范 §9.3） */
  private effectiveDuration(): number {
    return this.videoState.durationMs > 0 ? this.videoState.durationMs : this.pcrDurationMs;
  }

  private async probePcrDuration(source: FileSource): Promise<void> {
    if (this.disposed) {
      return;
    }
    const extension: string = FileKinds.extensionOf(this.param.name);
    if (extension !== 'ts' && extension !== 'm2ts' && extension !== 'mts' && extension !== 'm2v') {
      return;
    }
    try {
      const client = await this.container.repository!.clientFor(source);
      const stat = await client.stat(this.param.path);
      const reader: ClientByteReader = new ClientByteReader(client, this.param.path, stat.size);
      const durationMs: number = await MpegTsDuration.probe(reader);
      if (durationMs > 0 && !this.disposed) {
        this.pcrDurationMs = durationMs;
        Logger.info('VideoPlayerPage', `PCR 时长探测成功 ${Fmt.duration(durationMs)}`);
      }
    } catch (err) {
      Logger.warn('VideoPlayerPage', 'PCR 时长探测失败');
    }
  }

  /**
   * m2ts 的 PCR 探测会额外读头尾各 2MB，必须等起播稳定（在播放且未缓冲）后再做，
   * 否则会和回环代理抢同一条链路，直接放大高码率片源的卡顿。
   */
  private schedulePcrProbe(source: FileSource, delayMs: number): void {
    if (this.disposed) {
      return;
    }
    this.clearPcrProbeTimer();
    this.pcrProbeTimer = setTimeout(() => {
      this.pcrProbeTimer = -1;
      if (this.disposed || this.videoState.durationMs > 0) {
        return;
      }
      if (this.pcrProbeAttempts >= 6) {
        return;
      }
      if (!this.videoState.playing || this.videoState.buffering) {
        this.pcrProbeAttempts++;
        this.schedulePcrProbe(source, 5000);
        return;
      }
      this.probePcrDuration(source);
    }, delayMs);
  }

  private clearPcrProbeTimer(): void {
    if (this.pcrProbeTimer !== -1) {
      clearTimeout(this.pcrProbeTimer);
      this.pcrProbeTimer = -1;
    }
  }

  aboutToAppear(): void {
    this.ijkEngine.onChange((state: VideoState) => {
      this.applyState(state);
    });
    WindowTheme.immersive('#000000');
    this.enterLandscape();
  }

  private showHdrNotice(): void {
    Logger.info('VideoPlayerPage', 'HDR 片源');
  }

  private applyState(state: VideoState): void {
    this.videoState = state;
    this.speedLabel = PlaybackSpeeds.label(state.speed);
    if (state.error !== null) {
      Logger.warn('VideoPlayerPage', `播放失败: ${state.error}`);
    }
  }

  /** XComponent 就绪：首次打开或重建后按当前进度重开 ijk */
  private onSurfaceReady(context?: object): void {
    if (context !== undefined && context !== null) {
      this.ijkContext = context;
    }
    if (this.playable === null) {
      this.open();
      return;
    }
    this.startIjkPlayback(this.videoState.positionMs);
  }

  private startIjkPlayback(startMs: number): void {
    if (this.playable === null || this.ijkContext === undefined) {
      return;
    }
    this.ijkStarted = true;
    this.ijkEngine.open(this.playable, this.param.name, this.ijkContext, startMs,
      this.probeAudioTracks, this.probeSelectedAudioId, this.probeSubtitleTracks,
      this.externalLabel, this.externalCues, this.controller.getXComponentSurfaceId(),
      this.probeHdrType);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.clearPcrProbeTimer();
    this.clearHideTimer();
    this.ijkEngine.release();
    this.exitLandscape();
    WindowTheme.exitImmersive();
  }

  /** 进入视频页自动横屏（手机/平板）；智慧屏与 2in1 本身是宽屏，不做旋转 */
  private async enterLandscape(): Promise<void> {
    const type: string = deviceInfo.deviceType;
    if (type === 'tv' || type === '2in1') {
      return;
    }
    const stage: window.WindowStage | null = this.container.windowStage();
    if (stage === null) {
      return;
    }
    this.landscapeRequested = true;
    try {
      const win: window.Window = stage.getMainWindowSync();
      await win.setPreferredOrientation(window.Orientation.LANDSCAPE);
      Logger.info('VideoPlayerPage', '已切换为横屏');
    } catch (err) {
      Logger.warn('VideoPlayerPage', '切换横屏失败');
    }
  }

  /** 退出视频页恢复默认方向，避免上一页停留在横屏 */
  private async exitLandscape(): Promise<void> {
    if (!this.landscapeRequested) {
      return;
    }
    this.landscapeRequested = false;
    const stage: window.WindowStage | null = this.container.windowStage();
    if (stage === null) {
      return;
    }
    try {
      const win: window.Window = stage.getMainWindowSync();
      await win.setPreferredOrientation(window.Orientation.UNSPECIFIED);
      Logger.info('VideoPlayerPage', '已恢复默认屏幕方向');
    } catch (err) {
      Logger.warn('VideoPlayerPage', '恢复屏幕方向失败');
    }
  }

  private clearHideTimer(): void {
    if (this.hideTimer !== -1) {
      clearTimeout(this.hideTimer);
      this.hideTimer = -1;
    }
  }

  private scheduleHide(): void {
    this.clearHideTimer();
    this.hideTimer = setTimeout(() => {
      this.controlsVisible = false;
    }, HIDE_DELAY_MS);
  }

  private toggleControls(): void {
    this.controlsVisible = !this.controlsVisible;
    if (this.controlsVisible) {
      this.scheduleHide();
    }
  }

  private async open(): Promise<void> {
    if (this.opened) {
      return;
    }
    this.opened = true;
    const source: FileSource | null = this.container.findSource(this.param.sourceId);
    if (source === null) {
      return;
    }
    try {
      const entry: FileEntry = {
        name: this.param.name,
        path: this.param.path,
        isDirectory: false,
        size: this.param.size,
        lastModified: 0,
        mimeType: '',
        kind: this.param.kind
      };
      const playable: PlayableMedia = await this.container.repository!.playable(source, entry);
      this.playable = playable;
      this.usedStream = playable.url.length > 0;
      Logger.info('VideoPlayerPage', `播放来源: ${this.usedStream ? 'stream ' + playable.url : 'fd ' + playable.fd}`);
      const probe: FfmpegProbeResult | null = await FfmpegProbe.probe(playable);
      if (probe !== null) {
        this.probeAudioTracks = probe.audioTracks;
        this.probeSubtitleTracks = probe.subtitleTracks;
        this.probeSelectedAudioId = probe.selectedAudioId;
        this.probeHdrType = probe.hdrType;
      }
      await this.loadExternalSubtitle(source);
      if (this.ijkContext !== undefined) {
        this.startIjkPlayback(0);
      }
      this.scheduleHide();
      if (this.videoState.durationMs <= 0) {
        this.schedulePcrProbe(source, 10000);
      }
    } catch (err) {
      Logger.error('VideoPlayerPage', '打开视频失败', err as Error);
    }
  }

  /** 读取并解析同目录同名的外挂字幕（ijk 不支持挂载，改由应用自己渲染） */
  private async loadExternalSubtitle(source: FileSource): Promise<void> {
    const subtitles: ExternalSubtitle[] = await this.findExternalSubtitles(source);
    if (subtitles.length === 0) {
      return;
    }
    const subtitle: ExternalSubtitle = subtitles[0];
    try {
      const size: number = subtitle.size > 4 * 1024 * 1024 ? 4 * 1024 * 1024 : subtitle.size;
      const buffer: ArrayBuffer = new ArrayBuffer(size);
      const readLength: number = fs.readSync(subtitle.fd, buffer);
      const actual: ArrayBuffer = readLength > 0 && readLength < size ? buffer.slice(0, readLength) : buffer;
      const content: string = VideoPlayerPage.decodeSubtitle(actual);
      const extension: string = subtitle.name.lastIndexOf('.') >= 0
        ? subtitle.name.substring(subtitle.name.lastIndexOf('.') + 1).toLowerCase() : '';
      this.externalCues = SubtitleParser.parse(content, extension);
      this.externalLabel = subtitle.label;
      Logger.info('VideoPlayerPage', `外挂字幕解析 ${this.externalCues.length} 条 ${subtitle.name}`);
    } catch (err) {
      Logger.warn('VideoPlayerPage', `解析外挂字幕失败 ${subtitle.name}`);
    } finally {
      try {
        fs.closeSync(subtitle.fd);
      } catch (err) {
        Logger.warn('VideoPlayerPage', '关闭外挂字幕文件失败');
      }
    }
  }

  /** 按 BOM 选择编码，兼容 UTF-16 字幕 */
  private static decodeSubtitle(buffer: ArrayBuffer): string {
    const bytes: Uint8Array = new Uint8Array(buffer);
    let encoding: string = 'utf-8';
    if (bytes.length >= 2 && bytes[0] === 0xFF && bytes[1] === 0xFE) {
      encoding = 'utf-16le';
    } else if (bytes.length >= 2 && bytes[0] === 0xFE && bytes[1] === 0xFF) {
      encoding = 'utf-16be';
    }
    try {
      const decoder: util.TextDecoder = util.TextDecoder.create(encoding);
      return decoder.decodeToString(bytes);
    } catch (err) {
      const fallback: util.TextDecoder = util.TextDecoder.create('utf-8');
      return fallback.decodeToString(bytes);
    }
  }

  /**
   * 查找同目录下的外挂字幕：与视频同名的 .srt/.vtt/.ass。
   * 远程来源先把字幕物化成缓存文件再打开 fd（AVPlayer 只接受 fd）。
   */
  private async findExternalSubtitles(source: FileSource): Promise<ExternalSubtitle[]> {
    const repository = this.container.repository;
    if (repository === null) {
      return [];
    }
    const parent: string = VideoPlayerPage.parentOf(this.param.path);
    const base: string = VideoPlayerPage.baseName(this.param.name);
    const result: ExternalSubtitle[] = [];
    let entries: FileEntry[] = [];
    try {
      entries = await repository.list(source, parent);
    } catch (err) {
      Logger.warn('VideoPlayerPage', '读取字幕目录失败');
      return [];
    }
    // 同名可能同时存在 srt/ass/vtt：按 SUBTITLE_EXTENSIONS 的优先级只挂载一条
    for (const wanted of SUBTITLE_EXTENSIONS) {
      const match: FileEntry | null = VideoPlayerPage.pickSubtitle(entries, base, wanted);
      if (match === null) {
        continue;
      }
      try {
        const localPath: string = await repository.materializeToPath(source, match);
        const file: fs.File = fs.openSync(localPath, fs.OpenMode.READ_ONLY);
        result.push({
          path: localPath,
          name: match.name,
          label: `外挂 · ${wanted.toUpperCase()}`,
          fd: file.fd,
          size: match.size
        });
        Logger.info('VideoPlayerPage', `找到外挂字幕 ${match.name}`);
      } catch (err) {
        Logger.warn('VideoPlayerPage', `准备外挂字幕失败 ${match.name}`);
      }
      break;
    }
    return result;
  }

  private static pickSubtitle(entries: FileEntry[], base: string, extension: string): FileEntry | null {
    for (const entry of entries) {
      if (entry.isDirectory) {
        continue;
      }
      const lower: string = entry.name.toLowerCase();
      const slash: number = lower.lastIndexOf('.');
      if (slash <= 0) {
        continue;
      }
      if (lower.substring(0, slash) !== base || lower.substring(slash + 1) !== extension) {
        continue;
      }
      return entry;
    }
    return null;
  }

  private static baseName(name: string): string {
    const dot: number = name.lastIndexOf('.');
    return (dot > 0 ? name.substring(0, dot) : name).toLowerCase();
  }

  private static parentOf(path: string): string {
    const trimmed: string = path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    const slash: number = trimmed.lastIndexOf('/');
    return slash > 0 ? trimmed.substring(0, slash) : '/';
  }

  /** ijk 画面宽高比；未知时按 16:9 */
  private ijkAspectRatio(): number {
    const width: number = this.videoState.videoWidth;
    const height: number = this.videoState.videoHeight;
    if (width > 0 && height > 0) {
      return width / height;
    }
    return 16 / 9;
  }

  private seekBy(deltaMs: number): void {
    this.controllerSeekTo(this.videoState.positionMs + deltaMs);
    this.showSeekHint(deltaMs > 0 ? '快进 10 秒' : '快退 10 秒');
    this.scheduleHide();
  }

  /** 统一控制：全部走 ijkplayer 单流 */
  private controllerToggle(): void {
    this.ijkEngine.toggle();
  }

  private controllerSeekTo(positionMs: number): void {
    this.ijkEngine.seekTo(positionMs);
  }

  private controllerSetSpeed(speed: number): void {
    this.ijkEngine.setSpeed(speed);
  }

  private controllerSelectTrack(index: number): void {
    this.ijkEngine.selectTrack(index);
  }

  private showSeekHint(text: string): void {
    this.seekHint = text;
    setTimeout(() => {
      this.seekHint = '';
    }, 900);
  }

  build() {
    NavDestination() {
      Stack({ alignContent: Alignment.Bottom }) {
        // ijkplayer 单流：按原始比例显示，以高度铺满、宽度按宽高比计算，两侧留黑边
        Column() {
          XComponent({
            id: 'tomato_video_ijk',
            type: XComponentType.SURFACE,
            libraryname: 'ijkplayer_napi',
            controller: this.controller
          })
            .height('100%')
            .aspectRatio(this.ijkAspectRatio())
            .onLoad((context?: object) => {
              this.onSurfaceReady(context);
            })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .clip(true)

        // 原生 surface 可能吞掉点击：加一层透明捕获层，保证点击能唤出/隐藏工具栏
        Column()
          .width('100%')
          .height('100%')
          .backgroundColor(Color.Transparent)
          .onClick(() => this.toggleControls())

        Stack({ alignContent: Alignment.Center }) {
          if (this.seekHint.length > 0) {
            Text(this.seekHint)
              .fontSize(15)
              .fontColor(Color.White)
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .backgroundColor($r('app.color.player_scrim'))
              .borderRadius(16)
          }
          // 快进/切轨时的等待反馈：不仅首帧加载，缓冲中也会显示
          if (this.videoState.loading || this.videoState.buffering) {
            LoadingProgress()
              .width(48)
              .height(48)
              .color(Color.White)
          }
          if (this.videoState.error !== null && !this.videoState.playing && this.videoState.positionMs === 0) {
            Column({ space: 12 }) {
              Text(this.videoState.error)
                .fontSize(15)
                .fontColor(Color.White)
                .textAlign(TextAlign.Center)
              Button('返回')
                .type(ButtonType.Capsule)
                .backgroundColor($r('app.color.brand'))
                .onClick(() => this.stack.pop())
            }
            .padding(24)
          }
        }
        .width('100%')
        .height('100%')
        .hitTestBehavior(HitTestMode.Transparent)

        // 字幕层：贴近底部、避开工具栏，随 subtitleUpdate 实时更新
        if (this.videoState.subtitleText.length > 0) {
          Column() {
            Text(this.videoState.subtitleText)
              .fontSize(17)
              .fontColor(Color.White)
              .textAlign(TextAlign.Center)
              .maxLines(3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .lineHeight(26)
              .padding({ left: 12, right: 12, top: 4, bottom: 4 })
              .backgroundColor($r('app.color.player_scrim'))
              .borderRadius(6)
              .width('88%')
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.End)
          .padding({ left: 24, right: 24, bottom: this.controlsVisible ? 104 : 40 })
          .hitTestBehavior(HitTestMode.None)
        }

        // 非致命提示（如音轨编码不受支持）：短暂显示，不打断播放
        if (this.videoState.notice.length > 0) {
          Column() {
            Text(this.videoState.notice)
              .fontSize(14)
              .fontColor(Color.White)
              .textAlign(TextAlign.Center)
              .maxLines(2)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .padding({ left: 14, right: 14, top: 8, bottom: 8 })
              .backgroundColor($r('app.color.player_scrim'))
              .borderRadius(10)
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Start)
          .padding({ left: 24, right: 24, top: 64 })
          .hitTestBehavior(HitTestMode.None)
        }

        if (this.controlsVisible) {
          this.topBar()
          this.bottomBar()
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor(Color.Black)
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      .onKeyEvent((event: KeyEvent) => {
        if (event.type !== KeyType.Down) {
          return;
        }
        const code: number = event.keyCode;
        if (code === KeyCode.KEYCODE_SPACE || code === KeyCode.KEYCODE_MEDIA_PLAY_PAUSE ||
          code === KeyCode.KEYCODE_ENTER || code === KeyCode.KEYCODE_DPAD_CENTER) {
          this.controllerToggle();
          this.controlsVisible = true;
          this.scheduleHide();
          return;
        }
        if (code === KeyCode.KEYCODE_DPAD_LEFT) {
          this.seekBy(-SEEK_STEP_MS);
          return;
        }
        if (code === KeyCode.KEYCODE_DPAD_RIGHT) {
          this.seekBy(SEEK_STEP_MS);
        }
      })
      .gesture(
        PanGesture({ direction: PanDirection.Horizontal })
          .onActionStart(() => {
            this.dragging = true;
            this.dragValue = this.videoState.positionMs;
          })
          .onActionUpdate((event: GestureEvent) => {
            if (this.effectiveDuration() <= 0) {
              return;
            }
            const ratio: number = event.offsetX / 360;
            let target: number = this.dragValue + ratio * this.effectiveDuration();
            if (target < 0) {
              target = 0;
            }
            if (target > this.effectiveDuration()) {
              target = this.effectiveDuration();
            }
            this.seekHint = `${Fmt.duration(target)} / ${Fmt.duration(this.effectiveDuration())}`;
          })
          .onActionEnd((event: GestureEvent) => {
            this.dragging = false;
            if (this.effectiveDuration() > 0) {
              const ratio: number = event.offsetX / 360;
              const target: number = this.dragValue + ratio * this.effectiveDuration();
              this.controllerSeekTo(target);
            }
            this.seekHint = '';
            this.scheduleHide();
          })
      )
    }
    .hideTitleBar(true)
    .backgroundColor(Color.Black)
    .onBackPressed((): boolean => false)
  }

  @Builder
  topBar() {
    Row({ space: 8 }) {
      Button({ type: ButtonType.Circle }) {
        SymbolGlyph(Symbols.back()).fontSize(20).fontColor([Color.White])
      }
      .width(40)
      .height(40)
      .backgroundColor($r('app.color.player_scrim'))
      .onClick(() => this.stack.pop())

      Column({ space: 2 }) {
        Text(this.param.name)
          .fontSize(15)
          .fontColor(Color.White)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        Text(this.videoState.buffering ? '缓冲中…' : 'ijk')
          .fontSize(11)
          .fontColor(Color.White)
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .padding(12)
    .position({ x: 0, y: 0 })
  }

  @Builder
  bottomBar() {
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        Text(Fmt.duration(this.videoState.positionMs))
          .fontSize(12)
          .fontColor(Color.White)
          .width(56)
        Slider({
          value: this.videoState.positionMs,
          min: 0,
          max: this.effectiveDuration() > 0 ? this.effectiveDuration() : 1,
          step: 1
        })
          .layoutWeight(1)
          .height(32)
          .selectedColor($r('app.color.brand'))
          .onChange((value: number, mode: SliderChangeMode) => {
            if (mode === SliderChangeMode.End || mode === SliderChangeMode.Click) {
              this.controllerSeekTo(value);
              this.scheduleHide();
            }
          })
        Text(Fmt.duration(this.effectiveDuration()))
          .fontSize(12)
          .fontColor(Color.White)
          .width(64)
          .textAlign(TextAlign.End)
      }
      .width('100%')

      Row({ space: 8 }) {
        Button('快退')
          .type(ButtonType.Normal)
          .borderRadius(8)
          .width(TOOL_WIDTH)
          .height(TOOL_HEIGHT)
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.player_scrim'))
          .onClick(() => this.seekBy(-SEEK_STEP_MS))
          .accessibilityText('快退 10 秒')

        Button(this.videoState.playing ? '暂停' : '播放')
          .type(ButtonType.Normal)
          .borderRadius(8)
          .width(TOOL_WIDTH)
          .height(TOOL_HEIGHT)
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.brand'))
          .onClick(() => {
            this.controllerToggle();
            this.scheduleHide();
          })

        Button('快进')
          .type(ButtonType.Normal)
          .borderRadius(8)
          .width(TOOL_WIDTH)
          .height(TOOL_HEIGHT)
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.player_scrim'))
          .onClick(() => this.seekBy(SEEK_STEP_MS))
          .accessibilityText('快进 10 秒')

        Button(this.speedLabel)
          .type(ButtonType.Normal)
          .borderRadius(8)
          .width(TOOL_WIDTH)
          .height(TOOL_HEIGHT)
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.player_scrim'))
          .bindMenu(this.speedMenu(), {
            onAppear: () => this.clearHideTimer(),
            onDisappear: () => this.scheduleHide()
          })

        Button('音轨')
          .type(ButtonType.Normal)
          .borderRadius(8)
          .width(TOOL_WIDTH)
          .height(TOOL_HEIGHT)
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.player_scrim'))
          .bindMenu(this.audioMenu(), {
            onAppear: () => this.clearHideTimer(),
            onDisappear: () => this.scheduleHide()
          })

        Button('字幕')
          .type(ButtonType.Normal)
          .borderRadius(8)
          .width(TOOL_WIDTH)
          .height(TOOL_HEIGHT)
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.player_scrim'))
          .bindMenu(this.subtitleMenu(), {
            onAppear: () => this.clearHideTimer(),
            onDisappear: () => this.scheduleHide()
          })
      }
      .width('100%')
      .justifyContent(FlexAlign.SpaceEvenly)
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 12 })
    .backgroundColor($r('app.color.player_scrim'))
  }

  @Builder
  speedMenu() {
    Menu() {
      ForEach(PlaybackSpeeds.LIST, (speed: number) => {
        MenuItem({ content: speed === this.videoState.speed ? `✓ ${PlaybackSpeeds.label(speed)}` :
          PlaybackSpeeds.label(speed) })
          .onClick(() => {
            this.controllerSetSpeed(speed);
            this.scheduleHide();
          })
      }, (speed: number) => `${speed}`)
    }
  }

  @Builder
  audioMenu() {
    Menu() {
      if (this.videoState.audioTracks.length === 0) {
        MenuItem({ content: '没有可切换的音轨' })
          .enabled(false)
      }
      ForEach(this.videoState.audioTracks, (track: TrackOption) => {
        MenuItem({
          content: track.index === this.videoState.selectedAudioId ? `✓ ${track.label}` : track.label
        })
          .onClick(() => {
            this.controllerSelectTrack(track.index);
            this.scheduleHide();
          })
      }, (track: TrackOption) => `a${track.index}`)
    }
  }

  @Builder
  subtitleMenu() {
    Menu() {
      MenuItem({ content: this.videoState.selectedSubtitleId === -1 ? '✓ 关闭字幕' : '关闭字幕' })
        .onClick(() => {
          this.controllerSelectTrack(-1);
          this.scheduleHide();
        })
      if (this.videoState.subtitleTracks.length === 0) {
        MenuItem({ content: '没有字幕轨' })
          .enabled(false)
      }
      ForEach(this.videoState.subtitleTracks, (track: TrackOption) => {
        MenuItem({
          content: track.index === this.videoState.selectedSubtitleId ? `✓ ${track.label}` : track.label
        })
          .onClick(() => {
            this.controllerSelectTrack(track.index);
            this.scheduleHide();
          })
      }, (track: TrackOption) => `s${track.index}`)
    }
  }
}
