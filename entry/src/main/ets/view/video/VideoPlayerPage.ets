import { MediaParam, NavDefaults } from '../../navigation/AppNav';
import { AppContainer } from '../../app/AppContainer';
import { FileSource } from '../../model/FileSource';
import { FileEntry } from '../../model/FileEntry';
import { FileKinds } from '../../model/FileKinds';
import { PlayableMedia } from '../../data/fs/FileSystemClient';
import { MediaDefaults, PlaybackSpeeds, TrackOption, VideoState,
  SubtitleIds, SubtitleKind, SubtitleOrigin, SubtitleTrackInfo } from '../../media/MediaTypes';
import { IjkVideoEngine } from '../../media/IjkVideoEngine';
import { FfmpegProbe, FfmpegProbeResult } from '../../media/FfmpegProbe';
import { SubtitleLoadResult, SubtitleManager } from '../../media/SubtitleManager';
import { PgsOverlayFrame, PgsOverlayLayer, SupSubtitle } from '../../media/SupSubtitle';
import { MpegTsDuration } from '../../media/MpegTsDuration';
import { ClientByteReader } from '../../media/ClientByteReader';
import { Fmt } from '../../utils/Format';
import { Symbols } from '../../components/Symbols';
import { KeyCode } from '@kit.InputKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { Logger } from '../../utils/Logger';
import { WindowTheme } from '../../utils/WindowTheme';

const HIDE_DELAY_MS: number = 4000;
const SUBTITLE_NOTICE_MS: number = 4000;
const SEEK_STEP_MS: number = 10000;
const TOOL_WIDTH: number = 78;
const TOOL_HEIGHT: number = 38;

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
  /** 播放区域可用宽高（vp），由 onAreaChange 得到；用于按"完整显示"计算画面尺寸 */
  @State areaWidth: number = 0;
  @State areaHeight: number = 0;

  /** ijk 引擎 id 必须与 XComponent id 一致 */
  private ijkEngine: IjkVideoEngine = new IjkVideoEngine('tomato_video_ijk');
  private ijkContext: object | undefined = undefined;
  private playable: PlayableMedia | null = null;
  private ijkStarted: boolean = false;
  private probeAudioTracks: TrackOption[] = [];
  private probeSelectedAudioId: number = -1;
  private probeHdrType: number = 0;
  private probeVideoWidth: number = 0;
  private probeVideoHeight: number = 0;
  private probeVideoCodec: string = '';
  private controller: XComponentController = new XComponentController();
  /** 统一字幕管理器：内嵌文本/内嵌 PGS/外挂文本/外挂 SUP 一套轨表与激活逻辑 */
  private subtitleManager: SubtitleManager = new SubtitleManager();
  /** 外挂/图形字幕正在准备（IO/解析/提取），叠加在画面上方提示 */
  @State subtitlePreparing: boolean = false;
  /** 字幕非致命提示（不支持/加载失败），短暂显示 */
  @State subtitleNotice: string = '';
  private subtitleNoticeTimer: number = -1;
  /** 当前应显示的外挂文本（随进度轮询刷新） */
  @State externalSubtitleText: string = '';
  @State pgsLayers: PgsOverlayLayer[] = [];
  private pgsDisplayIndex: number = -1;
  private pgsRequestSeq: number = 0;
  /** 字幕选择序号：慢加载（整文件抽 PGS）返回时凭它判断自己是否已被新选择取代 */
  private subtitleSelectSeq: number = 0;
  private container: AppContainer = AppContainer.get();
  private hideTimer: number = -1;
  private opened: boolean = false;
  private usedStream: boolean = false;
  private landscapeRequested: boolean = false;
  /** 是否真正进入全屏（旋转到横屏铺满）。非全屏（如智慧屏/2in1 宽窗）不隐藏状态栏 */
  private fullscreen: boolean = false;
  /** 窗口常亮当前状态：进度每 500ms 触发一次状态同步，不能每次都调窗口接口 */
  private screenOn: boolean = false;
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
    // 起播前的探测/缓冲可能超过系统息屏时间，进页面就先保持亮屏
    this.setKeepScreenOn(true);
    this.fullscreen = VideoPlayerPage.goesFullscreen();
    // 只有真正全屏（手机/平板旋转横屏）才隐藏状态栏；智慧屏/2in1 保持状态栏可见
    if (this.fullscreen) {
      WindowTheme.immersive('#000000');
    } else {
      WindowTheme.dark('#000000');
    }
    this.enterLandscape();
  }

  /** 手机/平板会旋转到横屏全屏；智慧屏与 2in1 本身是宽窗，视为非全屏 */
  private static goesFullscreen(): boolean {
    const type: string = deviceInfo.deviceType;
    return type !== 'tv' && type !== '2in1';
  }

  private showHdrNotice(): void {
    Logger.info('VideoPlayerPage', 'HDR 片源');
  }

  private applyState(state: VideoState): void {
    this.videoState = state;
    // 播放中（含缓冲、起播加载）保持亮屏；暂停、播完、出错后恢复系统息屏，避免常亮耗电
    this.setKeepScreenOn(state.playing || state.buffering || (state.loading && state.error === null));
    // 字幕轨表与选中项以 SubtitleManager 为唯一事实来源：引擎快照里的
    // subtitleTracks 在 open 之前是空的，直接采用会把菜单刷没
    this.syncSubtitleState();
    this.speedLabel = PlaybackSpeeds.label(state.speed);
    if (state.error !== null) {
      Logger.warn('VideoPlayerPage', `播放失败: ${state.error}`);
    }
    // 进度/开关变化：外挂文本按进度取当前 cue，PGS 按进度换帧
    this.externalSubtitleText = this.pickExternalText();
    this.refreshPgsOverlay();
  }

  /** 把 SubtitleManager 的轨表/选中项写回 UI 状态（内容不变则不触发重建） */
  private syncSubtitleState(): void {
    const tracks: SubtitleTrackInfo[] = this.subtitleManager.tracks();
    const current: SubtitleTrackInfo[] = this.videoState.subtitleTracks;
    let same: boolean = current.length === tracks.length;
    if (same) {
      for (let i = 0; i < tracks.length; i++) {
        if (current[i].id !== tracks[i].id || current[i].label !== tracks[i].label ||
          current[i].supported !== tracks[i].supported) {
          same = false;
          break;
        }
      }
    }
    if (!same) {
      this.videoState.subtitleTracks = tracks;
    }
    this.videoState.selectedSubtitleId = this.subtitleManager.active();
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
      this.probeAudioTracks, this.probeSelectedAudioId, this.subtitleManager.tracks(),
      this.controller.getXComponentSurfaceId(), this.probeHdrType, this.preferHardwareDecode(),
      this.subtitleManager.active());
  }

  /**
   * 4K / 高码率 REMUX 软解通常跟不上；HDR 必须硬解。
   * HEVC/AV1/VP9 的 1080p 以上也优先硬解，失败会由引擎自动回退 BUFFER 软解。
   */
  private preferHardwareDecode(): boolean {
    if (this.probeHdrType > 0) {
      return true;
    }
    if (this.probeVideoWidth >= 2560 || this.probeVideoHeight >= 1440) {
      return true;
    }
    const codec: string = this.probeVideoCodec.toLowerCase();
    if (this.probeVideoHeight >= 1000 &&
      (codec === 'hevc' || codec === 'av1' || codec === 'vp9')) {
      return true;
    }
    return false;
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.clearPcrProbeTimer();
    this.clearHideTimer();
    this.clearSubtitleNoticeTimer();
    this.ijkEngine.release();
    this.subtitleManager.release();
    this.pgsRequestSeq++;
    this.pgsLayers = [];
    this.pgsDisplayIndex = -1;
    this.setKeepScreenOn(false);
    this.exitLandscape();
    if (this.fullscreen) {
      WindowTheme.exitImmersive();
    } else {
      WindowTheme.light();
    }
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

  /**
   * 播放期间保持亮屏：不主动设置的话系统按默认超时（常见 30s）直接息屏。
   * 幂等：进度轮询每 500ms 同步一次状态，只有目标值变化时才请求窗口。
   */
  private setKeepScreenOn(keep: boolean): void {
    if (keep === this.screenOn) {
      return;
    }
    const stage: window.WindowStage | null = this.container.windowStage();
    if (stage === null) {
      // 窗口还没挂上：不记录目标值，下次状态同步会重试
      return;
    }
    this.screenOn = keep;
    try {
      const win: window.Window = stage.getMainWindowSync();
      win.setWindowKeepScreenOn(keep).catch((err: BusinessError) => {
        // 失败时回退记录，下一次状态变化会重试
        this.screenOn = !keep;
        Logger.warn('VideoPlayerPage', `设置窗口常亮失败 keep=${keep} code=${err.code}`);
      });
    } catch (err) {
      this.screenOn = !keep;
      Logger.warn('VideoPlayerPage', '获取主窗口失败（常亮设置）');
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

  /** 字幕提示 4 秒后自动消失，避免长期压在画面上 */
  private showSubtitleNotice(text: string): void {
    this.subtitlePreparing = false;
    this.subtitleNotice = text;
    this.clearSubtitleNoticeTimer();
    this.subtitleNoticeTimer = setTimeout(() => {
      this.subtitleNoticeTimer = -1;
      this.subtitleNotice = '';
    }, SUBTITLE_NOTICE_MS);
  }

  private clearSubtitleNoticeTimer(): void {
    if (this.subtitleNoticeTimer !== -1) {
      clearTimeout(this.subtitleNoticeTimer);
      this.subtitleNoticeTimer = -1;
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
      // 打开失败不会有引擎状态回调，手动结束"起播保活"
      this.setKeepScreenOn(false);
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
      if (this.disposed) {
        return;
      }
      this.playable = playable;
      this.usedStream = playable.url.length > 0;
      Logger.info('VideoPlayerPage', `播放来源: ${this.usedStream ? 'stream ' + playable.url : 'fd ' + playable.fd}`);
      const probe: FfmpegProbeResult | null = await FfmpegProbe.probe(playable);
      if (probe !== null) {
        this.probeAudioTracks = probe.audioTracks;
        this.probeSelectedAudioId = probe.selectedAudioId;
        this.probeHdrType = probe.hdrType;
        this.probeVideoWidth = probe.videoWidth;
        this.probeVideoHeight = probe.videoHeight;
        this.probeVideoCodec = probe.videoCodec;
      }
      if (this.disposed) {
        return;
      }
      // 统一字幕：内嵌轨来自探测，外挂候选来自同目录扫描，两份轨表收敛进 SubtitleManager
      const cacheDir: string = this.container.context()?.cacheDir ?? '';
      this.subtitleManager.configure(this.container.repository!, source, playable, cacheDir,
        this.probeVideoWidth, this.probeVideoHeight);
      this.subtitleManager.setEmbedded(probe !== null ? probe.subtitleTracks : []);
      await this.subtitleManager.discover(VideoPlayerPage.parentOf(this.param.path),
        VideoPlayerPage.baseName(this.param.name));
      if (this.disposed) {
        return;
      }
      this.syncSubtitleState();
      this.pickDefaultSubtitle();
      if (this.ijkContext !== undefined) {
        this.startIjkPlayback(0);
      }
      this.scheduleHide();
      if (this.videoState.durationMs <= 0) {
        this.schedulePcrProbe(source, 10000);
      }
    } catch (err) {
      Logger.error('VideoPlayerPage', '打开视频失败', err as Error);
      // 引擎没有起来，不会有状态回调；否则亮屏会一直保持到退出页面
      this.setKeepScreenOn(false);
    }
  }

  /**
   * 默认字幕策略：第一个外挂文本字幕（优先且无需 selectTrack），否则第一个内嵌文本轨，
   * 全都没有则保持关闭。PGS/图形字幕不默认挂载（用户手动选择时才提取解析）。
   */
  private pickDefaultSubtitle(): void {
    const tracks: SubtitleTrackInfo[] = this.subtitleManager.tracks();
    for (const track of tracks) {
      if (track.origin === SubtitleOrigin.EXTERNAL && track.kind === SubtitleKind.TEXT) {
        this.handleSubtitleSelect(track.id);
        return;
      }
    }
    for (const track of tracks) {
      if (track.origin === SubtitleOrigin.EMBEDDED && track.kind === SubtitleKind.TEXT) {
        this.handleSubtitleSelect(track.id);
        return;
      }
    }
  }

  /**
   * 统一字幕选择入口：所有字幕（内嵌文本/PGS、外挂文本/SUP）都走
   * SubtitleManager.activate 加载资源，页面按进度统一渲染；
   * 引擎只记录选中 id，不参与字幕解码。
   * 激活结果统一写回 videoState.selectedSubtitleId 与菜单勾选。
   */
  private handleSubtitleSelect(id: number): void {
    if (id !== SubtitleIds.OFF && !SubtitleIds.isExternal(id)) {
      const track: SubtitleTrackInfo | null = this.findSubtitleTrack(id);
      if (track === null) {
        return;
      }
    }
    // 内嵌 PGS 要整文件扫描，用户很可能等不及又换了一条（或干脆关掉）；
    // 旧任务返回时不能再去改状态，否则会把新选择的状态/勾选冲掉
    const seq: number = ++this.subtitleSelectSeq;
    // 引擎只记录选中状态；所有字幕轨都不再交给 ijk 解码（timedText 对零时长
    // 字幕包只显示一帧，PGS 也无法渲染）
    this.ijkEngine.setSubtitleSelection(id);
    this.videoState.selectedSubtitleId = id;
    this.subtitlePreparing = false;
    this.clearSubtitleNoticeTimer();
    this.subtitleNotice = '';
    // 切换瞬间先撤掉旧 PGS 图层：activate 会释放旧资源，避免界面上残留已释放的 PixelMap
    this.hidePgsOverlay();
    const preparing: boolean = id !== SubtitleIds.OFF;
    if (preparing) {
      // 文本字幕要读取/解析，内嵌文本与内嵌 PGS 还要整文件扫描，先给"准备中"反馈
      this.subtitlePreparing = true;
    }
    // 内嵌字幕从当前播放位置附近开始扫描（seek），避免大文件从头整片扫描导致字幕迟迟不出现
    const startMs: number = id === SubtitleIds.OFF ? 0 : this.videoState.positionMs;
    this.subtitleManager.activate(id, startMs).then((result: string) => {
      if (this.disposed) {
        return;
      }
      // 已被后续选择取代：这次加载的成败都不再代表当前状态（管理器内部也会丢弃过期结果）
      if (seq !== this.subtitleSelectSeq) {
        return;
      }
      if (result === SubtitleLoadResult.UNSUPPORTED) {
        this.revertSubtitleSelection();
        this.showSubtitleNotice('该字幕格式暂不支持显示');
        return;
      }
      if (result !== SubtitleLoadResult.OK) {
        this.revertSubtitleSelection();
        this.showSubtitleNotice('字幕加载失败');
        Logger.warn('VideoPlayerPage', `字幕激活失败 id=${id} result=${result}`);
        return;
      }
      this.subtitlePreparing = false;
      if (this.subtitleNotice.length > 0) {
        this.subtitleNotice = '';
      }
      // PGS 资源就绪后立即驱动一次叠加层（进度轮询要等下一个 500ms）
      this.externalSubtitleText = this.pickExternalText();
      this.refreshPgsOverlay();
    }).catch((err: Error) => {
      if (!this.disposed && seq === this.subtitleSelectSeq) {
        this.revertSubtitleSelection();
        this.showSubtitleNotice('字幕加载失败');
        Logger.warn('VideoPlayerPage', `字幕激活异常 id=${id} ${err.message}`);
      }
    });
    // 文本字幕立即清一次残留文本，避免旧字幕停留到新轨解析完成
    this.externalSubtitleText = '';
  }

  /** 激活失败：内外状态一并回退到"关闭字幕"，避免菜单勾着一条显示不出来的轨 */
  private revertSubtitleSelection(): void {
    this.subtitleManager.resetActive();
    this.ijkEngine.setSubtitleSelection(SubtitleIds.OFF);
    this.videoState.selectedSubtitleId = SubtitleIds.OFF;
    this.externalSubtitleText = '';
    this.hidePgsOverlay();
  }

  private findSubtitleTrack(id: number): SubtitleTrackInfo | null {
    for (const track of this.subtitleManager.tracks()) {
      if (track.id === id) {
        return track;
      }
    }
    return null;
  }

  private isBitmapTrack(id: number): boolean {
    const track: SubtitleTrackInfo | null = this.findSubtitleTrack(id);
    return track !== null && track.kind === SubtitleKind.BITMAP;
  }

  /** 文本字幕当前应显示的文本；关闭状态与图形字幕返回空 */
  private pickExternalText(): string {
    const id: number = this.subtitleManager.active();
    if (id === SubtitleIds.OFF || this.isBitmapTrack(id)) {
      return '';
    }
    return this.subtitleManager.textAt(this.videoState.positionMs);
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

  /** ijk 画面宽高比；引擎未上报时用 FFmpeg 探测结果，仍未知则按 16:9 */
  private ijkAspectRatio(): number {
    const width: number = this.videoState.videoWidth;
    const height: number = this.videoState.videoHeight;
    if (width > 0 && height > 0) {
      return width / height;
    }
    if (this.probeVideoWidth > 0 && this.probeVideoHeight > 0) {
      return this.probeVideoWidth / this.probeVideoHeight;
    }
    return 16 / 9;
  }

  /** 把 ArkUI 的 Length 安全换算成 vp 数值（避免使用 as 断言） */
  private lengthToNumber(value: number | string | Resource): number {
    if (typeof value === 'number') {
      return value;
    }
    if (typeof value === 'string') {
      const parsed: number = Number(value);
      return Number.isFinite(parsed) ? parsed : 0;
    }
    return 0;
  }

  /**
   * 画面宽度：按"完整显示（contain）"计算。
   * 视频比屏幕更宽（如 3840x1496）时按宽度铺满、上下留黑边；
   * 视频比屏幕更窄（如 4:3）时按高度铺满、左右留黑边，绝不裁切或拉伸。
   */
  private videoBoxWidth(): Length {
    const ratio: number = this.ijkAspectRatio();
    if (this.areaWidth <= 0 || this.areaHeight <= 0) {
      return '100%';
    }
    const screenRatio: number = this.areaWidth / this.areaHeight;
    return ratio >= screenRatio ? this.areaWidth : this.areaHeight * ratio;
  }

  private videoBoxHeight(): Length {
    const ratio: number = this.ijkAspectRatio();
    if (this.areaWidth <= 0 || this.areaHeight <= 0) {
      return '100%';
    }
    const screenRatio: number = this.areaWidth / this.areaHeight;
    return ratio >= screenRatio ? this.areaWidth / ratio : this.areaHeight;
  }

  /**
   * 根据播放进度切换 PGS 叠加层。
   * 只有 SubtitleManager 当前激活的是图形字幕（bitmap() 非空）才叠加；
   * 同一帧不重复渲染，异步结果用序号 token 防串台。
   */
  private refreshPgsOverlay(): void {
    const active: SupSubtitle | null = this.subtitleManager.bitmap();
    if (active === null || this.videoState.selectedSubtitleId !== this.subtitleManager.active()) {
      this.hidePgsOverlay();
      return;
    }
    const sup: SupSubtitle = active;
    const positionMs: number = this.videoState.positionMs;
    const index: number = sup.visibleIndexAt(positionMs);
    if (index === this.pgsDisplayIndex) {
      return;
    }
    this.pgsDisplayIndex = index;
    const token: number = ++this.pgsRequestSeq;
    if (index < 0) {
      this.pgsLayers = [];
      sup.markDisplayed(-1);
      return;
    }
    sup.frameAt(positionMs).then((frame: PgsOverlayFrame | null) => {
      if (this.disposed || token !== this.pgsRequestSeq ||
        this.subtitleManager.bitmap() !== sup) {
        return;
      }
      if (frame === null) {
        // 渲染失败也保持 pgsDisplayIndex，避免同一帧反复重试
        this.pgsLayers = [];
        sup.markDisplayed(-1);
        return;
      }
      this.pgsLayers = frame.layers;
      sup.markDisplayed(frame.displayIndex);
    }).catch((err: Error) => {
      Logger.warn('VideoPlayerPage', `PGS 字幕渲染失败: ${err.message}`);
    });
  }

  private hidePgsOverlay(): void {
    if (this.pgsDisplayIndex === -1 && this.pgsLayers.length === 0) {
      return;
    }
    this.pgsRequestSeq++;
    this.pgsDisplayIndex = -1;
    this.pgsLayers = [];
    const sup: SupSubtitle | null = this.subtitleManager.bitmap();
    if (sup !== null) {
      sup.markDisplayed(-1);
    }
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
    // seek 后内嵌字幕要按新位置重新做窗口提取，否则拖到未扫描区域会一直无字幕
    const active: number = this.subtitleManager.active();
    if (active !== SubtitleIds.OFF && !SubtitleIds.isExternal(active)) {
      this.handleSubtitleSelect(active);
    }
  }

  private controllerSetSpeed(speed: number): void {
    this.ijkEngine.setSpeed(speed);
  }

  private controllerSelectTrack(index: number): void {
    this.ijkEngine.selectAudioTrack(index);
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
          // PGS 叠加层与画面共用同一个宽高比容器，百分比坐标直接映射到画面区域
          Stack({ alignContent: Alignment.Center }) {
            XComponent({
              id: 'tomato_video_ijk',
              type: XComponentType.SURFACE,
              libraryname: 'ijkplayer_napi',
              controller: this.controller
            })
              .width('100%')
              .height('100%')
              .onLoad((context?: object) => {
                this.onSurfaceReady(context);
              })
            ForEach(this.pgsLayers, (layer: PgsOverlayLayer) => {
              Image(layer.pixelMap)
                .position({
                  x: `${(layer.xPct * 100).toFixed(4)}%`,
                  y: `${(layer.yPct * 100).toFixed(4)}%`
                })
                .width(`${(layer.wPct * 100).toFixed(4)}%`)
                .height(`${(layer.hPct * 100).toFixed(4)}%`)
                .objectFit(ImageFit.Fill)
                .interpolation(ImageInterpolation.Medium)
                .hitTestBehavior(HitTestMode.None)
            }, (layer: PgsOverlayLayer) => layer.layerKey)
          }
          .width(this.videoBoxWidth())
          .height(this.videoBoxHeight())
          .clip(true)
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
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
          // 快进/切轨/拖动进度时的等待反馈：不仅首帧加载，缓冲与 seek 中也会显示
          if (this.videoState.loading || this.videoState.buffering) {
            Column() {
              LoadingProgress()
                .width(44)
                .height(44)
                .color(Color.White)
            }
            .width(76)
            .height(76)
            .justifyContent(FlexAlign.Center)
            .alignItems(HorizontalAlign.Center)
            .backgroundColor($r('app.color.player_scrim'))
            .borderRadius(38)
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

        // 字幕层：所有文本字幕（内嵌/外挂）都由 SubtitleManager 按进度解析，
        // 统一在此渲染；贴近底部、避开工具栏
        if (this.externalSubtitleText.length > 0) {
          Column() {
            Text(this.externalSubtitleText)
              .fontSize(17)
              .fontColor(Color.White)
              .textAlign(TextAlign.Center)
              .maxLines(3)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .lineHeight(26)
              .padding({ left: 12, right: 12, top: 4, bottom: 4 })
              // 不铺背景条：普通字幕直接叠在画面上，用轻微描边投影保证亮场景可读
              .textShadow({ radius: 4, color: '#CC000000', offsetX: 0, offsetY: 1 })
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

        // 字幕提示：仅在不支持 / 加载失败时短暂显示；不再显示"字幕准备中"，避免遮挡画面
        if (this.subtitleNotice.length > 0) {
          Column() {
            Text(this.subtitleNotice)
              .fontSize(13)
              .fontColor(Color.White)
              .textAlign(TextAlign.Center)
              .padding({ left: 14, right: 14, top: 8, bottom: 8 })
              .backgroundColor($r('app.color.player_scrim'))
              .borderRadius(10)
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Start)
          .alignItems(HorizontalAlign.Center)
          .padding({ left: 24, right: 24, top: 108 })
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
      .onAreaChange((_oldArea: Area, newArea: Area) => {
        // 旋转/窗口尺寸变化时重新计算画面显示区域（横竖屏都会触发）
        this.areaWidth = this.lengthToNumber(newArea.width);
        this.areaHeight = this.lengthToNumber(newArea.height);
      })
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
      .padding({ left: 12, right: 12, top: 12, bottom: 12 })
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
      MenuItem({ content: this.videoState.selectedSubtitleId === SubtitleIds.OFF ? '✓ 关闭字幕' : '关闭字幕' })
        .onClick(() => {
          this.handleSubtitleSelect(SubtitleIds.OFF);
          this.scheduleHide();
        })
      if (this.videoState.subtitleTracks.length === 0) {
        MenuItem({ content: '没有字幕轨' })
          .enabled(false)
      }
      ForEach(this.videoState.subtitleTracks, (track: SubtitleTrackInfo) => {
        MenuItem({
          content: track.id === this.videoState.selectedSubtitleId ? `✓ ${track.label}` : track.label
        })
          .enabled(track.supported)
          .onClick(() => {
            this.handleSubtitleSelect(track.id);
            this.scheduleHide();
          })
      }, (track: SubtitleTrackInfo) => `s${track.id}`)
    }
  }
}
