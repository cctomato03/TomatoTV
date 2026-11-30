import {
  IjkMediaPlayer,
  VideoCodecMode,
  OnPreparedListener,
  OnCompletionListener,
  OnBufferingUpdateListener,
  OnErrorListener,
  OnSeekCompleteListener,
  OnInfoListener,
  OnVideoSizeChangedListener,
  OnTimedTextListener
} from '@ohos/ijkplayer';
import { configureHdrWindow } from 'libffprobe.so';
import { FsErrorText, PlayableMedia } from '../data/fs/FileSystemClient';
import { MediaDefaults, SubtitleIds, SubtitleKind, SubtitleTrackInfo, TrackOption, VideoState } from './MediaTypes';
import { Logger } from '../utils/Logger';

type IjkListener = (state: VideoState) => void;

const INFO_BUFFERING_START: number = 701;
const INFO_BUFFERING_END: number = 702;

/**
 * ijkplayer（FFmpeg）播放引擎：音视频单流解码，天然同步，也不重复占用网络。
 * 需要带 libraryname: 'ijkplayer_napi' 的 XComponent 提供 native context。
 *
 * 字幕统一模型（与 SubtitleManager 配合）：
 *  - 引擎只负责"内嵌文本轨"的 selectTrack 与 timedText 回调渲染；
 *  - 外挂字幕（文本/PGS）与内嵌 PGS 由页面通过 SubtitleManager 渲染，
 *    引擎这里只记录统一的 selectedSubtitleId 并在切换时清理内嵌轨状态。
 */
export class IjkVideoEngine {
  private player: IjkMediaPlayer | null = null;
  private state: VideoState = MediaDefaults.videoState('');
  private listener: IjkListener = () => {
  };
  private context: object | undefined = undefined;
  private readonly id: string;
  private source: PlayableMedia | null = null;
  private startMs: number = 0;
  private surfaceId: string = '';
  private hdrType: number = 0;
  /** 非 HDR 但码率/分辨率很高时也优先硬解（4K REMUX 软解跟不上） */
  private preferHardware: boolean = false;
  private hdrFallbackTried: boolean = false;
  private hardwareFallbackTried: boolean = false;
  /** 当前播放器是否运行在 Surface 硬解模式 */
  private surfaceMode: boolean = false;
  /** 硬解已经真正出过画面：此后任何错误都不再降级 */
  private hardwareVerified: boolean = false;
  private errorCount: number = 0;
  private prepared: boolean = false;
  private openedAt: number = 0;
  private speed: number = 1;
  private positionTimer: number = -1;
  private seekResumeTimer: number = -1;
  private noticeTimer: number = -1;
  private wantPlaying: boolean = true;
  private lastProgressMs: number = 0;
  private lastProgressAt: number = 0;
  private lastRecoverAt: number = 0;
  private stallReloads: number = 0;
  private tracks: TrackOption[] = [];
  /** 内嵌字幕轨（来自 FFmpeg 探测，index 为 FFmpeg 流索引） */
  private subtitleTracks: SubtitleTrackInfo[] = [];
  private selectedAudioId: number = -1;
  /** 当前选中的字幕：-1 关闭；>=0 内嵌流索引；<=-2 外挂（SubtitleIds） */
  private selectedSubtitleId: number = SubtitleIds.OFF;
  private internalSubtitleId: number = -1;

  constructor(id: string = 'tomato_video_ijk') {
    this.id = id;
  }

  onChange(listener: IjkListener): void {
    this.listener = listener;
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
      selectedSubtitleId: this.selectedSubtitleId,
      subtitleText: this.state.subtitleText,
      subtitlePreparing: this.state.subtitlePreparing,
      notice: this.state.notice,
      ffmpegAudioActive: false,
      needsIjk: true,
      error: this.state.error
    };
  }

  isActive(): boolean {
    return this.player !== null;
  }

  open(source: PlayableMedia, title: string, context: object | undefined, startMs: number,
    audioTracks: TrackOption[], selectedAudioId: number, subtitleTracks: SubtitleTrackInfo[] = [],
    surfaceId: string = '', hdrType: number = 0, preferHardware: boolean = false,
    preferredSubtitleId: number = SubtitleIds.OFF): void {
    this.release();
    this.source = source;
    this.context = context;
    this.startMs = startMs > 0 ? startMs : 0;
    this.surfaceId = surfaceId;
    this.hdrType = hdrType;
    this.preferHardware = preferHardware;
    this.tracks = audioTracks.slice();
    this.subtitleTracks = subtitleTracks.slice();
    this.selectedAudioId = selectedAudioId;
    this.selectedSubtitleId = preferredSubtitleId;
    this.internalSubtitleId = -1;
    this.state = MediaDefaults.videoState(title);
    // 倍速在重载/seek 重开后保持；首次打开时字段默认值就是 1
    this.state.speed = this.speed;
    this.state.audioTracks = this.tracks.slice();
    this.state.selectedAudioId = this.selectedAudioId;
    this.state.subtitleTracks = this.subtitleTracks.slice();
    this.state.selectedSubtitleId = preferredSubtitleId;
    this.wantPlaying = true;
    this.emit();
    if (context === undefined) {
      Logger.warn('IjkVideoEngine', '尚未拿到 XComponent context');
      return;
    }
    const url: string = source.url.length > 0 ? source.url : source.path;
    if (url.length === 0) {
      this.state.error = FsErrorText.DECODE;
      this.state.loading = false;
      this.emit();
      return;
    }
    try {
      const player: IjkMediaPlayer = new IjkMediaPlayer(this.id);
      this.player = player;
      this.openedAt = Date.now();
      player.setContext(context, this.id);
      // HDR 必须走 Surface + 硬件解码（BUFFER 会丢失 HDR）；4K 等高码率 SDR 也
      // 优先硬解，否则软解跟不上 REMUX 的码率。硬解在部分设备上会静默卡死，
      // 因此保留 BUFFER 回退（onError 或长时间无进度时触发）。
      const wantSurface: boolean = hdrType > 0 || preferHardware;
      const useSurface: boolean = wantSurface && !this.hardwareFallbackTried && surfaceId.length > 0;
      this.surfaceMode = useSurface;
      player.native_setup(useSurface ? VideoCodecMode.SURFACE : VideoCodecMode.BUFFER);
      if (useSurface) {
        player.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'mediacodec-all-videos', '1');
        player.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'auto-mediacodec', '1');
      }

      const preparedListener: OnPreparedListener = {
        onPrepared: () => {
          this.handlePrepared();
        }
      };
      const completionListener: OnCompletionListener = {
        onCompletion: () => {
          this.state.playing = false;
          this.state.positionMs = this.state.durationMs;
          this.emit();
        }
      };
      const bufferingListener: OnBufferingUpdateListener = {
        onBufferingUpdate: (percent: number) => {
          Logger.debug('IjkVideoEngine', `缓冲 ${percent}%`);
        }
      };
      const errorListener: OnErrorListener = {
        onError: (what: number, extra: number) => {
          Logger.error('IjkVideoEngine',
            `播放错误 what=${what} extra=${extra} prepared=${this.prepared} pos=${this.state.positionMs}`);
          // 只有"还没出过画面"的错误才可能是解码器初始化失败；
          // 硬解已经验证可用后，任何错误都不再降级软解。
          const justOpened: boolean = this.openedAt > 0 && Date.now() - this.openedAt < 5000;
          const beforePlayback: boolean = !this.prepared || (this.state.positionMs <= 0 && justOpened);
          if (this.surfaceMode && !this.hardwareFallbackTried && !this.hardwareVerified &&
            beforePlayback && this.source !== null) {
            this.hardwareFallbackTried = true;
            const pos: number = this.state.positionMs;
            if (this.hdrType > 0) {
              this.hdrType = 0;
              this.hdrFallbackTried = true;
              this.showNotice('HDR 播放不可用，已回退 SDR');
            } else {
              this.showNotice('硬件解码不可用，已回退软解');
            }
            Logger.warn('IjkVideoEngine', '硬解初始化失败，回退 BUFFER 软解');
            setTimeout(() => {
              this.reloadAt(pos);
            }, 600);
            return;
          }
          // 播放中的错误：先续播，避免整机重开导致画面反复重建；
          // 只有连续报错且长时间无进度时才重开一次（带次数上限）。
          this.errorCount++;
          if (this.prepared && this.source !== null && this.errorCount < 3) {
            try {
              if (this.player !== null && !this.player.isPlaying()) {
                this.player.start();
                this.state.playing = true;
              }
            } catch (err) {
              Logger.warn('IjkVideoEngine', '错误后续播失败');
            }
            this.emit();
            return;
          }
          if (this.errorCount >= 3 && this.stallReloads < 2 && this.source !== null &&
            Date.now() - this.lastProgressAt > 5000) {
            this.stallReloads++;
            const pos: number = this.state.positionMs;
            Logger.warn('IjkVideoEngine', `连续错误 ${this.errorCount} 次，重开播放器 @${pos}ms`);
            this.errorCount = 0;
            setTimeout(() => {
              this.reloadAt(pos);
            }, 800);
            return;
          }
          this.state.error = FsErrorText.DECODE;
          this.state.loading = false;
          this.state.playing = false;
          this.emit();
        }
      };
      const seekListener: OnSeekCompleteListener = {
        onSeekComplete: () => {
          this.state.buffering = false;
          if (this.wantPlaying && this.player !== null) {
            try {
              if (!this.player.isPlaying()) {
                this.player.start();
              }
              this.state.playing = true;
            } catch (err) {
              Logger.warn('IjkVideoEngine', 'seek 完成后续播失败');
            }
          }
          this.emit();
        }
      };
      const infoListener: OnInfoListener = {
        onInfo: (what: number, extra: number) => {
          if (what === INFO_BUFFERING_START) {
            this.state.buffering = true;
            this.emit();
          } else if (what === INFO_BUFFERING_END) {
            this.state.buffering = false;
            this.emit();
          }
        }
      };
      const sizeListener: OnVideoSizeChangedListener = {
        onVideoSizeChanged: (width: number, height: number, sarNum: number, sarDen: number) => {
          if (width > 0 && height > 0) {
            this.state.videoWidth = width;
            this.state.videoHeight = height;
            this.emit();
          }
        }
      };
      const timedTextListener: OnTimedTextListener = {
        onTimedText: (text: string) => {
          // 只有"选中的是内嵌文本轨"时才使用内嵌字幕回调；
          // 关闭 / 外挂 / 内嵌 PGS 都由 SubtitleManager 渲染
          if (!this.isEngineTextTrack(this.selectedSubtitleId)) {
            return;
          }
          const cleaned: string = IjkVideoEngine.cleanTimedText(text);
          if (this.state.subtitleText !== cleaned) {
            this.state.subtitleText = cleaned;
            this.emit();
          }
        }
      };
      player.setOnPreparedListener(preparedListener);
      player.setOnCompletionListener(completionListener);
      player.setOnBufferingUpdateListener(bufferingListener);
      player.setOnErrorListener(errorListener);
      player.setOnSeekCompleteListener(seekListener);
      player.setOnInfoListener(infoListener);
      player.setOnVideoSizeChangedListener(sizeListener);
      player.setOnTimedTextListener(timedTextListener);
      player.setMessageListener();

      player.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'enable-accurate-seek', '1');
      // 本地千兆内网下带宽充足，缓冲尽量吃满：128MB 在 50Mbps 下约 20 秒、
      // 100Mbps 下约 10 秒，足够吸收局域网抖动；Paused 时也只是多占内存。
      player.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'max-buffer-size', '134217728');
      player.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'packet-buffering', '1');
      // 高码率软解偶发落后时允许主动丢帧，避免画面整体卡住
      player.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'framedrop', '1');
      // 变速不变调：soundtouch 句柄在 stream_open 时创建，必须 prepare 前设置，
      // prepare 之后再设无效（之前倍速"没反应"的根因之一）
      player.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'soundtouch', '1');
      // 关键：打开字幕解码（默认关闭时 selectTrack 字幕轨不会启动解码线程）
      player.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'subtitle', '1');
      // 由 onPrepared 统一 start
      player.setOption(IjkMediaPlayer.OPT_CATEGORY_PLAYER, 'start-on-prepared', '0');

      player.setDataSource(url);
      if (useSurface) {
        try {
          const hdrResult: number = configureHdrWindow(surfaceId, hdrType);
          Logger.info('IjkVideoEngine', `HDR 窗口配置 hdrType=${hdrType} result=${hdrResult}`);
        } catch (err) {
          Logger.warn('IjkVideoEngine', 'HDR 窗口配置失败');
        }
      }
      player.prepareAsync();
      Logger.info('IjkVideoEngine', `启动 ${url} @${this.startMs}ms`);
    } catch (err) {
      Logger.error('IjkVideoEngine', '启动失败', err as Error);
      this.state.error = FsErrorText.DECODE;
      this.state.loading = false;
      this.emit();
    }
  }

  private handlePrepared(): void {
    const player: IjkMediaPlayer | null = this.player;
    if (player === null) {
      return;
    }
    this.prepared = true;
    this.state.loading = false;
    try {
      this.state.durationMs = player.getDuration();
      const width: number = player.getVideoWidth();
      const height: number = player.getVideoHeight();
      if (width > 0 && height > 0) {
        this.state.videoWidth = width;
        this.state.videoHeight = height;
      }
    } catch (err) {
      Logger.warn('IjkVideoEngine', '读取媒体信息失败');
    }
    // prepare 阶段 ffp 可能已按"最佳流"自动打开一条字幕；这里统一改成用户/默认选择
    this.applyInitialSubtitle(player);
    if (this.startMs > 0) {
      try {
        player.seekTo(`${Math.floor(this.startMs)}`);
      } catch (err) {
        Logger.warn('IjkVideoEngine', '起播定位失败');
      }
    }
    try {
      player.start();
      this.state.playing = true;
      this.wantPlaying = true;
    } catch (err) {
      Logger.warn('IjkVideoEngine', '启动播放失败');
    }
    // pf_playback_rate 在 stream_open 后可能被重置，prepare 完成后再下发一次
    if (this.speed !== 1) {
      try {
        player.setSpeed(`${this.speed}f`);
      } catch (err) {
        Logger.warn('IjkVideoEngine', '恢复倍速失败');
      }
    }
    this.startPositionTimer();
    this.emit();
  }

  /**
   * 该 id 是否是"由引擎渲染的内嵌文本轨"。
   * 内嵌 PGS（id 同样是流索引，但 kind=BITMAP）必须排除：交给 SubtitleManager 栅格化，
   * 否则 ijk 会去 selectTrack 一条图形字幕流，既不出文本也白白开解码线程。
   */
  private isEngineTextTrack(id: number): boolean {
    if (id < 0) {
      return false;
    }
    for (const track of this.subtitleTracks) {
      if (track.id === id) {
        return track.kind === SubtitleKind.TEXT;
      }
    }
    return true;
  }

  /**
   * 把初始字幕选择应用到刚 prepare 完成的播放器。
   * 只有内嵌文本轨才走 ijk 的 selectTrack；
   * 外挂/关闭/内嵌 PGS 由页面侧的 SubtitleManager 渲染，这里确保内嵌轨处于 deselect 状态。
   */
  private applyInitialSubtitle(player: IjkMediaPlayer): void {
    const id: number = this.selectedSubtitleId;
    if (this.isEngineTextTrack(id)) {
      try {
        player.selectTrack(`${id}`);
        this.internalSubtitleId = id;
      } catch (err) {
        Logger.warn('IjkVideoEngine', `应用字幕失败: ${id}`);
      }
    } else if (id >= 0) {
      // 内嵌 PGS：ffp 可能已按"最佳流"自动开了这条字幕，显式关掉
      try {
        player.deselectTrack(`${id}`);
      } catch (err) {
        Logger.debug('IjkVideoEngine', '关闭自动字幕失败');
      }
      this.internalSubtitleId = -1;
    } else {
      // 关闭 / 外挂字幕：ffp 同样会按最佳流自动打开一条内嵌字幕轨（白白占解码），
      // 这里逐条 deselect 掉内嵌字幕流；未选中的流 deselect 无副作用
      this.deselectAllEmbedded(player);
    }
  }

  /** 关闭全部内嵌字幕流（用于关闭/外挂字幕场景），失败忽略 */
  private deselectAllEmbedded(player: IjkMediaPlayer): void {
    for (const track of this.subtitleTracks) {
      if (track.id < 0) {
        continue;
      }
      try {
        player.deselectTrack(`${track.id}`);
      } catch (err) {
        Logger.debug('IjkVideoEngine', `关闭内嵌字幕失败: ${track.id}`);
      }
    }
    this.internalSubtitleId = -1;
  }

  /** 以当前进度重新打开播放器 */
  private reloadAt(positionMs: number): void {
    const source: PlayableMedia | null = this.source;
    const context: object | undefined = this.context;
    if (source === null || context === undefined) {
      return;
    }
    const title: string = this.state.title;
    const savedReloads: number = this.stallReloads;
    const savedSubtitleId: number = this.selectedSubtitleId;
    this.open(source, title, context, positionMs, this.tracks, this.selectedAudioId,
      this.subtitleTracks, this.surfaceId, this.hdrType,
      this.preferHardware, savedSubtitleId);
    this.stallReloads = savedReloads;
  }

  private startPositionTimer(): void {
    this.clearPositionTimer();
    this.lastProgressMs = this.state.positionMs;
    this.lastProgressAt = Date.now();
    this.lastRecoverAt = 0;
    this.positionTimer = setInterval(() => {
      this.pollPosition();
    }, 500);
  }

  private clearPositionTimer(): void {
    if (this.positionTimer !== -1) {
      clearInterval(this.positionTimer);
      this.positionTimer = -1;
    }
  }

  private pollPosition(): void {
    const player: IjkMediaPlayer | null = this.player;
    if (player === null) {
      return;
    }
    const now: number = Date.now();
    try {
      const pos: number = player.getCurrentPosition();
      if (pos >= 0) {
        this.state.positionMs = pos;
      }
      const duration: number = player.getDuration();
      if (duration > 0) {
        this.state.durationMs = duration;
      }
      if (pos > this.lastProgressMs + 10) {
        this.lastProgressMs = pos;
        this.lastProgressAt = now;
        this.stallReloads = 0;
        this.errorCount = 0;
        if (this.surfaceMode) {
          this.hardwareVerified = true;
        }
      }
      this.state.playing = player.isPlaying();
      // 这里只做温和续播，绝不整机重开：部分设备在缓冲瞬间 isPlaying() 会返回 false，
      // 重开会清空缓冲并重建画面，正是"卡住→画面变化→恢复"反复出现的原因。
      if (this.wantPlaying && this.prepared && !this.state.buffering &&
        now - this.lastProgressAt > 10000 && now - this.lastRecoverAt > 10000) {
        this.lastRecoverAt = now;
        Logger.warn('IjkVideoEngine', `10 秒无进度，尝试续播 pos=${this.state.positionMs}`);
        try {
          if (!player.isPlaying()) {
            player.start();
            this.state.playing = true;
          }
        } catch (err) {
          Logger.warn('IjkVideoEngine', '续播失败');
        }
      }
      // 兜底：start() 也救不回来的"静默卡死"（无 onError、进度不走）才重开，
      // 阈值放到 20 秒且全程最多 2 次，避免把正常缓冲误判成卡死而反复重建画面。
      if (this.wantPlaying && this.prepared && !this.state.buffering &&
        now - this.lastProgressAt > 20000 && this.stallReloads < 2) {
        // 硬解静默卡死（无 onError、进度不走）时先降级软解，再谈重开
        if (this.surfaceMode && !this.hardwareVerified && !this.hardwareFallbackTried) {
          this.hardwareFallbackTried = true;
          const wasHdr: boolean = this.hdrType > 0;
          this.hdrType = 0;
          if (wasHdr) {
            this.hdrFallbackTried = true;
          }
          this.showNotice(wasHdr ? 'HDR 硬解无响应，已回退 SDR 软解' : '硬解无响应，已回退软解');
          Logger.warn('IjkVideoEngine', '硬解长时间无进度，回退 BUFFER 软解');
        }
        this.stallReloads++;
        Logger.warn('IjkVideoEngine',
          `20 秒无进度，重开播放器 @${this.state.positionMs}ms (第 ${this.stallReloads} 次)`);
        this.reloadAt(this.state.positionMs);
        return;
      }
    } catch (err) {
      // 忽略瞬时读取失败
    }
    this.emit();
  }

  async toggle(): Promise<void> {
    const player: IjkMediaPlayer | null = this.player;
    if (player === null || !this.prepared) {
      return;
    }
    try {
      if (this.state.playing) {
        player.pause();
        this.state.playing = false;
        this.wantPlaying = false;
      } else {
        player.start();
        this.state.playing = true;
        this.wantPlaying = true;
      }
      this.emit();
    } catch (err) {
      Logger.error('IjkVideoEngine', '切换播放状态失败', err as Error);
    }
  }

  seekTo(positionMs: number): void {
    const player: IjkMediaPlayer | null = this.player;
    if (player === null) {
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
      player.seekTo(`${Math.floor(target)}`);
      this.armSeekResume();
    } catch (err) {
      this.state.buffering = false;
      this.emit();
      Logger.warn('IjkVideoEngine', 'seek 失败');
    }
  }

  private armSeekResume(): void {
    this.clearSeekResumeTimer();
    this.seekResumeTimer = setTimeout(() => {
      this.seekResumeTimer = -1;
      const player: IjkMediaPlayer | null = this.player;
      if (player === null) {
        return;
      }
      this.state.buffering = false;
      if (this.wantPlaying) {
        try {
          if (!player.isPlaying()) {
            player.start();
          }
          this.state.playing = true;
        } catch (err) {
          Logger.warn('IjkVideoEngine', 'seek 后续播失败');
        }
      }
      this.emit();
    }, 1200);
  }

  private clearSeekResumeTimer(): void {
    if (this.seekResumeTimer !== -1) {
      clearTimeout(this.seekResumeTimer);
      this.seekResumeTimer = -1;
    }
  }

  setSpeed(speed: number): void {
    this.speed = speed;
    this.state.speed = speed;
    const player: IjkMediaPlayer | null = this.player;
    // prepare 前也要记住选择并更新 UI，prepare 完成后再真正下发
    if (player !== null && this.prepared) {
      try {
        player.setSpeed(`${speed}f`);
      } catch (err) {
        Logger.warn('IjkVideoEngine', '设置倍速失败');
      }
    }
    this.emit();
  }

  /** 音轨切换（统一入口也用这个方法，字幕另走 setSubtitleSelection） */
  selectAudioTrack(index: number): void {
    this.state.selectedAudioId = index;
    const player: IjkMediaPlayer | null = this.player;
    if (player !== null && this.prepared) {
      try {
        player.selectTrack(`${index}`);
      } catch (err) {
        Logger.warn('IjkVideoEngine', `切换音轨失败: ${index}`);
      }
    }
    this.emit();
  }

  /** 当前选中的字幕 id（页面用它同步 SubtitleManager 的状态） */
  currentSubtitleId(): number {
    return this.selectedSubtitleId;
  }

  /**
   * 页面统一字幕选择入口：
   *  - 内嵌文本轨（id >= 0 且 kind=TEXT）：调 ijk selectTrack 并 seek 回当前进度重新排队字幕包；
   *  - 其他（关闭 / 外挂 / 内嵌 PGS）：deselect 内嵌轨，渲染交给 SubtitleManager。
   * 返回 true 表示选中了内嵌文本轨（引擎接管渲染）。
   */
  setSubtitleSelection(id: number): boolean {
    const player: IjkMediaPlayer | null = this.player;
    this.selectedSubtitleId = id;
    this.state.selectedSubtitleId = id;
    this.state.subtitleText = '';
    if (player === null) {
      this.emit();
      return false;
    }
    if (this.isEngineTextTrack(id)) {
      if (!this.prepared) {
        this.emit();
        return true;
      }
      // 重复选中同一条：ijk 会拒绝重复 selectTrack 并抛错，直接跳过，
      // 否则异常会吞掉后面的 seek，界面看着"没反应"
      if (this.internalSubtitleId === id) {
        this.emit();
        return true;
      }
      try {
        // 文本轨切换到文本轨：先关掉上一条，避免两条内嵌字幕同时回调
        if (this.internalSubtitleId >= 0) {
          this.deselectInternalSubtitle(player);
        }
        player.selectTrack(`${id}`);
        this.internalSubtitleId = id;
        // 128MB 预读早已把当前字幕包读走丢弃；切轨不会回补，必须 seek 回当前
        // 时间点让 demux 重新排队字幕包，否则要等下一句字幕才出现
        this.seekTo(this.state.positionMs);
        this.emit();
        return true;
      } catch (err) {
        Logger.warn('IjkVideoEngine', `切换字幕失败: ${id}`);
        this.emit();
        return true;
      }
    }
    // 内嵌 PGS 也要关掉 ijk 侧可能已打开的字幕流（id 同样是流索引）；
    // 若此前开着内嵌文本轨，那条必须一并 deselect——不能只在 id 不同时关，
    // 否则文本会和 PGS 同时出，或留下一条白占解码的轨
    this.deselectInternalSubtitle(player);
    if (id >= 0 && this.prepared) {
      try {
        player.deselectTrack(`${id}`);
      } catch (err) {
        Logger.debug('IjkVideoEngine', '关闭图形字幕流失败');
      }
    }
    this.emit();
    return false;
  }

  private deselectInternalSubtitle(player: IjkMediaPlayer): void {
    if (this.internalSubtitleId < 0) {
      return;
    }
    try {
      player.deselectTrack(`${this.internalSubtitleId}`);
    } catch (err) {
      Logger.debug('IjkVideoEngine', '取消字幕失败');
    }
    this.internalSubtitleId = -1;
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
    }, 6000);
  }

  static cleanTimedText(raw: string): string {
    if (raw === undefined || raw === null) {
      return '';
    }
    let out: string = '';
    for (let i = 0; i < raw.length; i++) {
      const code: number = raw.charCodeAt(i);
      if (code === 0) {
        break;
      }
      if (code >= 32 || code === 10 || code === 13 || code === 9) {
        out += raw.charAt(i);
      }
    }
    return out.trim();
  }

  durationMs(): number {
    return this.state.durationMs;
  }

  positionMs(): number {
    return this.state.positionMs;
  }

  release(): void {
    this.clearPositionTimer();
    this.clearSeekResumeTimer();
    if (this.noticeTimer !== -1) {
      clearTimeout(this.noticeTimer);
      this.noticeTimer = -1;
    }
    const player: IjkMediaPlayer | null = this.player;
    this.player = null;
    this.prepared = false;
    this.wantPlaying = true;
    this.stallReloads = 0;
    this.internalSubtitleId = -1;
    this.surfaceId = '';
    this.hdrType = 0;
    this.state.subtitleText = '';
    if (player === null) {
      return;
    }
    try {
      player.stop();
    } catch (err) {
      Logger.warn('IjkVideoEngine', '停止失败');
    }
    try {
      player.release();
    } catch (err) {
      Logger.warn('IjkVideoEngine', '释放失败');
    }
  }
}
