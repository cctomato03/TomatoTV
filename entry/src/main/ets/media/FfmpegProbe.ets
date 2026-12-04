import { probeTracksAsync } from 'libffprobe.so';
import { PlayableMedia } from '../data/fs/FileSystemClient';
import { SubtitleKind, SubtitleOrigin, SubtitleTrackInfo, TrackOption } from './MediaTypes';
import { Logger } from '../utils/Logger';

interface RawStream {
  index: number;
  type: string;
  codec: string;
  language: string;
  title: string;
  width?: number;
  height?: number;
  hdr?: boolean;
  colorTrc?: number;
}

interface RawProbeResult {
  durationMs: number;
  streams: RawStream[];
}

export interface FfmpegProbeResult {
  audioTracks: TrackOption[];
  /** 统一字幕轨：id 恒等于 FFmpeg 流索引，可直接传给 selectTrack */
  subtitleTracks: SubtitleTrackInfo[];
  selectedAudioId: number;
  durationMs: number;
  videoWidth: number;
  videoHeight: number;
  /** 首个视频流编码名（h264/hevc/av1/vp9…），用于判断是否需要硬解 */
  videoCodec: string;
  hdr: boolean;
  /** 0=非 HDR，1=HLG，2=HDR10(PQ) */
  hdrType: number;
}

/**
 * 用 FFmpeg(libavformat) 枚举容器内所有流。
 * 返回的 index 就是 FFmpeg 流索引，可直接传给 IjkMediaPlayer.selectTrack()。
 */
export class FfmpegProbe {
  private static label(prefix: string, order: number, codec: string, language: string, title: string): string {
    let detail: string = '';
    if (title.length > 0) {
      detail = title;
    } else if (codec.length > 0) {
      detail = codec;
    }
    if (language.length > 0 && language !== 'und') {
      detail = detail.length > 0 ? `${detail} · ${language}` : language;
    }
    return detail.length > 0 ? `${prefix} ${order} · ${detail}` : `${prefix} ${order}`;
  }

  /** 图形字幕（位图）编码：不能走文本回调，需要栅格化 */
  private static isBitmapSubtitle(codec: string): boolean {
    return codec === 'hdmv_pgs_subtitle' || codec === 'dvd_subtitle' || codec === 'dvb_subtitle' ||
      codec === 'dvb_teletext' || codec === 'xsub';
  }

  /**
   * 图形字幕能否显示：
   *  - PGS 可以由 native 只做 demux 抽成 .sup，再交给 SupSubtitle 栅格化，因此支持；
   *  - DVD/DVB/xsub/teletext 的数据无法解析成位图，暂不支持。
   */
  private static bitmapSupported(codec: string): boolean {
    return codec === 'hdmv_pgs_subtitle';
  }

  private static subtitleLabel(order: number, stream: RawStream): string {
    const base: string = FfmpegProbe.label('字幕', order, stream.codec, stream.language, stream.title);
    if (stream.codec === 'hdmv_pgs_subtitle') {
      return `${base}（PGS）`;
    }
    if (FfmpegProbe.isBitmapSubtitle(stream.codec)) {
      return `${base}（图形字幕，暂不支持）`;
    }
    return base;
  }

  static async probe(source: PlayableMedia): Promise<FfmpegProbeResult | null> {
    const url: string = source.url.length > 0 ? source.url : source.path;
    if (url.length === 0) {
      return null;
    }
    let raw: string = '';
    try {
      raw = await probeTracksAsync(url);
    } catch (err) {
      Logger.error('FfmpegProbe', 'native 探测调用失败', err as Error);
      return null;
    }
    if (raw.length === 0) {
      Logger.warn('FfmpegProbe', 'native 探测未返回数据');
      return null;
    }
    let parsed: RawProbeResult;
    try {
      parsed = JSON.parse(raw) as RawProbeResult;
    } catch (err) {
      Logger.warn('FfmpegProbe', '解析探测结果失败');
      return null;
    }
    if (parsed.streams === undefined || parsed.streams === null) {
      return null;
    }
    const audio: TrackOption[] = [];
    const subtitle: SubtitleTrackInfo[] = [];
    let audioOrder: number = 0;
    let subtitleOrder: number = 0;
    for (const stream of parsed.streams) {
      if (stream.type === 'audio') {
        audioOrder++;
        audio.push({
          index: stream.index,
          label: FfmpegProbe.label('音轨', audioOrder, stream.codec, stream.language, stream.title),
          isSubtitle: false,
          codec: stream.codec,
          supported: true
        });
      } else if (stream.type === 'subtitle') {
        subtitleOrder++;
        const bitmap: boolean = FfmpegProbe.isBitmapSubtitle(stream.codec);
        subtitle.push({
          id: stream.index,
          label: FfmpegProbe.subtitleLabel(subtitleOrder, stream),
          codec: stream.codec,
          kind: bitmap ? SubtitleKind.BITMAP : SubtitleKind.TEXT,
          origin: SubtitleOrigin.EMBEDDED,
          supported: bitmap ? FfmpegProbe.bitmapSupported(stream.codec) : true
        });
      }
    }
    const result: FfmpegProbeResult = {
      audioTracks: audio,
      subtitleTracks: subtitle,
      selectedAudioId: audio.length > 0 ? audio[0].index : -1,
      durationMs: parsed.durationMs > 0 ? parsed.durationMs : 0,
      videoWidth: 0,
      videoHeight: 0,
      videoCodec: '',
      hdr: false,
      hdrType: 0
    };
    for (const stream of parsed.streams) {
      if (stream.type === 'video') {
        result.videoCodec = stream.codec;
        if (stream.width !== undefined && stream.height !== undefined) {
          result.videoWidth = stream.width;
          result.videoHeight = stream.height;
        }
        result.hdr = stream.hdr === true;
        const trc: number = stream.colorTrc === undefined ? -1 : stream.colorTrc;
        if (trc === 16) {
          result.hdrType = 2; // SMPTE2084 / HDR10
        } else if (trc === 18) {
          result.hdrType = 1; // ARIB STD-B67 / HLG
        } else {
          result.hdrType = 0;
        }
        break;
      }
    }
    Logger.info('FfmpegProbe',
      `探测完成 音轨=${audio.length} 字幕=${subtitle.length} 时长=${result.durationMs} 尺寸=${result.videoWidth}x${result.videoHeight} 编码=${result.videoCodec} HDR=${result.hdr} hdrType=${result.hdrType}`);
    for (const track of subtitle) {
      Logger.info('FfmpegProbe',
        `字幕轨 id=${track.id} kind=${track.kind} supported=${track.supported} codec=${track.codec} label=${track.label}`);
    }
    return result;
  }
}
