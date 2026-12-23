import { MediaParam, NavDefaults } from '../../navigation/AppNav';
import { AppContainer } from '../../app/AppContainer';
import { FileSource, SourceType, SourceUrl } from '../../model/FileSource';
import { FileEntry } from '../../model/FileEntry';
import { FileKinds, PreviewKind } from '../../model/FileKinds';
import { PlayableMedia } from '../../data/fs/FileSystemClient';
import { PlayHistoryRecord, PlayHistoryScope, PlayHistoryStore } from '../../data/store/PlayHistoryStore';
import { MediaDefaults, PlaybackSpeeds, TrackOption, VideoState,
  SubtitleIds, SubtitleKind, SubtitleOrigin, SubtitleTrackInfo } from '../../media/MediaTypes';
import { MpvVideoEngine } from '../../media/MpvVideoEngine';
import { SubtitleLoadResult, SubtitleManager } from '../../media/SubtitleManager';
import { PgsOverlayFrame, PgsOverlayLayer, SupSubtitle } from '../../media/SupSubtitle';
import { MpegTsDuration } from '../../media/MpegTsDuration';
import { ClientByteReader } from '../../media/ClientByteReader';
import { Fmt } from '../../utils/Format';
import { Symbols } from '../../components/Symbols';
import { KeyCode } from '@kit.InputKit';
import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { window } from '@kit.ArkUI';
import { Logger } from '../../utils/Logger';
import { WindowTheme } from '../../utils/WindowTheme';
import { SafeArea } from '../../utils/SafeArea';
import { MaterialCompat } from '../../utils/MaterialCompat';

const HIDE_DELAY_MS: number = 4000;
const SUBTITLE_NOTICE_MS: number = 4000;
const SEEK_STEP_MS: number = 10000;
/** 横向拖动进度：每 vp 位移对应的时长（越大越敏感），避免随手一滑就跨几十分钟 */
const GESTURE_SEEK_MS_PER_VP: number = 250;
/** 右侧上下滑动 60% 屏高可把音量从 0 调到 100 */
const GESTURE_VOLUME_SPAN_RATIO: number = 0.6;
const TOOL_WIDTH: number = 78;
const TOOL_HEIGHT: number = 38;

/** 自定义弹出菜单的行（@Builder 单参数对象） */
interface VideoToolMenuRow {
  label: string;
  selected: boolean;
  enabled: boolean;
  onTap: () => void;
}

interface VideoPopupStateEvent {
  isVisible: boolean;
}

/** 视频播放页（规范 §7.10）：XComponent 全屏画面 + 手势 seek + 倍速/音轨/字幕 */
@Component
export struct VideoPlayerPage {
  stack: NavPathStack = new NavPathStack();
  param: MediaParam = NavDefaults.media();

  @State videoState: VideoState = MediaDefaults.videoState('');
  /** 当前播放的文件名（播放列表切歌后更新） */
  @State currentName: string = '';
  @State controlsVisible: boolean = true;
  @State dragging: boolean = false;
  @State dragValue: number = 0;
  @State seekHint: string = '';
  @State speedLabel: string = '1x';
  @State pcrDurationMs: number = 0;
  /** 右侧上下滑手势控制的播放音量（0-100） */
  @State volumePercent: number = 100;
  /** 左侧上下滑手势控制的窗口亮度（0-100） */
  @State brightnessPercent: number = 50;
  /** 播放区域可用宽高（vp），由 onAreaChange 得到；用于按"完整显示"计算画面尺寸 */
  @State areaWidth: number = 0;
  @State areaHeight: number = 0;
  /** 缓冲提示：短暂缓冲（如切字幕）不闪加载圈，持续缓冲才显示 */
  @State showBufferingOverlay: boolean = false;
  /** 状态栏高度（vp）：标题栏顶部与状态栏底部对齐 */
  @State statusBarInsetVp: number = 0;
  /** 底部手势条避让高度（vp），避免工具栏按钮贴住系统横条 */
  @State bottomInsetVp: number = 0;

  private mpvEngine: MpvVideoEngine | null = null;
  /** 当前设备缺少 mpv 原生库（x86_64 模拟器）时置 true，页面降级为不可播提示 */
  @State engineUnavailable: boolean = false;
  private playable: PlayableMedia | null = null;

  private mpvDirectUrl: string = '';
  private mpvHeaders: Map<string, string> | null = null;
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
  private historyStore: PlayHistoryStore = new PlayHistoryStore();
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
  /** 当前上下滑手势控制的是音量还是亮度 */
  private gestureSide: string = '';
  private gestureStartVolume: number = 100;
  private gestureStartBrightness: number = 0.5;
  private gestureHintTimer: number = -1;
  private brightnessChanged: boolean = false;
  private bufferingTimer: number = -1;
  /** 切字幕后的缓冲宽限期：这段时间内的 buffering 不展示加载圈 */
  private subtitleSwitchGraceUntil: number = 0;
  /** 同目录视频播放列表 */
  private source: FileSource | null = null;
  private videoEntries: FileEntry[] = [];
  private videoIndex: number = 0;
  private currentPath: string = '';
  private switchingVideo: boolean = false;
  /** 当前展开的自定义菜单：none / video / audio / subtitle / speed */
  @State activeMenu: string = 'none';
  private videoMenuScroller: Scroller = new Scroller();
  private audioMenuScroller: Scroller = new Scroller();
  private subtitleMenuScroller: Scroller = new Scroller();
  private speedMenuScroller: Scroller = new Scroller();

  /** 系统时长不可用（常见于 BDAV .m2ts）时用 PCR 探测结果驱动进度条（规范 §9.3） */
  private effectiveDuration(): number {
    return this.videoState.durationMs > 0 ? this.videoState.durationMs : this.pcrDurationMs;
  }

  private async probePcrDuration(source: FileSource): Promise<void> {
    if (this.disposed) {
      return;
    }
    const extension: string = FileKinds.extensionOf(this.currentName);
    if (extension !== 'ts' && extension !== 'm2ts' && extension !== 'mts' && extension !== 'm2v') {
      return;
    }
    try {
      const client = await this.container.repository!.clientFor(source);
      const stat = await client.stat(this.currentPath);
      const reader: ClientByteReader = new ClientByteReader(client, this.currentPath, stat.size);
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
    this.currentName = this.param.name;
    this.currentPath = this.param.path;
    const historyContext = this.container.context();
    if (historyContext !== null) {
      this.historyStore.init(historyContext);
    }
    SafeArea.enterPlayerImmersive();
    if (MpvVideoEngine.isSupported()) {
      const engine: MpvVideoEngine = new MpvVideoEngine();
      this.mpvEngine = engine;
      engine.onChange((state: VideoState) => {
        this.applyState(state);
      });
      engine.bindEnd(() => {
        this.handleVideoCompleted();
      });
    } else {
      this.engineUnavailable = true;
    }
    // 起播前的探测/缓冲可能超过系统息屏时间，进页面就先保持亮屏
    this.setKeepScreenOn(true);
    this.fullscreen = VideoPlayerPage.goesFullscreen();
    // 状态栏跟随顶部工具栏显隐；智慧屏/2in1 保持普通深色系统栏
    if (this.fullscreen) {
      // 先关闭 Navigation 的安全区 padding，让画面真正铺满窗口；
      // 否则状态栏显隐会改变 padding，导致画面被重新测量。
      SafeArea.enterVideoFullscreen();
      WindowTheme.enterVideoPlayback();
      this.refreshStatusBarInset();
      this.initBrightness();
    } else {
      WindowTheme.dark('#000000');
    }
    const engine: MpvVideoEngine | null = this.mpvEngine;
    if (engine === null) {
      this.setKeepScreenOn(false);
      return;
    }
    this.volumePercent = Math.round(engine.volumePercent());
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
    this.mergeExternalSubtitleTracks();
    this.speedLabel = PlaybackSpeeds.label(state.speed);
    this.updateBuffering(state);
    if (state.error !== null) {
      Logger.warn('VideoPlayerPage', `播放失败: ${state.error}`);
    }
    // 进度/开关变化：外挂文本按进度取当前 cue，PGS 按进度换帧
    this.externalSubtitleText = this.pickExternalText();
    this.refreshPgsOverlay();
  }

  /**
   * 缓冲提示去抖：切换字幕/音轨时 mpv 会短暂上报 buffering，
   * 立即显示加载圈会让用户误以为播放中断；只有持续缓冲才显示。
   */
  private updateBuffering(state: VideoState): void {
    if (!state.buffering) {
      if (this.bufferingTimer !== -1) {
        clearTimeout(this.bufferingTimer);
        this.bufferingTimer = -1;
      }
      if (this.showBufferingOverlay) {
        this.showBufferingOverlay = false;
      }
      return;
    }
    if (this.showBufferingOverlay || this.bufferingTimer !== -1) {
      return;
    }
    const graceLeft: number = this.subtitleSwitchGraceUntil - Date.now();
    const delay: number = graceLeft > 0 ? graceLeft + 400 : 400;
    this.bufferingTimer = setTimeout(() => {
      this.bufferingTimer = -1;
      if (!this.disposed && this.videoState.buffering) {
        this.showBufferingOverlay = true;
      }
    }, delay);
  }

  /** 把外挂字幕候选并入 mpv 的内嵌轨表；外挂选中项优先显示 */
  private mergeExternalSubtitleTracks(): void {
    // 只保留引擎的内嵌轨，再拼接外挂轨，避免多次合并产生重复项
    const embedded: SubtitleTrackInfo[] =
      this.videoState.subtitleTracks.filter((track: SubtitleTrackInfo): boolean =>
        track.origin === SubtitleOrigin.EMBEDDED);
    const external: SubtitleTrackInfo[] = this.subtitleManager.tracks();
    this.videoState.subtitleTracks = embedded.concat(external);
    const externalActive: number = this.subtitleManager.active();
    if (externalActive !== SubtitleIds.OFF) {
      this.videoState.selectedSubtitleId = externalActive;
    }
  }

  /** XComponent 就绪：首次打开；surface 重建由 mpv 播放器自行重新绑定 */
  private onSurfaceReady(): void {
    if (this.playable === null) {
      this.open();
    }
  }

  /** 视频自然播放结束：切到同目录列表的下一部（列表循环） */
  private handleVideoCompleted(): void {
    // 网络流没有同目录列表，播完即停止
    if (this.param.streamUrl !== undefined && this.param.streamUrl.length > 0) {
      return;
    }
    if (!this.container.settings().videoAutoPlayNext) {
      return;
    }
    if (this.switchingVideo || this.disposed || this.videoEntries.length === 0) {
      return;
    }
    this.playVideoAt(this.videoIndex + 1);
  }

  aboutToDisappear(): void {
    this.disposed = true;
    this.clearPcrProbeTimer();
    this.clearHideTimer();
    this.clearSubtitleNoticeTimer();
    if (this.bufferingTimer !== -1) {
      clearTimeout(this.bufferingTimer);
      this.bufferingTimer = -1;
    }
    this.mpvEngine?.release();
    this.subtitleManager.release();
    this.pgsRequestSeq++;
    this.pgsLayers = [];
    this.pgsDisplayIndex = -1;
    this.setKeepScreenOn(false);
    this.clearGestureHintTimer();
    this.restoreBrightness();
    this.exitLandscape();
    if (this.fullscreen) {
      WindowTheme.leaveVideoPlayback();
      SafeArea.exitVideoFullscreen();
    } else {
      WindowTheme.light();
    }
    SafeArea.exitPlayerImmersive();
  }

  /** 读取状态栏/底部手势条避让高度（只在 >0 时更新，隐藏时保留上次值） */
  private refreshStatusBarInset(): void {
    const stage: window.WindowStage | null = this.container.windowStage();
    if (stage === null) {
      return;
    }
    try {
      const win: window.Window = stage.getMainWindowSync();
      const system: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      if (system.topRect.height > 0) {
        this.statusBarInsetVp = this.getUIContext().px2vp(system.topRect.height);
      }
    } catch (err) {
      Logger.warn('VideoPlayerPage', '读取状态栏高度失败');
    }
    try {
      const win: window.Window = stage.getMainWindowSync();
      const indicator: window.AvoidArea =
        win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      const bottomPx: number = indicator.bottomRect.height;
      if (bottomPx > 0) {
        this.bottomInsetVp = this.getUIContext().px2vp(bottomPx);
      }
    } catch (err) {
      Logger.warn('VideoPlayerPage', '读取底部手势条高度失败');
    }
  }

  /** 记录系统当前亮度作为手势起点；-1 表示跟随系统，按 50% 起调 */
  private initBrightness(): void {
    const stage: window.WindowStage | null = this.container.windowStage();
    if (stage === null) {
      return;
    }
    try {
      const win: window.Window = stage.getMainWindowSync();
      const current: number = win.getWindowProperties().brightness;
      this.gestureStartBrightness = current >= 0 ? current : 0.5;
      this.brightnessPercent = Math.round(this.gestureStartBrightness * 100);
    } catch (err) {
      this.gestureStartBrightness = 0.5;
      this.brightnessPercent = 50;
    }
  }

  private applyBrightness(level: number): void {
    const stage: window.WindowStage | null = this.container.windowStage();
    if (stage === null) {
      return;
    }
    try {
      const win: window.Window = stage.getMainWindowSync();
      this.brightnessChanged = true;
      win.setWindowBrightness(level).catch((err: BusinessError) => {
        Logger.warn('VideoPlayerPage', `设置窗口亮度失败 code=${err.code}`);
      });
    } catch (err) {
      Logger.warn('VideoPlayerPage', '获取主窗口失败（亮度设置）');
    }
  }

  /** 退出页面时把窗口亮度交还给系统，避免影响其他页面 */
  private restoreBrightness(): void {
    if (!this.brightnessChanged) {
      return;
    }
    this.brightnessChanged = false;
    const stage: window.WindowStage | null = this.container.windowStage();
    if (stage === null) {
      return;
    }
    try {
      const win: window.Window = stage.getMainWindowSync();
      win.setWindowBrightness(-1).catch((err: BusinessError) => {
        Logger.warn('VideoPlayerPage', `恢复窗口亮度失败 code=${err.code}`);
      });
    } catch (err) {
      Logger.warn('VideoPlayerPage', '获取主窗口失败（恢复亮度）');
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
      this.setControlsVisible(false);
    }, HIDE_DELAY_MS);
  }

  private setControlsVisible(visible: boolean): void {
    this.controlsVisible = visible;
    // 标题栏与系统状态栏一起显隐；画面铺满窗口由 SafeArea.enterVideoFullscreen 保证，
    // 状态栏变化不会再改变 Navigation 的 padding，因此画面尺寸保持稳定。
    if (this.fullscreen) {
      WindowTheme.setStatusBarVisible(visible);
    }
  }

  private toggleControls(): void {
    const visible: boolean = !this.controlsVisible;
    this.setControlsVisible(visible);
    if (visible) {
      this.scheduleHide();
    }
  }

  /**
   * mpv 直连 WebDAV：避免再经本机回环代理（真机上 native 侧连 ArkTS TCP 服务不稳定），
   * 直接把源 URL + Basic 认证头交给 mpv，FFmpeg 自己按 Range 读取。
   */
  private async prepareDirectSource(source: FileSource): Promise<void> {
    this.mpvDirectUrl = '';
    this.mpvHeaders = null;
    if (source.type !== SourceType.WEBDAV || source.url.length === 0) {
      return;
    }
    try {
      const password: string = await this.container.repository!.passwordOf(source);
      const base: string = source.url.endsWith('/') ?
        source.url.substring(0, source.url.length - 1) : source.url;
      const relative: string = this.currentPath.startsWith('/') ?
        this.currentPath.substring(1) : this.currentPath;
      this.mpvDirectUrl = `${base}/${SourceUrl.encodePath(relative)}`;
      this.mpvHeaders = MpvVideoEngine.basicAuthHeaders(source.username, password);
      Logger.info('VideoPlayerPage', `mpv 直连 WebDAV: ${this.mpvDirectUrl}`);
    } catch (err) {
      Logger.warn('VideoPlayerPage', '构造 WebDAV 直连地址失败，回退本机代理');
      this.mpvDirectUrl = '';
      this.mpvHeaders = null;
    }
  }

  private async open(): Promise<void> {
    if (this.opened) {
      return;
    }
    this.opened = true;
    const streamUrl: string = this.param.streamUrl !== undefined ? this.param.streamUrl : '';
    if (streamUrl.length > 0) {
      await this.playStreamUrl(streamUrl);
      return;
    }
    const source: FileSource | null = this.container.findSource(this.param.sourceId);
    if (source === null) {
      // 打开失败不会有引擎状态回调，手动结束"起播保活"
      this.setKeepScreenOn(false);
      return;
    }
    this.source = source;
    await this.loadVideoPlaylist(source);
    await this.playVideoAt(this.videoIndex);
  }

  /** 直接播放网络流（流媒体 / IPTV），不经过存储库与同目录播放列表 */
  private async playStreamUrl(url: string): Promise<void> {
    if (url.length === 0) {
      this.setKeepScreenOn(false);
      return;
    }
    const title: string = this.param.name.length > 0 ? this.param.name : '流媒体';
    this.videoEntries = [this.fallbackEntry()];
    this.videoIndex = 0;
    this.currentName = title;
    this.currentPath = '';
    this.playable = { fd: -1, path: '', url: url, mimeType: 'video/mp4' };
    this.usedStream = true;
    this.mpvDirectUrl = url;
    this.mpvHeaders = null;
    this.pcrDurationMs = 0;
    this.externalSubtitleText = '';
    this.subtitleNotice = '';
    this.videoState.selectedSubtitleId = SubtitleIds.OFF;
    this.mpvEngine?.open(this.playable, title, 0, MpvVideoEngine.AUTO_SUBTITLE, url, null);
    this.scheduleHide();
  }

  private fallbackEntry(): FileEntry {
    return {
      name: this.param.name,
      path: this.param.path,
      isDirectory: false,
      size: this.param.size,
      lastModified: 0,
      mimeType: '',
      kind: this.param.kind
    };
  }

  /** 加载同目录视频文件，构成可自动连播的列表 */
  private async loadVideoPlaylist(source: FileSource): Promise<void> {
    const fallback: FileEntry[] = [this.fallbackEntry()];
    try {
      const parent: string = VideoPlayerPage.parentOf(this.param.path);
      const entries: FileEntry[] = await this.container.repository!.list(source, parent);
      const videos: FileEntry[] = [];
      for (const entry of entries) {
        if (!entry.isDirectory && entry.kind === PreviewKind.VIDEO) {
          videos.push(entry);
        }
      }
      if (videos.length === 0) {
        this.videoEntries = fallback;
        this.videoIndex = 0;
        return;
      }
      videos.sort((a: FileEntry, b: FileEntry): number => {
        if (a.name === b.name) {
          return 0;
        }
        return a.name < b.name ? -1 : 1;
      });
      let index: number = 0;
      for (let i = 0; i < videos.length; i++) {
        if (videos[i].path === this.param.path) {
          index = i;
          break;
        }
      }
      this.videoEntries = videos;
      this.videoIndex = index;
      Logger.info('VideoPlayerPage', `视频播放列表 ${videos.length} 项，当前 ${index + 1}`);
    } catch (err) {
      Logger.warn('VideoPlayerPage', '加载视频目录失败，仅播放当前文件');
      this.videoEntries = fallback;
      this.videoIndex = 0;
    }
  }

  /** 播放列表中的某一项；首次播放与自动连播共用同一套流程 */
  private async playVideoAt(index: number): Promise<void> {
    const source: FileSource | null = this.source;
    if (source === null || this.videoEntries.length === 0 || this.switchingVideo) {
      return;
    }
    this.switchingVideo = true;
    try {
      const total: number = this.videoEntries.length;
      let target: number = index % total;
      if (target < 0) {
        target += total;
      }
      const entry: FileEntry = this.videoEntries[target];
      this.videoIndex = target;
      this.currentName = entry.name;
      this.currentPath = entry.path;
      this.recordStorageHistory(entry);
      this.pcrDurationMs = 0;
      this.pcrProbeAttempts = 0;
      this.clearPcrProbeTimer();
      this.subtitleSelectSeq++;
      this.externalSubtitleText = '';
      this.subtitleNotice = '';
      this.clearSubtitleNoticeTimer();
      this.hidePgsOverlay();
      this.subtitleSwitchGraceUntil = 0;
      this.videoState.selectedSubtitleId = SubtitleIds.OFF;

      const playable: PlayableMedia = await this.container.repository!.playable(source, entry);
      if (this.disposed) {
        return;
      }
      this.playable = playable;
      this.usedStream = playable.url.length > 0;
      Logger.info('VideoPlayerPage',
        `播放来源: ${this.usedStream ? 'stream ' + playable.url : 'path ' + playable.path}`);
      await this.prepareDirectSource(source);
      // 内嵌字幕交给 mpv；这里只负责发现同目录外挂字幕，作为叠加层候选
      const cacheDir: string = this.container.context()?.cacheDir ?? '';
      this.subtitleManager.configure(this.container.repository!, source, playable, cacheDir, 1920, 1080);
      this.subtitleManager.setEmbedded([]);
      await this.subtitleManager.discover(VideoPlayerPage.parentOf(entry.path),
        VideoPlayerPage.baseName(entry.name));
      if (this.disposed) {
        return;
      }
      this.mergeExternalSubtitleTracks();
      this.pickDefaultSubtitle();
      const externalActive: number = this.subtitleManager.active();
      const useExternal: boolean = externalActive !== SubtitleIds.OFF || this.hasDefaultExternalText();
      const initialSubtitleId: number = useExternal ? SubtitleIds.OFF : MpvVideoEngine.AUTO_SUBTITLE;
      this.mpvEngine?.open(playable, entry.name, 0, initialSubtitleId,
        this.mpvDirectUrl, this.mpvHeaders);
      this.scheduleHide();
      if (this.videoState.durationMs <= 0) {
        this.schedulePcrProbe(source, 10000);
      }
    } catch (err) {
      Logger.error('VideoPlayerPage', '打开视频失败', err as Error);
      // 引擎没有起来，不会有状态回调；否则亮屏会一直保持到退出页面
      this.setKeepScreenOn(false);
    } finally {
      this.switchingVideo = false;
    }
  }

  /** 存储库视频播放记录（上限为 0 时不记录） */
  private recordStorageHistory(entry: FileEntry): void {
    const limit: number = this.container.settings().storageHistoryLimit;
    if (limit <= 0 || this.param.sourceId.length === 0) {
      return;
    }
    const record: PlayHistoryRecord = {
      key: `${this.param.sourceId}|${entry.path}`,
      title: entry.name,
      path: entry.path,
      sourceId: this.param.sourceId,
      streamUrl: '',
      hideToolbar: false,
      playedAt: Date.now()
    };
    this.historyStore.add(PlayHistoryScope.STORAGE, record, limit);
  }

  /** 从播放列表菜单手动选择 */
  private selectVideo(index: number): void {
    if (index === this.videoIndex) {
      return;
    }
    this.playVideoAt(index);
  }

  /** 选择本地字幕文件并立即加载 */
  private async pickSubtitleFile(): Promise<void> {
    try {
      const options: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      options.maxSelectNumber = 1;
      const documentPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker();
      const uris: string[] = await documentPicker.select(options);
      if (uris.length === 0) {
        return;
      }
      const uri: string = uris[0];
      const slash: number = uri.lastIndexOf('/');
      const rawName: string = slash >= 0 ? uri.substring(slash + 1) : uri;
      let name: string = rawName;
      try {
        name = decodeURIComponent(rawName);
      } catch (err) {
        name = rawName;
      }
      const cacheDir: string = this.container.context()?.cacheDir ?? '';
      if (cacheDir.length === 0) {
        this.showSubtitleNotice('无法读取本地字幕');
        return;
      }
      const dot: number = name.lastIndexOf('.');
      const ext: string = dot >= 0 ? name.substring(dot + 1).toLowerCase() : '';
      if (['srt', 'vtt', 'ass', 'ssa', 'sup'].indexOf(ext) < 0) {
        this.showSubtitleNotice('不支持的字幕格式');
        return;
      }
      const target: string = `${cacheDir}/subtitle_local_${Date.now()}.${ext}`;
      const srcFile: fs.File = fs.openSync(uri, fs.OpenMode.READ_ONLY);
      try {
        fs.copyFileSync(srcFile.fd, target);
      } finally {
        fs.closeSync(srcFile);
      }
      const track: SubtitleTrackInfo | null = this.subtitleManager.addLocalSubtitle(target, name);
      if (track === null) {
        this.showSubtitleNotice('字幕加载失败');
        return;
      }
      this.mergeExternalSubtitleTracks();
      this.handleSubtitleSelect(track.id);
    } catch (err) {
      Logger.warn('VideoPlayerPage', '选择本地字幕失败');
      this.showSubtitleNotice('选择字幕失败');
    }
  }

  /**
   * 默认字幕策略：第一个外挂文本字幕（优先且无需 selectTrack），否则第一个内嵌文本轨，
   * 全都没有则保持关闭。PGS/图形字幕不默认挂载（用户手动选择时才提取解析）。
   */
  private hasDefaultExternalText(): boolean {
    for (const track of this.subtitleManager.tracks()) {
      if (track.origin === SubtitleOrigin.EXTERNAL && track.kind === SubtitleKind.TEXT) {
        return true;
      }
    }
    return false;
  }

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
    // 切字幕期间不要因为 mpv 短暂的 buffering 上报就显示加载圈
    this.subtitleSwitchGraceUntil = Date.now() + 1500;
    // 容器内嵌字幕：交给 mpv 解码/渲染（文本 + PGS 图形字幕）
    if (id !== SubtitleIds.OFF && !SubtitleIds.isExternal(id)) {
      const track: SubtitleTrackInfo | null = this.findSubtitleTrack(id);
      if (track === null || this.videoState.selectedSubtitleId === id) {
        return;
      }
      if (this.subtitleManager.active() !== SubtitleIds.OFF) {
        this.subtitleManager.resetActive();
        this.hidePgsOverlay();
      }
      this.externalSubtitleText = '';
      this.subtitlePreparing = false;
      this.clearSubtitleNoticeTimer();
      this.subtitleNotice = '';
      this.videoState.selectedSubtitleId = id;
      this.mpvEngine?.setSubtitleSelection(id);
      return;
    }
    // 关闭字幕：已经关闭时不再重复设置，避免 mpv 轨道重建
    if (id === SubtitleIds.OFF) {
      if (this.subtitleManager.active() !== SubtitleIds.OFF) {
        this.subtitleManager.resetActive();
        this.hidePgsOverlay();
      }
      if (this.mpvEngine?.currentSubtitleId() !== SubtitleIds.OFF) {
        this.mpvEngine?.setSubtitleSelection(SubtitleIds.OFF);
      }
      this.externalSubtitleText = '';
      this.subtitlePreparing = false;
      this.clearSubtitleNoticeTimer();
      this.subtitleNotice = '';
      this.videoState.selectedSubtitleId = SubtitleIds.OFF;
      return;
    }
    // 外挂字幕：先在后台完整加载/解析，成功后再切换叠加层与 mpv 选中项。
    // 加载期间保持当前字幕继续显示，视频播放不受任何影响。
    const seq: number = ++this.subtitleSelectSeq;
    this.clearSubtitleNoticeTimer();
    this.subtitleNotice = '';
    this.subtitleManager.prepareExternal(id).then((result: string) => {
      if (this.disposed || seq !== this.subtitleSelectSeq) {
        return;
      }
      if (result !== SubtitleLoadResult.OK) {
        // 新字幕不可用：保留原来正在显示的字幕，只给一次提示
        this.showSubtitleNotice(result === SubtitleLoadResult.UNSUPPORTED ?
          '该字幕格式暂不支持显示' : '字幕加载失败');
        Logger.warn('VideoPlayerPage', `字幕后台加载失败 id=${id} result=${result}`);
        return;
      }
      // 提交：关闭 mpv 内嵌字幕，改用 SubtitleManager 叠加层渲染文本 / SUP。
      // 已经是关闭状态时不再调用，避免 mpv 因重复设置 sid 产生一次无谓的轨道重建。
      if (this.mpvEngine?.currentSubtitleId() !== SubtitleIds.OFF) {
        this.mpvEngine?.setSubtitleSelection(SubtitleIds.OFF);
      }
      this.videoState.selectedSubtitleId = id;
      this.externalSubtitleText = this.pickExternalText();
      this.refreshPgsOverlay();
    }).catch((err: Error) => {
      if (!this.disposed && seq === this.subtitleSelectSeq) {
        this.showSubtitleNotice('字幕加载失败');
        Logger.warn('VideoPlayerPage', `字幕后台加载异常 id=${id} ${err.message}`);
      }
    });
  }

  private findSubtitleTrack(id: number): SubtitleTrackInfo | null {
    for (const track of this.videoState.subtitleTracks) {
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

  /** 画面宽高比；mpv 尚未上报时按 16:9 */
  private videoAspectRatio(): number {
    const width: number = this.videoState.videoWidth;
    const height: number = this.videoState.videoHeight;
    if (width > 0 && height > 0) {
      return width / height;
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
    const ratio: number = this.videoAspectRatio();
    if (this.areaWidth <= 0 || this.areaHeight <= 0) {
      return '100%';
    }
    const screenRatio: number = this.areaWidth / this.areaHeight;
    return ratio >= screenRatio ? this.areaWidth : this.areaHeight * ratio;
  }

  private videoBoxHeight(): Length {
    const ratio: number = this.videoAspectRatio();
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

  /** 统一控制：全部走 mpv 单流 */
  private controllerToggle(): void {
    this.mpvEngine?.toggle();
  }

  private controllerSeekTo(positionMs: number): void {
    this.mpvEngine?.seekTo(positionMs);
  }

  private controllerSetSpeed(speed: number): void {
    this.mpvEngine?.setSpeed(speed);
  }

  private controllerSelectTrack(index: number): void {
    this.mpvEngine?.selectAudioTrack(index);
  }

  private showSeekHint(text: string): void {
    this.seekHint = text;
    setTimeout(() => {
      this.seekHint = '';
    }, 900);
  }

  private clampPosition(target: number): number {
    const duration: number = this.effectiveDuration();
    let value: number = target;
    if (value < 0) {
      value = 0;
    }
    if (duration > 0 && value > duration) {
      value = duration;
    }
    return value;
  }

  private beginVerticalGesture(event: GestureEvent): void {
    const half: number = this.areaWidth > 0 ? this.areaWidth / 2 : 0;
    let localX: number = half;
    if (event.fingerList.length > 0) {
      localX = event.fingerList[0].localX;
    }
    // 左半屏调亮度，右半屏调音量（与主流播放器一致）
    this.gestureSide = localX < half ? 'brightness' : 'volume';
    this.gestureStartVolume = this.volumePercent;
    this.gestureStartBrightness = this.brightnessPercent / 100;
  }

  private updateVerticalGesture(event: GestureEvent): void {
    const height: number = this.areaHeight > 0 ? this.areaHeight : 360;
    const span: number = height * GESTURE_VOLUME_SPAN_RATIO;
    if (span <= 0) {
      return;
    }
    // 向上滑（offsetY 为负）增大，向下滑减小；跨过 60% 屏高即 0→100
    const ratio: number = -event.offsetY / span;
    if (this.gestureSide === 'brightness') {
      let level: number = this.gestureStartBrightness + ratio;
      if (level < 0.05) {
        level = 0.05;
      }
      if (level > 1) {
        level = 1;
      }
      this.brightnessPercent = Math.round(level * 100);
      this.applyBrightness(level);
      this.showGestureHint(`亮度 ${this.brightnessPercent}%`);
      return;
    }
    let volume: number = this.gestureStartVolume + ratio * 100;
    if (volume < 0) {
      volume = 0;
    }
    if (volume > 100) {
      volume = 100;
    }
    this.volumePercent = Math.round(volume);
    this.mpvEngine?.setVolumePercent(this.volumePercent);
    this.showGestureHint(`音量 ${this.volumePercent}%`);
  }

  private endVerticalGesture(): void {
    this.gestureSide = '';
    this.clearGestureHintTimer();
    this.gestureHintTimer = setTimeout(() => {
      this.gestureHintTimer = -1;
      this.seekHint = '';
    }, 700);
    this.scheduleHide();
  }

  private showGestureHint(text: string): void {
    this.seekHint = text;
    this.clearGestureHintTimer();
    this.gestureHintTimer = setTimeout(() => {
      this.gestureHintTimer = -1;
      this.seekHint = '';
    }, 700);
  }

  private clearGestureHintTimer(): void {
    if (this.gestureHintTimer !== -1) {
      clearTimeout(this.gestureHintTimer);
      this.gestureHintTimer = -1;
    }
  }

  /** 智慧屏/宽屏使用更大的遥控焦点按钮，便于远距离操作 */
  private isTvLayout(): boolean {
    return deviceInfo.deviceType === 'tv' || this.areaWidth >= 960;
  }

  private toolWidth(): number {
    return this.isTvLayout() ? 104 : TOOL_WIDTH;
  }

  private toolHeight(): number {
    return this.isTvLayout() ? 46 : TOOL_HEIGHT;
  }

  build() {
    NavDestination() {
      Stack({ alignContent: Alignment.Bottom }) {
        // mpv 单流：按原始比例显示，以高度铺满、宽度按宽高比计算，两侧留黑边
        Column() {
          // 外挂 SUP 叠加层与画面共用同一个宽高比容器，百分比坐标直接映射到画面区域
          Stack({ alignContent: Alignment.Center }) {
            if (this.mpvEngine !== null) {
              XComponent({
                type: XComponentType.SURFACE,
                controller: this.mpvEngine.player
              })
                .width('100%')
                .height('100%')
                .onLoad(() => {
                  this.onSurfaceReady();
                })
            }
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
          if (this.engineUnavailable) {
            Column({ space: 10 }) {
              Text('当前设备无法加载视频解码引擎')
                .fontSize(17)
                .fontColor(Color.White)
                .textAlign(TextAlign.Center)
              Text('播放依赖 arm64 原生解码库，X86 模拟器不支持；请在真机上体验播放')
                .fontSize(13)
                .fontColor('#B3FFFFFF')
                .textAlign(TextAlign.Center)
                .maxLines(3)
              Button('返回')
                .type(ButtonType.Capsule)
                .fontColor(Color.White)
                .backgroundColor($r('app.color.brand'))
                .onClick(() => this.stack.pop())
            }
            .padding(28)
            .width('86%')
            .backgroundColor($r('app.color.player_scrim'))
            .borderRadius(18)
          }
          if (this.seekHint.length > 0) {
            Text(this.seekHint)
              .fontSize(15)
              .fontColor(Color.White)
              .padding({ left: 16, right: 16, top: 8, bottom: 8 })
              .backgroundColor($r('app.color.player_scrim'))
              .borderRadius(16)
          }
          // 快进/切轨/拖动进度时的等待反馈：不仅首帧加载，缓冲与 seek 中也会显示
          if (!this.engineUnavailable && (this.videoState.loading || this.showBufferingOverlay)) {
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
                .fontColor(Color.White)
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
          .padding({
            left: 24,
            right: 24,
            bottom: this.controlsVisible ? 118 + Math.max(0, this.bottomInsetVp) : 40
          })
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
          if (this.param.hideToolbar !== true) {
            this.bottomBar()
          }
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
        if (this.fullscreen) {
          this.refreshStatusBarInset();
        }
      })
      .onKeyEvent((event: KeyEvent) => {
        if (event.type !== KeyType.Down) {
          return;
        }
        const code: number = event.keyCode;
        if (code === KeyCode.KEYCODE_SPACE || code === KeyCode.KEYCODE_MEDIA_PLAY_PAUSE ||
          code === KeyCode.KEYCODE_ENTER || code === KeyCode.KEYCODE_DPAD_CENTER) {
          this.controllerToggle();
          this.setControlsVisible(true);
          this.scheduleHide();
          return;
        }
        if (!this.controlsVisible && (code === KeyCode.KEYCODE_DPAD_UP ||
          code === KeyCode.KEYCODE_DPAD_DOWN)) {
          // 遥控器上下键先唤出工具栏，之后交给按钮走焦
          this.setControlsVisible(true);
          this.scheduleHide();
          return;
        }
        if (code === KeyCode.KEYCODE_DPAD_LEFT) {
          this.seekBy(-SEEK_STEP_MS);
          this.setControlsVisible(true);
          this.scheduleHide();
          return;
        }
        if (code === KeyCode.KEYCODE_DPAD_RIGHT) {
          this.seekBy(SEEK_STEP_MS);
          this.setControlsVisible(true);
          this.scheduleHide();
        }
      })
      .gesture(
        GestureGroup(GestureMode.Exclusive,
          PanGesture({ direction: PanDirection.Horizontal })
            .onActionStart(() => {
              this.dragging = true;
              this.dragValue = this.videoState.positionMs;
            })
            .onActionUpdate((event: GestureEvent) => {
              if (this.effectiveDuration() <= 0) {
                return;
              }
              const target: number = this.clampPosition(
                this.dragValue + event.offsetX * GESTURE_SEEK_MS_PER_VP);
              this.seekHint = `${Fmt.duration(target)} / ${Fmt.duration(this.effectiveDuration())}`;
            })
            .onActionEnd((event: GestureEvent) => {
              this.dragging = false;
              if (this.effectiveDuration() > 0) {
                const target: number = this.clampPosition(
                  this.dragValue + event.offsetX * GESTURE_SEEK_MS_PER_VP);
                this.controllerSeekTo(target);
              }
              this.seekHint = '';
              this.scheduleHide();
            }),
          PanGesture({ direction: PanDirection.Vertical })
            .onActionStart((event: GestureEvent) => {
              this.beginVerticalGesture(event);
            })
            .onActionUpdate((event: GestureEvent) => {
              this.updateVerticalGesture(event);
            })
            .onActionEnd(() => {
              this.endVerticalGesture();
            })
        )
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

      Text(this.currentName.length > 0 ? this.currentName : this.param.name)
        .fontSize(15)
        .fontColor(Color.White)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
      .width('100%')
      .padding({
        left: 12,
        right: 12,
        top: this.fullscreen ? this.statusBarInsetVp : 8,
        bottom: 2
      })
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
          .width(this.toolWidth())
          .height(this.toolHeight())
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor('#33FFFFFF')
          .onClick(() => this.seekBy(-SEEK_STEP_MS))
          .accessibilityText('快退 10 秒')

        Button(this.videoState.playing ? '暂停' : '播放')
          .type(ButtonType.Normal)
          .borderRadius(8)
          .width(this.toolWidth())
          .height(this.toolHeight())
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
          .width(this.toolWidth())
          .height(this.toolHeight())
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor('#33FFFFFF')
          .onClick(() => this.seekBy(SEEK_STEP_MS))
          .accessibilityText('快进 10 秒')

        Button(this.speedLabel)
          .type(ButtonType.Normal)
          .borderRadius(8)
          .width(this.toolWidth())
          .height(this.toolHeight())
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor('#33FFFFFF')
          .onClick(() => this.toggleToolMenu('speed'))
          .bindPopup(this.activeMenu === 'speed', {
            builder: this.toolMenuPopup,
            placement: Placement.Top,
            systemMaterial: MaterialCompat.immersive({ materialColor: '#801B1715' }),
            enableArrow: false,
            autoCancel: true,
            radius: 14,
            shadow: { radius: 24, color: '#66000000', offsetX: 0, offsetY: 8 },
            onStateChange: (event: VideoPopupStateEvent) => {
              if (!event.isVisible && this.activeMenu === 'speed') {
                this.activeMenu = 'none';
                this.scheduleHide();
              }
            }
          })

        Button('音轨')
          .type(ButtonType.Normal)
          .borderRadius(8)
          .width(this.toolWidth())
          .height(this.toolHeight())
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor('#33FFFFFF')
          .onClick(() => this.toggleToolMenu('audio'))
          .bindPopup(this.activeMenu === 'audio', {
            builder: this.toolMenuPopup,
            placement: Placement.Top,
            systemMaterial: MaterialCompat.immersive({ materialColor: '#801B1715' }),
            enableArrow: false,
            autoCancel: true,
            radius: 14,
            shadow: { radius: 24, color: '#66000000', offsetX: 0, offsetY: 8 },
            onStateChange: (event: VideoPopupStateEvent) => {
              if (!event.isVisible && this.activeMenu === 'audio') {
                this.activeMenu = 'none';
                this.scheduleHide();
              }
            }
          })

        Button('字幕')
          .type(ButtonType.Normal)
          .borderRadius(8)
          .width(this.toolWidth())
          .height(this.toolHeight())
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor('#33FFFFFF')
          .onClick(() => this.toggleToolMenu('subtitle'))
          .bindPopup(this.activeMenu === 'subtitle', {
            builder: this.toolMenuPopup,
            placement: Placement.Top,
            systemMaterial: MaterialCompat.immersive({ materialColor: '#801B1715' }),
            enableArrow: false,
            autoCancel: true,
            radius: 14,
            shadow: { radius: 24, color: '#66000000', offsetX: 0, offsetY: 8 },
            onStateChange: (event: VideoPopupStateEvent) => {
              if (!event.isVisible && this.activeMenu === 'subtitle') {
                this.activeMenu = 'none';
                this.scheduleHide();
              }
            }
          })

        Button('列表')
          .type(ButtonType.Normal)
          .borderRadius(8)
          .width(this.toolWidth())
          .height(this.toolHeight())
          .fontSize(13)
          .fontColor(Color.White)
          .backgroundColor('#33FFFFFF')
          .onClick(() => this.toggleToolMenu('video'))
          .bindPopup(this.activeMenu === 'video', {
            builder: this.toolMenuPopup,
            placement: Placement.Top,
            systemMaterial: MaterialCompat.immersive({ materialColor: '#801B1715' }),
            enableArrow: false,
            autoCancel: true,
            radius: 14,
            shadow: { radius: 24, color: '#66000000', offsetX: 0, offsetY: 8 },
            onStateChange: (event: VideoPopupStateEvent) => {
              if (!event.isVisible && this.activeMenu === 'video') {
                this.activeMenu = 'none';
                this.scheduleHide();
              }
            }
          })
          .accessibilityText(`播放列表 ${this.videoIndex + 1}/${this.videoEntries.length}`)
      }
      .width('100%')
      .justifyContent(FlexAlign.SpaceEvenly)
    }
    .width('96%')
    .constraintSize({ maxWidth: 1180 })
    .padding({ left: 16, right: 16, top: 10, bottom: 12 })
    // 液态玻璃：背景实时模糊 + 轻微增亮/饱和 + 半透明白色玻璃底
    .backgroundEffect({
      radius: 32,
      saturation: 1.35,
      brightness: 1.08,
      color: '#26FFFFFF',
      adaptiveColor: AdaptiveColor.AVERAGE
    })
    .borderRadius(22)
    .border({ width: 1, color: '#33FFFFFF' })
    .shadow({ radius: 22, color: '#59000000', offsetX: 0, offsetY: 6 })
    .margin({ bottom: Math.max(12, this.bottomInsetVp) })
  }

  private toggleToolMenu(menu: string): void {
    if (this.activeMenu === menu) {
      this.activeMenu = 'none';
      this.scheduleHide();
      return;
    }
    this.activeMenu = menu;
    this.clearHideTimer();
    // List 首次布局完成后再定位，避免弹出时从顶部开始
    setTimeout(() => {
      this.scrollToolMenuToSelected(menu);
    }, 80);
    setTimeout(() => {
      this.scrollToolMenuToSelected(menu);
    }, 240);
  }

  private closeToolMenu(): void {
    this.activeMenu = 'none';
    this.scheduleHide();
  }

  private scrollToolMenuToSelected(menu: string): void {
    try {
      if (menu === 'video') {
        this.videoMenuScroller.scrollToIndex(this.videoIndex, false, ScrollAlign.CENTER);
      } else if (menu === 'audio') {
        this.audioMenuScroller.scrollToIndex(this.audioSelectedIndex(), false, ScrollAlign.CENTER);
      } else if (menu === 'subtitle') {
        this.subtitleMenuScroller.scrollToIndex(this.subtitleSelectedIndex(), false, ScrollAlign.CENTER);
      } else if (menu === 'speed') {
        this.speedMenuScroller.scrollToIndex(this.speedSelectedIndex(), false, ScrollAlign.CENTER);
      }
    } catch (err) {
      Logger.debug('VideoPlayerPage', '菜单定位失败');
    }
  }

  private audioSelectedIndex(): number {
    for (let i = 0; i < this.videoState.audioTracks.length; i++) {
      if (this.videoState.audioTracks[i].index === this.videoState.selectedAudioId) {
        return i;
      }
    }
    return 0;
  }

  private subtitleSelectedIndex(): number {
    if (this.videoState.selectedSubtitleId === SubtitleIds.OFF) {
      return 0;
    }
    for (let i = 0; i < this.videoState.subtitleTracks.length; i++) {
      if (this.videoState.subtitleTracks[i].id === this.videoState.selectedSubtitleId) {
        return i + 1;
      }
    }
    return 0;
  }

  private speedSelectedIndex(): number {
    for (let i = 0; i < PlaybackSpeeds.LIST.length; i++) {
      if (PlaybackSpeeds.LIST[i] === this.videoState.speed) {
        return i;
      }
    }
    return 0;
  }

  private menuHeight(count: number): number {
    const visible: number = count < 1 ? 1 : (count > 7 ? 7 : count);
    return visible * 44 + 10;
  }

  @Builder
  toolMenuPopup() {
    Column() {
      if (this.activeMenu === 'video') {
        this.videoMenuContent()
      } else if (this.activeMenu === 'audio') {
        this.audioMenuContent()
      } else if (this.activeMenu === 'speed') {
        this.speedMenuContent()
      } else {
        this.subtitleMenuContent()
      }
    }
    .width(300)
    .padding(6)
  }

  @Builder
  menuRow($$: VideoToolMenuRow) {
    Row() {
      Text($$.label)
        .fontSize(14)
        .fontColor($$.selected ? Color.White : '#F2FFFFFF')
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1)
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 10, bottom: 10 })
    .backgroundColor($$.selected ? $r('app.color.brand') : Color.Transparent)
    .borderRadius(8)
    .opacity($$.enabled ? 1 : 0.4)
    .onClick(() => {
      if ($$.enabled) {
        $$.onTap();
      }
    })
  }

  @Builder
  videoMenuContent() {
    List({ space: 2, scroller: this.videoMenuScroller }) {
      ForEach(this.videoEntries, (entry: FileEntry, index: number) => {
        ListItem() {
          this.menuRow({
            label: entry.name,
            selected: index === this.videoIndex,
            enabled: true,
            onTap: () => {
              this.closeToolMenu();
              this.selectVideo(index);
            }
          })
        }
      }, (entry: FileEntry, index: number) => `v${entry.path}`)
    }
    .width('100%')
    .height(this.menuHeight(this.videoEntries.length))
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.None)
    .contentStartOffset(2)
    .contentEndOffset(8)
  }

  @Builder
  audioMenuContent() {
    if (this.videoState.audioTracks.length === 0) {
      this.menuRow({
        label: '没有可切换的音轨',
        selected: false,
        enabled: false,
        onTap: () => {
        }
      })
    } else {
      List({ space: 2, scroller: this.audioMenuScroller }) {
        ForEach(this.videoState.audioTracks, (track: TrackOption) => {
          ListItem() {
            this.menuRow({
              label: track.label,
              selected: track.index === this.videoState.selectedAudioId,
              enabled: true,
              onTap: () => {
                this.closeToolMenu();
                this.controllerSelectTrack(track.index);
              }
            })
          }
        }, (track: TrackOption) => `a${track.index}`)
      }
      .width('100%')
      .height(this.menuHeight(this.videoState.audioTracks.length))
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.None)
    }
  }

  @Builder
  speedMenuContent() {
    List({ space: 2, scroller: this.speedMenuScroller }) {
      ForEach(PlaybackSpeeds.LIST, (speed: number) => {
        ListItem() {
          this.menuRow({
            label: PlaybackSpeeds.label(speed),
            selected: speed === this.videoState.speed,
            enabled: true,
            onTap: () => {
              this.closeToolMenu();
              this.controllerSetSpeed(speed);
            }
          })
        }
      }, (speed: number) => `sp${speed}`)
    }
    .width('100%')
    .height(this.menuHeight(PlaybackSpeeds.LIST.length))
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.None)
    .contentStartOffset(2)
    .contentEndOffset(8)
  }

  @Builder
  subtitleMenuContent() {
    List({ space: 2, scroller: this.subtitleMenuScroller }) {
      ListItem() {
        this.menuRow({
          label: '关闭字幕',
          selected: this.videoState.selectedSubtitleId === SubtitleIds.OFF,
          enabled: true,
          onTap: () => {
            this.closeToolMenu();
            this.handleSubtitleSelect(SubtitleIds.OFF);
          }
        })
      }
      ForEach(this.videoState.subtitleTracks, (track: SubtitleTrackInfo) => {
        ListItem() {
          this.menuRow({
            label: track.label,
            selected: track.id === this.videoState.selectedSubtitleId,
            enabled: track.supported,
            onTap: () => {
              this.closeToolMenu();
              this.handleSubtitleSelect(track.id);
            }
          })
        }
      }, (track: SubtitleTrackInfo) => `s${track.id}`)
      ListItem() {
        this.menuRow({
          label: '选择本地字幕…',
          selected: false,
          enabled: true,
          onTap: () => {
            this.closeToolMenu();
            this.pickSubtitleFile();
          }
        })
      }
    }
    .width('100%')
    .height(this.menuHeight(this.videoState.subtitleTracks.length + 2))
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.None)
    .contentStartOffset(2)
    .contentEndOffset(8)
  }

}
