import { image } from '@kit.ImageKit';

export interface TrackOption {
  index: number;
  label: string;
  isSubtitle: boolean;
  /** 轨道编码名（如 eac3 / hdmv_pgs_subtitle）；外挂字幕轨为空 */
  codec: string;
  /** 音频轨是否受系统解码器支持；字幕轨表示能否以文本形式渲染（PGS 等图形字幕为 false） */
  supported: boolean;
}

/** 字幕种类：文本字幕（SRT/VTT/ASS）与图形字幕（PGS 等）走同一套选择与叠加流程 */
export class SubtitleKind {
  static readonly TEXT: string = 'text';
  static readonly BITMAP: string = 'bitmap';
}

/** 字幕来源：容器内嵌轨 / 同目录外挂文件 */
export class SubtitleOrigin {
  static readonly EMBEDDED: string = 'embedded';
  static readonly EXTERNAL: string = 'external';
}

/**
 * 统一字幕轨：内嵌文本、内嵌 PGS、外挂 SRT/ASS/VTT、外挂 SUP 都是一种 SubtitleTrackInfo。
 * id 编码规则见 SubtitleIds。
 */
export interface SubtitleTrackInfo {
  id: number;
  label: string;
  codec: string;
  kind: string;
  origin: string;
  /** 选中后是否真的能显示（文本轨恒为 true；内嵌 PGS 可由 demux 提取，DVD/DVB 暂不支持） */
  supported: boolean;
}

export class SubtitleIds {
  static readonly OFF: number = -1;
  /** 外挂字幕 id 从 -2 开始递减：-2 = 第 0 个外挂文件，-3 = 第 1 个…… */
  static readonly EXTERNAL_BASE: number = -2;

  static externalId(slot: number): number {
    return SubtitleIds.EXTERNAL_BASE - slot;
  }

  static isExternal(id: number): boolean {
    return id <= SubtitleIds.EXTERNAL_BASE;
  }

  static externalSlot(id: number): number {
    return SubtitleIds.EXTERNAL_BASE - id;
  }
}

export interface VideoState {
  loading: boolean;
  title: string;
  playing: boolean;
  buffering: boolean;
  durationMs: number;
  positionMs: number;
  speed: number;
  /** 视频画面尺寸（0 表示未知），用于按原始比例显示，避免拉伸铺满 */
  videoWidth: number;
  videoHeight: number;
  audioTracks: TrackOption[];
  /** 统一字幕轨（内嵌 + 外挂，文本 + 图形） */
  subtitleTracks: SubtitleTrackInfo[];
  selectedAudioId: number;
  /** -1 关闭；>=0 内嵌流索引；<=-2 外挂字幕（SubtitleIds） */
  selectedSubtitleId: number;
  subtitleText: string;
  /** 图形字幕正在准备（解析/提取），UI 可显示提示 */
  subtitlePreparing: boolean;
  /** 非致命提示（如音轨编码不受支持），显示若干秒后自动消失 */
  notice: string;
  /** 是否正在使用 FFmpeg(ijkplayer) 兜底解码音轨 */
  ffmpegAudioActive: boolean;
  /** 需要切换为 ijkplayer 单流播放（系统无法解码该片源的音轨） */
  needsIjk: boolean;
  error: string | null;
}

export interface PlaylistItem {
  path: string;
  name: string;
  size: number;
}

export interface AudioState {
  loading: boolean;
  title: string;
  artist: string;
  album: string;
  albumArtist: string;
  composer: string;
  genre: string;
  date: string;
  comment: string;
  playing: boolean;
  durationMs: number;
  positionMs: number;
  speed: number;
  albumArt: image.PixelMap | null;
  playlist: PlaylistItem[];
  playlistIndex: number;
  lyrics: string | null;
  lyricsLoading: boolean;
  lyricsError: string | null;
  playbackError: string | null;
}

export class MediaDefaults {
  static videoState(title: string): VideoState {
    return {
      loading: true,
      title: title,
      playing: false,
      buffering: false,
      durationMs: 0,
      positionMs: 0,
      speed: 1,
      videoWidth: 0,
      videoHeight: 0,
      audioTracks: [],
      subtitleTracks: [],
      selectedAudioId: -1,
      selectedSubtitleId: -1,
      subtitleText: '',
      subtitlePreparing: false,
      notice: '',
      ffmpegAudioActive: false,
      needsIjk: false,
      error: null
    };
  }

  static audioState(): AudioState {
    return {
      loading: true,
      title: '',
      artist: '',
      album: '',
      albumArtist: '',
      composer: '',
      genre: '',
      date: '',
      comment: '',
      playing: false,
      durationMs: 0,
      positionMs: 0,
      speed: 1,
      albumArt: null,
      playlist: [],
      playlistIndex: 0,
      lyrics: null,
      lyricsLoading: false,
      lyricsError: null,
      playbackError: null
    };
  }
}

export class PlaybackSpeeds {
  static readonly LIST: number[] = [0.5, 0.75, 1, 1.25, 1.5, 2, 3];

  static label(speed: number): string {
    return `${speed}x`;
  }
}

/** 音频播放模式：列表循环 / 单曲循环 / 随机播放 */
export class AudioPlayMode {
  static readonly LIST: string = 'list';
  static readonly SINGLE: string = 'single';
  static readonly SHUFFLE: string = 'shuffle';

  static next(mode: string): string {
    if (mode === AudioPlayMode.LIST) {
      return AudioPlayMode.SINGLE;
    }
    if (mode === AudioPlayMode.SINGLE) {
      return AudioPlayMode.SHUFFLE;
    }
    return AudioPlayMode.LIST;
  }

  static label(mode: string): string {
    if (mode === AudioPlayMode.SINGLE) {
      return '单曲循环';
    }
    if (mode === AudioPlayMode.SHUFFLE) {
      return '随机播放';
    }
    return '列表循环';
  }
}