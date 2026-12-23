import {
  AudioTrack,
  Media,
  MpvLogLevel,
  Player,
  PlayerConfig,
  PlayerLog,
  SubtitleTrack
} from '@mpv-ohos/mpv-arkts';
import { FsErrorText, PlayableMedia } from '../data/fs/FileSystemClient';
import {
  MediaDefaults,
  SubtitleIds,
  SubtitleKind,
  SubtitleOrigin,
  SubtitleTrackInfo,
  TrackOption,
  VideoState
} from './MediaTypes';
import { Logger } from '../utils/Logger';
import { util } from '@kit.ArkTS';

type MpvListener = (state: VideoState) => void;

/**
 * mpv 播放引擎（libmpv + FFmpeg + libass）。
 *
 * 与 IjkVideoEngine 保持同一套对外接口，页面侧只需替换引擎实例：
 *  - 视频：vo=gpu / gpu-context=ohos（XComponent SURFACE 直接绑定 wid）
 *  - 音频：mpv aid，天然支持 TrueHD/AC3 等任意音轨切换
 *  - 字幕：mpv sid + libass，内嵌文本与 PGS 图形字幕都由 mpv 渲染
 *  - 倍速：mpv speed（默认音调补偿）
 *
 * 外挂字幕仍由页面的 SubtitleManager 叠加层负责（文本 / SUP），
 * 本引擎只处理容器内嵌轨：选中外挂字幕时页面会把 sid 置为 no。
 */
export class MpvVideoEngine {
  /** 交给 XComponent 作为 controller，mpv 在 onSurfaceCreated 里绑定 surface */
  readonly player: Player;

  static readonly AUTO_SUBTITLE: number = -100;

  /** 0 未探测 / 1 可用 / 2 不可用 */
  private static supportState: number = 0;

  private state: VideoState = MediaDefaults.videoState('');
  private listener: MpvListener = () => {
  };
  /** 自然播放到结尾（用于播放列表自动切换） */
  private onEnd: () => void = () => {
  };
  private positionTimer: number = -1;
  private loadTimer: number = -1;
  private noticeTimer: number = -1;
  private speed: number = 1;
  private loaded: boolean = false;
  private opened: boolean = false;
  private released: boolean = false;
  /** 待应用的初始字幕选择；AUTO_SUBTITLE 表示交给 mpv 自动选择 */
  private pendingSubtitleId: number = MpvVideoEngine.AUTO_SUBTITLE;
  private pendingSource: PlayableMedia | null = null;
  private pendingStartMs: number = 0;
  private pendingDirectUrl: string = '';
  private pendingHeaders: Map<string, string> | null = null;
  private surfaceWaitTimer: number = -1;
  private surfaceWaiting: boolean = false;

  constructor() {
    this.player = new Player(new PlayerConfig({
      vo: 'gpu',
      gpuContext: 'ohos',
      hwdec: false,
      osc: false,
      osd: false,
      logLevel: MpvLogLevel.Info
    }));
    // 硬件解码交给 mpv 自动判定：真机命中 ohcodec，模拟器/不支持时自动回退软解
    this.player.native.command(['set', 'hwdec', 'auto-safe']);
    // 模块默认 demuxer 缓存高达 1.5GB，4K remux 会直接打爆低内存设备
    this.player.native.command(['set', 'demuxer-max-bytes', '134217728']);
    this.player.native.command(['set', 'demuxer-max-back-bytes', '67108864']);
    this.bindStreams();
  }

  /**
   * 当前设备能否加载 mpv 原生库。
   * 依赖包只带了 arm64-v8a 的 mpv_wrapper/ffprobe，x86_64 模拟器上 dlopen 会失败，
   * 此时构造 Player 会抛 TypeError；页面必须先探测，避免整个播放页崩溃。
   */
  static isSupported(): boolean {
    if (MpvVideoEngine.supportState === 0) {
      MpvVideoEngine.supportState = MpvVideoEngine.probe() ? 1 : 2;
    }
    return MpvVideoEngine.supportState === 1;
  }

  private static probe(): boolean {
    try {
      const probePlayer: Player = new Player(new PlayerConfig({
        vo: 'gpu',
        gpuContext: 'ohos',
        hwdec: false,
        osc: false,
        osd: false,
        logLevel: MpvLogLevel.Warn
      }));
      probePlayer.destroy();
      return true;
    } catch (err) {
      const message: string = err instanceof Error ? err.message : `${err}`;
      Logger.warn('MpvVideoEngine', `mpv 原生库不可用，播放页降级为提示：${message}`);
      return false;
    }
  }

  onChange(listener: MpvListener): void {
    this.listener = listener;
  }

  bindEnd(onEnd: () => void): void {
    this.onEnd = onEnd;
  }

  isActive(): boolean {
    return this.opened && !this.released;
  }

  private bindStreams(): void {
    this.player.stream.playing.listen((value: boolean) => {
      this.state.playing = value;
      if (value) {
        this.markLoaded();
      }
      this.emit();
    });
    this.player.stream.buffering.listen((value: boolean) => {
      this.state.buffering = value;
      this.emit();
    });
    this.player.stream.duration.listen((value: number) => {
      if (value > 0) {
        this.state.durationMs = value * 1000;
        this.markLoaded();
        this.emit();
      }
    });
    this.player.stream.tracks.listen(() => {
      this.rebuildTracks();
      this.emit();
    });
    this.player.stream.track.listen(() => {
      this.rebuildTracks();
      this.emit();
    });
    this.player.stream.speed.listen((value: number) => {
      this.state.speed = value;
      this.emit();
    });
    this.player.stream.eof.listen((value: boolean) => {
      if (value) {
        this.state.playing = false;
        this.state.buffering = false;
        this.state.positionMs = this.state.durationMs;
        this.emit();
        this.onEnd();
      }
    });
    this.player.stream.videoParams.listen(() => {
      this.refreshVideoParams();
      this.emit();
    });
    this.player.stream.error.listen((message: string) => {
      this.handleMpvError(message);
    });
    // 把 mpv 内部日志转到 hilog，便于真机定位“起播无反应”
    this.player.stream.log.listen((entry: PlayerLog) => {
      Logger.info('MpvVideoEngine', `[${entry.prefix}] ${entry.text}`);
    });
  }

  private markLoaded(): void {
    this.loaded = true;
    this.state.loading = false;
    if (this.loadTimer !== -1) {
      clearTimeout(this.loadTimer);
      this.loadTimer = -1;
    }
  }

  open(source: PlayableMedia, title: string, startMs: number, initialSubtitleId: number,
    directUrl: string = '', httpHeaders: Map<string, string> | null = null): void {
    if (this.released || this.pendingSource !== null) {
      return;
    }
    // 支持播放列表切歌：同一个 mpv 实例直接 open 新文件
    if (this.loadTimer !== -1) {
      clearTimeout(this.loadTimer);
      this.loadTimer = -1;
    }
    this.opened = false;
    this.loaded = false;
    this.pendingSource = source;
    this.pendingStartMs = startMs > 0 ? startMs : 0;
    this.pendingDirectUrl = directUrl;
    this.pendingHeaders = httpHeaders;
    this.pendingSubtitleId = initialSubtitleId;
    this.state = MediaDefaults.videoState(title);
    this.state.speed = this.speed;
    this.emit();
    this.tryStart();
  }

  /** 等 XComponent surface 真正就绪后再让 mpv 起播，避免 wid 为空导致永远黑屏转圈 */
  private tryStart(): void {
    if (this.opened || this.released || this.pendingSource === null) {
      return;
    }
    const surfaceId: string = this.player.getXComponentSurfaceId();
    if (surfaceId.length === 0) {
      if (!this.surfaceWaiting) {
        this.surfaceWaiting = true;
        Logger.warn('MpvVideoEngine', 'surface 尚未就绪，等待后起播');
      }
      if (this.surfaceWaitTimer === -1) {
        this.surfaceWaitTimer = setInterval(() => {
          this.tryStart();
        }, 100);
      }
      return;
    }
    this.surfaceWaiting = false;
    this.clearSurfaceWaitTimer();
    const source: PlayableMedia = this.pendingSource;
    const startMs: number = this.pendingStartMs;
    const directUrl: string = this.pendingDirectUrl;
    const headers: Map<string, string> | null = this.pendingHeaders;
    this.pendingSource = null;
    this.pendingDirectUrl = '';
    this.pendingHeaders = null;
    const uri: string = directUrl.length > 0 ? directUrl :
      (source.url.length > 0 ? source.url : source.path);
    if (uri.length === 0) {
      this.state.error = FsErrorText.DECODE;
      this.state.loading = false;
      this.emit();
      return;
    }
    this.opened = true;
    // 幂等兜底：surface 创建时 Player.onSurfaceCreated 已经设过 wid，这里再确认一次
    this.player.native.attachSurface(surfaceId);
    this.emit();
    // 起播后 20s 仍没有时长/画面/播放事件，才判定为加载失败
    this.loadTimer = setTimeout(() => {
      this.loadTimer = -1;
      if (!this.loaded && !this.released) {
        this.state.error = FsErrorText.DECODE;
        this.state.loading = false;
        this.state.playing = false;
        this.emit();
      }
    }, 20000);
    try {
      if (headers !== null && headers.size > 0) {
        this.player.native.command(['set', 'http-header-fields', MpvVideoEngine.headerList(headers)]);
      }
      const media: Media = startMs > 0 ? new Media(uri, { start: startMs / 1000 }) : new Media(uri);
      Logger.info('MpvVideoEngine', `surface=${surfaceId} 启动 ${uri} @${startMs}ms`);
      this.player.open(media);
      this.startPositionTimer();
    } catch (err) {
      Logger.error('MpvVideoEngine', '启动失败', err as Error);
      this.state.error = FsErrorText.DECODE;
      this.state.loading = false;
      this.emit();
    }
  }

  private clearSurfaceWaitTimer(): void {
    if (this.surfaceWaitTimer !== -1) {
      clearInterval(this.surfaceWaitTimer);
      this.surfaceWaitTimer = -1;
    }
  }

  private startPositionTimer(): void {
    this.clearPositionTimer();
    this.positionTimer = setInterval(() => {
      this.poll();
    }, 500);
  }

  private clearPositionTimer(): void {
    if (this.positionTimer !== -1) {
      clearInterval(this.positionTimer);
      this.positionTimer = -1;
    }
  }

  private poll(): void {
    if (this.released) {
      return;
    }
    const position: number = this.player.state.position;
    if (position >= 0) {
      this.state.positionMs = position * 1000;
    }
    const duration: number = this.player.state.duration;
    if (duration > 0) {
      this.state.durationMs = duration * 1000;
      if (!this.loaded) {
        this.markLoaded();
      }
    }
    this.state.playing = this.player.state.playing;
    this.state.buffering = this.player.state.buffering;
    this.refreshVideoParams();
    this.emit();
  }

  private refreshVideoParams(): void {
    const width: number = this.player.state.videoParams.w;
    const height: number = this.player.state.videoParams.h;
    if (width > 0 && height > 0) {
      this.state.videoWidth = width;
      this.state.videoHeight = height;
      if (!this.loaded) {
        this.markLoaded();
      }
    }
  }

  /** 把 mpv 的容器内嵌轨换算成页面统一的音轨/字幕轨模型 */
  private rebuildTracks(): void {
    const audioTracks: TrackOption[] = [];
    for (const track of this.player.state.tracks.audio) {
      const index: number = MpvVideoEngine.trackId(track.id);
      if (index < 0) {
        continue;
      }
      audioTracks.push({
        index: index,
        label: MpvVideoEngine.audioLabel(track.id, track.lang, track.title, track.codec),
        isSubtitle: false,
        codec: track.codec,
        supported: true
      });
    }
    const subtitleTracks: SubtitleTrackInfo[] = [];
    for (const track of this.player.state.tracks.subs) {
      const id: number = MpvVideoEngine.trackId(track.id);
      if (id < 0) {
        continue;
      }
      subtitleTracks.push({
        id: id,
        label: MpvVideoEngine.subtitleLabel(track.lang, track.title, track.codec),
        codec: track.codec,
        kind: MpvVideoEngine.isBitmapCodec(track.codec) ? SubtitleKind.BITMAP : SubtitleKind.TEXT,
        origin: SubtitleOrigin.EMBEDDED,
        supported: true
      });
    }
    this.state.audioTracks = audioTracks;
    this.state.subtitleTracks = subtitleTracks;
    const audioId: number = MpvVideoEngine.trackId(this.player.state.track.audio.id);
    this.state.selectedAudioId = audioId;
    const subtitleId: number = MpvVideoEngine.trackId(this.player.state.track.subs.id);
    this.state.selectedSubtitleId = subtitleId >= 0 ? subtitleId : SubtitleIds.OFF;
    if (audioTracks.length > 0 || subtitleTracks.length > 0) {
      this.markLoaded();
    }
    this.applyPendingSubtitle();
  }

  private applyPendingSubtitle(): void {
    if (this.pendingSubtitleId === MpvVideoEngine.AUTO_SUBTITLE) {
      return;
    }
    const target: number = this.pendingSubtitleId;
    this.pendingSubtitleId = MpvVideoEngine.AUTO_SUBTITLE;
    this.applySubtitleNow(target);
  }

  private applySubtitleNow(id: number): void {
    if (id === SubtitleIds.OFF || id < SubtitleIds.OFF) {
      this.player.disableSubtitleTrack();
    } else {
      this.player.setSubtitleTrack(new SubtitleTrack(id));
    }
  }

  private handleMpvError(message: string): void {
    Logger.warn('MpvVideoEngine', message);
    const lower: string = message.toLowerCase();
    const fatal: boolean = lower.includes('failed to open') || lower.includes('cannot open') ||
      lower.includes('no such file') || lower.includes('unrecognized file format');
    if (fatal && !this.loaded) {
      this.state.error = FsErrorText.DECODE;
      this.state.loading = false;
      this.state.playing = false;
      this.emit();
      return;
    }
    // 非致命错误（如硬件解码探测失败后回退软解）只提示，不打断播放
    if (this.loaded) {
      this.showNotice('播放异常，正在尝试恢复');
    }
  }

  private showNotice(text: string): void {
    this.state.notice = text;
    this.emit();
    if (this.noticeTimer !== -1) {
      clearTimeout(this.noticeTimer);
    }
    this.noticeTimer = setTimeout(() => {
      this.noticeTimer = -1;
      this.state.notice = '';
      this.emit();
    }, 5000);
  }

  toggle(): void {
    if (this.released) {
      return;
    }
    this.player.playOrPause();
    this.state.playing = !this.state.playing;
    this.emit();
  }

  seekTo(positionMs: number): void {
    if (this.released) {
      return;
    }
    let target: number = positionMs;
    if (target < 0) {
      target = 0;
    }
    if (this.state.durationMs > 0 && target > this.state.durationMs) {
      target = this.state.durationMs;
    }
    this.state.positionMs = target;
    this.state.buffering = true;
    this.emit();
    try {
      this.player.seek(target / 1000);
    } catch (err) {
      this.state.buffering = false;
      this.emit();
      Logger.warn('MpvVideoEngine', 'seek 失败');
    }
  }

  /** 音量（0-100），用于右半屏上下滑手势 */
  volumePercent(): number {
    const value: number = this.player.state.volume;
    if (!Number.isFinite(value)) {
      return 100;
    }
    return value < 0 ? 0 : (value > 100 ? 100 : value);
  }

  setVolumePercent(percent: number): void {
    if (this.released) {
      return;
    }
    let value: number = percent;
    if (!Number.isFinite(value)) {
      return;
    }
    value = value < 0 ? 0 : (value > 100 ? 100 : value);
    this.player.setVolume(value);
  }

  setSpeed(speed: number): void {
    this.speed = speed;
    this.state.speed = speed;
    if (!this.released) {
      this.player.setSpeed(speed);
    }
    this.emit();
  }

  selectAudioTrack(index: number): void {
    if (this.released) {
      return;
    }
    this.player.setAudioTrack(new AudioTrack(index));
    this.state.selectedAudioId = index;
    this.emit();
  }

  currentSubtitleId(): number {
    return this.state.selectedSubtitleId;
  }

  /**
   * 统一字幕选择入口（仅容器内嵌轨，id >= 0；OFF 关闭）。
   * 外挂字幕由页面通过 SubtitleManager 叠加层处理，页面会传入 OFF。
   */
  setSubtitleSelection(id: number): void {
    const target: number = id < SubtitleIds.OFF ? SubtitleIds.OFF : id;
    this.pendingSubtitleId = target;
    if (this.loaded && !this.released) {
      this.pendingSubtitleId = MpvVideoEngine.AUTO_SUBTITLE;
      this.applySubtitleNow(target);
    }
    this.state.selectedSubtitleId = target;
    this.emit();
  }

  durationMs(): number {
    return this.state.durationMs;
  }

  positionMs(): number {
    return this.state.positionMs;
  }

  private emit(): void {
    this.listener(this.snapshot());
  }

  private snapshot(): VideoState {
    return {
      loading: this.state.loading,
      title: this.state.title,
      playing: this.state.playing,
      buffering: this.state.buffering,
      durationMs: this.state.durationMs,
      positionMs: this.state.positionMs,
      speed: this.state.speed,
      videoWidth: this.state.videoWidth,
      videoHeight: this.state.videoHeight,
      audioTracks: this.state.audioTracks,
      subtitleTracks: this.state.subtitleTracks,
      selectedAudioId: this.state.selectedAudioId,
      selectedSubtitleId: this.state.selectedSubtitleId,
      subtitleText: '',
      subtitlePreparing: false,
      notice: this.state.notice,
      ffmpegAudioActive: false,
      needsIjk: false,
      error: this.state.error
    };
  }

  release(): void {
    if (this.released) {
      return;
    }
    this.released = true;
    this.clearPositionTimer();
    this.clearSurfaceWaitTimer();
    if (this.loadTimer !== -1) {
      clearTimeout(this.loadTimer);
      this.loadTimer = -1;
    }
    if (this.noticeTimer !== -1) {
      clearTimeout(this.noticeTimer);
      this.noticeTimer = -1;
    }
    try {
      this.player.stream.destroy();
    } catch (err) {
      Logger.warn('MpvVideoEngine', '释放事件流失败');
    }
    try {
      this.player.destroy();
    } catch (err) {
      Logger.warn('MpvVideoEngine', '释放播放器失败');
    }
  }

  static basicAuthHeaders(username: string, password: string): Map<string, string> {
    const headers: Map<string, string> = new Map<string, string>();
    if (username.length === 0 && password.length === 0) {
      return headers;
    }
    const encoder: util.TextEncoder = new util.TextEncoder('utf-8');
    const bytes: Uint8Array = encoder.encodeInto(`${username}:${password}`);
    const helper: util.Base64Helper = new util.Base64Helper();
    headers.set('Authorization', `Basic ${helper.encodeToStringSync(bytes)}`);
    return headers;
  }

  private static headerList(headers: Map<string, string>): string {
    let out: string = '';
    headers.forEach((value: string, name: string) => {
      const item: string = `${name}: ${value}`;
      out = out.length === 0 ? item : `${out},${item}`;
    });
    return out;
  }

  private static trackId(id: string): number {
    if (id.length === 0) {
      return -1;
    }
    const value: number = Number(id);
    return Number.isFinite(value) ? value : -1;
  }

  private static isBitmapCodec(codec: string): boolean {
    const lower: string = codec.toLowerCase();
    return lower.includes('pgs') || lower.includes('dvd_subtitle') ||
      lower.includes('dvb_subtitle') || lower.includes('xsub');
  }

  private static audioLabel(index: string, lang: string, title: string, codec: string): string {
    const parts: string[] = [];
    if (lang.length > 0) {
      parts.push(lang);
    }
    if (title.length > 0) {
      parts.push(title);
    }
    if (codec.length > 0) {
      parts.push(codec);
    }
    if (parts.length === 0) {
      return `音轨 ${index}`;
    }
    return parts.join(' ');
  }

  private static subtitleLabel(lang: string, title: string, codec: string): string {
    const parts: string[] = [];
    if (lang.length > 0) {
      parts.push(lang);
    }
    if (title.length > 0) {
      parts.push(title);
    }
    if (codec.length > 0) {
      parts.push(codec);
    }
    return parts.length > 0 ? parts.join(' ') : '字幕';
  }
}
