import { fileIo as fs } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { FileEntry } from '../model/FileEntry';
import { FileSource } from '../model/FileSource';
import { PlayableMedia } from '../data/fs/FileSystemClient';
import { FileRepository, TextDecoderUtil } from '../data/repo/FileRepository';
import { SubtitleIds, SubtitleKind, SubtitleOrigin, SubtitleTrackInfo } from './MediaTypes';
import { SubtitleCue, SubtitleParser } from './SubtitleParser';
import { SupSubtitle } from './SupSubtitle';
import { extractPgsAsync, extractTextAsync } from 'libffprobe.so';
import { Logger } from '../utils/Logger';

/** 外挂字幕候选（同目录同名 .srt/.vtt/.ass/.ssa/.sup，可带语言后缀） */
export interface SubtitleCandidate {
  id: number;
  entry: FileEntry;
  extension: string;
  kind: string;
  label: string;
}

export class SubtitleLoadResult {
  static readonly OK: string = 'ok';
  static readonly UNSUPPORTED: string = 'unsupported';
  static readonly FAILED: string = 'failed';
}

const BITMAP_EXTENSIONS: string[] = ['sup'];
const ALL_EXTENSIONS: string[] = ['srt', 'vtt', 'ass', 'ssa', 'sup'];
const MAX_TEXT_BYTES: number = 8 * 1024 * 1024;
/** 内嵌 PGS 提取是整文件扫描，给足超时（长片 + 千兆内网 REMUX） */
const EMBEDDED_PGS_MAX_BYTES: number = 512 * 1024 * 1024;

/**
 * 统一字幕管理器：把"内嵌文本 / 内嵌 PGS / 外挂文本 / 外挂 SUP"收敛成同一套
 * SubtitleTrackInfo 列表与同一个选中 id。
 *
 * - 文本字幕（内嵌）：native demux 把字幕包抽成 SRT（不调用解码器），
 *   本类解析成 cues；页面按进度取文本，与引擎 timedText 无关；
 * - 文本字幕（外挂）：本类按需读取、解码、解析成 cues，由页面按进度取文本；
 * - 图形字幕（外挂 .sup / 内嵌 PGS）：统一交给 SupSubtitle 栅格化，
 *   内嵌 PGS 先由 native demux 抽成 .sup 记录流写入缓存，再走同一条渲染路径。
 */
export class SubtitleManager {
  private repository: FileRepository | null = null;
  private source: FileSource | null = null;
  private playable: PlayableMedia | null = null;
  private cacheDir: string = '';
  private canvasWidth: number = 0;
  private canvasHeight: number = 0;

  private embedded: SubtitleTrackInfo[] = [];
  private candidates: SubtitleCandidate[] = [];
  private cues: SubtitleCue[] = [];
  /** 内嵌文本按流缓存：切走再切回同一条轨不必重新整文件扫描 */
  private embeddedText: Map<number, SubtitleCue[]> = new Map<number, SubtitleCue[]>();
  private sup: SupSubtitle | null = null;
  private activeId: number = SubtitleIds.OFF;
  private loadToken: number = 0;
  private disposed: boolean = false;

  configure(repository: FileRepository, source: FileSource, playable: PlayableMedia,
    cacheDir: string, canvasWidth: number, canvasHeight: number): void {
    this.repository = repository;
    this.source = source;
    this.playable = playable;
    this.cacheDir = cacheDir;
    this.canvasWidth = canvasWidth;
    this.canvasHeight = canvasHeight;
    // 新片源：旧片源按流号缓存的内嵌文本不能复用
    this.embeddedText.clear();
  }

  /** 探测结果里的内嵌字幕轨（FfmpegProbe 已给出 kind/origin/supported） */
  setEmbedded(tracks: SubtitleTrackInfo[]): void {
    this.embedded = tracks.slice();
  }

  /** 统一字幕轨列表：先内嵌后外挂 */
  tracks(): SubtitleTrackInfo[] {
    const list: SubtitleTrackInfo[] = this.embedded.slice();
    for (const candidate of this.candidates) {
      list.push({
        id: candidate.id,
        label: candidate.label,
        codec: candidate.extension,
        kind: candidate.kind,
        origin: SubtitleOrigin.EXTERNAL,
        supported: true
      });
    }
    return list;
  }

  active(): number {
    return this.activeId;
  }

  /** 加载失败时回退到"关闭字幕"，保证菜单勾选与画面状态一致 */
  resetActive(): void {
    this.loadToken++;
    this.releaseLoads();
    this.activeId = SubtitleIds.OFF;
  }

  bitmap(): SupSubtitle | null {
    return this.sup;
  }

  textAt(positionMs: number): string {
    const cues: SubtitleCue[] = this.cues;
    if (cues.length === 0) {
      return '';
    }
    let low: number = 0;
    let high: number = cues.length - 1;
    let found: number = -1;
    // 找到 start <= pos 的最后一个 cue，再从它向前找仍在显示区间内的（重叠字幕取最靠后一条）
    while (low <= high) {
      const mid: number = (low + high) >> 1;
      if (cues[mid].startMs <= positionMs) {
        found = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    let index: number = found;
    while (index >= 0 && positionMs - cues[index].startMs < 30000) {
      const cue: SubtitleCue = cues[index];
      if (positionMs < cue.endMs) {
        return cue.text;
      }
      index--;
    }
    return '';
  }

  /**
   * 发现同目录下的全部外挂字幕：同名（含 Movie.chs.srt 这类带语言后缀）。
   * 只建立候选，不下载、不打开文件，选中时才真正读取。
   */
  async discover(parentPath: string, videoBaseName: string): Promise<void> {
    this.candidates = [];
    const repository: FileRepository | null = this.repository;
    const source: FileSource | null = this.source;
    if (repository === null || source === null) {
      return;
    }
    let entries: FileEntry[] = [];
    try {
      entries = await repository.list(source, parentPath);
    } catch (err) {
      Logger.warn('SubtitleManager', '读取字幕目录失败');
      return;
    }
    const matched: SubtitleCandidate[] = [];
    for (const entry of entries) {
      if (entry.isDirectory) {
        continue;
      }
      const lower: string = entry.name.toLowerCase();
      const dot: number = lower.lastIndexOf('.');
      if (dot <= 0) {
        continue;
      }
      const extension: string = lower.substring(dot + 1);
      if (ALL_EXTENSIONS.indexOf(extension) < 0) {
        continue;
      }
      const stem: string = lower.substring(0, dot);
      if (stem !== videoBaseName && !stem.startsWith(`${videoBaseName}.`)) {
        continue;
      }
      // Movie.zh-Hans.srt -> 语言/标记部分；精确同名的文件不带后缀
      const suffix: string = stem.length > videoBaseName.length ? stem.substring(videoBaseName.length + 1) : '';
      const kind: string = BITMAP_EXTENSIONS.indexOf(extension) >= 0 ? SubtitleKind.BITMAP : SubtitleKind.TEXT;
      let label: string = '外挂';
      if (suffix.length > 0) {
        label += ` · ${suffix.toUpperCase()}`;
      }
      label += extension === 'sup' ? ' · PGS' : ` · ${extension.toUpperCase()}`;
      matched.push({
        id: SubtitleIds.externalId(matched.length),
        entry: entry,
        extension: extension,
        kind: kind,
        label: label
      });
    }
    // 精确同名优先，其次按后缀/扩展名稳定排序
    matched.sort((a: SubtitleCandidate, b: SubtitleCandidate): number => {
      const aExact: number = a.entry.name.toLowerCase().lastIndexOf('.') === videoBaseName.length ? 0 : 1;
      const bExact: number = b.entry.name.toLowerCase().lastIndexOf('.') === videoBaseName.length ? 0 : 1;
      if (aExact !== bExact) {
        return aExact - bExact;
      }
      if (a.entry.name !== b.entry.name) {
        return a.entry.name < b.entry.name ? -1 : 1;
      }
      return ALL_EXTENSIONS.indexOf(a.extension) - ALL_EXTENSIONS.indexOf(b.extension);
    });
    // 重新分配 id：排序后再编号，保证 id 顺序与菜单顺序一致
    this.candidates = [];
    for (let i = 0; i < matched.length; i++) {
      const item: SubtitleCandidate = matched[i];
      item.id = SubtitleIds.externalId(i);
      this.candidates.push(item);
    }
    if (this.candidates.length > 0) {
      Logger.info('SubtitleManager', `发现 ${this.candidates.length} 个外挂字幕`);
    }
  }

  /** 选中某条字幕并准备渲染资源；返回 SubtitleLoadResult */
  async activate(id: number): Promise<string> {
    this.loadToken++;
    const token: number = this.loadToken;
    this.releaseLoads();
    this.activeId = id;
    if (id === SubtitleIds.OFF) {
      return SubtitleLoadResult.OK;
    }
    if (SubtitleIds.isExternal(id)) {
      return await this.loadExternal(id, token);
    }
    const track: SubtitleTrackInfo | null = this.findEmbedded(id);
    if (track === null) {
      return SubtitleLoadResult.FAILED;
    }
    if (track.kind === SubtitleKind.TEXT) {
      return await this.loadEmbeddedText(id, token);
    }
    if (!track.supported) {
      return SubtitleLoadResult.UNSUPPORTED;
    }
    return await this.loadEmbeddedPgs(id, token);
  }

  private findEmbedded(id: number): SubtitleTrackInfo | null {
    for (const track of this.embedded) {
      if (track.id === id) {
        return track;
      }
    }
    return null;
  }

  private findCandidate(id: number): SubtitleCandidate | null {
    for (const candidate of this.candidates) {
      if (candidate.id === id) {
        return candidate;
      }
    }
    return null;
  }

  private async loadExternal(id: number, token: number): Promise<string> {
    const candidate: SubtitleCandidate | null = this.findCandidate(id);
    if (candidate === null) {
      return SubtitleLoadResult.FAILED;
    }
    if (candidate.kind === SubtitleKind.BITMAP) {
      return await this.openSupFile(async (): Promise<string> => {
        const localPath: string = await this.materialize(candidate);
        return localPath;
      }, token);
    }
    const localPath: string = await this.materialize(candidate);
    if (localPath.length === 0) {
      return SubtitleLoadResult.FAILED;
    }
    let file: fs.File | null = null;
    try {
      file = fs.openSync(localPath, fs.OpenMode.READ_ONLY);
      const stat: fs.Stat = fs.statSync(localPath);
      const size: number = stat.size > MAX_TEXT_BYTES ? MAX_TEXT_BYTES : stat.size;
      if (size <= 0) {
        return SubtitleLoadResult.FAILED;
      }
      const buffer: ArrayBuffer = new ArrayBuffer(size);
      const read: number = fs.readSync(file.fd, buffer);
      const actual: ArrayBuffer = read > 0 && read < size ? buffer.slice(0, read) : buffer;
      const content: string = TextDecoderUtil.decode(actual);
      const cues: SubtitleCue[] = SubtitleParser.parse(content, candidate.extension);
      if (token !== this.loadToken || this.disposed) {
        return SubtitleLoadResult.FAILED;
      }
      this.cues = cues;
      Logger.info('SubtitleManager', `外挂字幕就绪 ${candidate.entry.name} ${cues.length} 条`);
      return cues.length > 0 ? SubtitleLoadResult.OK : SubtitleLoadResult.FAILED;
    } catch (err) {
      Logger.warn('SubtitleManager', `读取外挂字幕失败 ${candidate.entry.name}`);
      return SubtitleLoadResult.FAILED;
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (err) {
          Logger.debug('SubtitleManager', '关闭字幕文件失败');
        }
      }
    }
  }

  /** 内嵌文本：native 只做 demux（不调用解码器），把字幕包转成 SRT 文本 */
  private async loadEmbeddedText(streamIndex: number, token: number): Promise<string> {
    const cached: SubtitleCue[] | undefined = this.embeddedText.get(streamIndex);
    if (cached !== undefined && cached.length > 0) {
      this.cues = cached;
      Logger.info('SubtitleManager', `复用内嵌文本字幕缓存 stream=${streamIndex} ${cached.length} 条`);
      return SubtitleLoadResult.OK;
    }
    const playable: PlayableMedia | null = this.playable;
    if (playable === null) {
      return SubtitleLoadResult.FAILED;
    }
    const url: string = playable.url.length > 0 ? playable.url : playable.path;
    if (url.length === 0) {
      return SubtitleLoadResult.FAILED;
    }
    let srt: string = '';
    try {
      srt = await extractTextAsync(url, streamIndex);
    } catch (err) {
      Logger.error('SubtitleManager', '内嵌文本字幕提取失败', err as Error);
      return SubtitleLoadResult.FAILED;
    }
    if (token !== this.loadToken || this.disposed) {
      return SubtitleLoadResult.FAILED;
    }
    if (srt.length === 0) {
      Logger.warn('SubtitleManager', `内嵌文本字幕未提取到数据 stream=${streamIndex}`);
      return SubtitleLoadResult.FAILED;
    }
    const cues: SubtitleCue[] = SubtitleParser.parse(srt, 'srt');
    if (cues.length === 0) {
      Logger.warn('SubtitleManager', `内嵌文本字幕解析为空 stream=${streamIndex}`);
      return SubtitleLoadResult.FAILED;
    }
    this.embeddedText.set(streamIndex, cues);
    this.cues = cues;
    Logger.info('SubtitleManager', `内嵌文本字幕就绪 stream=${streamIndex} ${cues.length} 条`);
    return SubtitleLoadResult.OK;
  }

  /**
   * 片源标识：URL/SMB/WebDAV 路径先 SHA256 再取前 16 位十六进制。
   * 只用于缓存文件名，不暴露原始路径（也避开文件名长度/非法字符限制）。
   */
  private static async cacheKey(url: string): Promise<string> {
    try {
      const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
      const encoder: util.TextEncoder = new util.TextEncoder('utf-8');
      await md.update({ data: encoder.encodeInto(url) });
      const digest: cryptoFramework.DataBlob = await md.digest();
      const bytes: Uint8Array = digest.data;
      let hex: string = '';
      const limit: number = bytes.length < 8 ? bytes.length : 8;
      for (let i = 0; i < limit; i++) {
        const part: string = bytes[i].toString(16);
        hex += part.length === 1 ? `0${part}` : part;
      }
      return hex;
    } catch (err) {
      // 拿不到摘要就退化为长度+末段文件名，仍能区分绝大多数片源
      const tail: string = url.substring(Math.max(0, url.length - 24)).replace(/[^A-Za-z0-9]/g, '_');
      return `${url.length}_${tail}`;
    }
  }

  /** 内嵌 PGS：native 只做 demux（不调用解码器），把字幕包重排成 .sup 记录流 */
  private async loadEmbeddedPgs(streamIndex: number, token: number): Promise<string> {
    const playable: PlayableMedia | null = this.playable;
    if (playable === null) {
      return SubtitleLoadResult.FAILED;
    }
    const url: string = playable.url.length > 0 ? playable.url : playable.path;
    if (url.length === 0) {
      return SubtitleLoadResult.FAILED;
    }
    if (this.cacheDir.length === 0) {
      Logger.warn('SubtitleManager', '缺少 cacheDir，无法缓存内嵌 PGS');
      return SubtitleLoadResult.FAILED;
    }
    const dir: string = `${this.cacheDir}/subtitles`;
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
    } catch (err) {
      Logger.warn('SubtitleManager', '创建字幕缓存目录失败');
      return SubtitleLoadResult.FAILED;
    }
    // 缓存按片源区分：同一部片的不同 PGS 流（中字/英字）绝不能共用同一个文件名，
    // 否则先抽的那条会被当成另一条的缓存直接复用；截断的路径部分也可能撞名
    const key: string = await SubtitleManager.cacheKey(url);
    const outputPath: string = `${dir}/pgs-${key}-${streamIndex}.sup`;
    // 同一片源二次打开时直接复用上次抽好的 .sup，避免重新整文件扫描
    try {
      const cached: number = fs.statSync(outputPath).size;
      if (cached > 0 && cached <= EMBEDDED_PGS_MAX_BYTES) {
        Logger.info('SubtitleManager', `复用内嵌 PGS 缓存 ${outputPath}`);
        return await this.openSupFile(async (): Promise<string> => outputPath, token);
      }
    } catch (err) {
      // 没有缓存，继续提取
    }
    let extracted: string = '';
    try {
      extracted = await extractPgsAsync(url, outputPath, streamIndex);
    } catch (err) {
      Logger.error('SubtitleManager', '内嵌 PGS 提取失败', err as Error);
      return SubtitleLoadResult.FAILED;
    }
    if (extracted.length === 0) {
      Logger.warn('SubtitleManager', `内嵌 PGS 未提取到数据 stream=${streamIndex}`);
      return SubtitleLoadResult.FAILED;
    }
    try {
      const size: number = fs.statSync(extracted).size;
      if (size <= 0 || size > EMBEDDED_PGS_MAX_BYTES) {
        Logger.warn('SubtitleManager', `内嵌 PGS 数据异常 size=${size}`);
        return SubtitleLoadResult.FAILED;
      }
    } catch (err) {
      return SubtitleLoadResult.FAILED;
    }
    return await this.openSupFile(async (): Promise<string> => extracted, token);
  }

  private async openSupFile(resolvePath: () => Promise<string>, token: number): Promise<string> {
    let localPath: string = '';
    try {
      localPath = await resolvePath();
    } catch (err) {
      Logger.warn('SubtitleManager', '准备 PGS 文件失败');
      return SubtitleLoadResult.FAILED;
    }
    if (localPath.length === 0 || token !== this.loadToken || this.disposed) {
      return SubtitleLoadResult.FAILED;
    }
    let fd: number = -1;
    try {
      const file: fs.File = fs.openSync(localPath, fs.OpenMode.READ_ONLY);
      fd = file.fd;
    } catch (err) {
      Logger.warn('SubtitleManager', `打开 PGS 文件失败 ${localPath}`);
      return SubtitleLoadResult.FAILED;
    }
    // fd 所有权转交 SupSubtitle：无论解析成败都由它关闭
    const sup: SupSubtitle | null = await SupSubtitle.open(fd, this.canvasWidth, this.canvasHeight);
    if (token !== this.loadToken || this.disposed) {
      if (sup !== null) {
        sup.release();
      }
      return SubtitleLoadResult.FAILED;
    }
    if (sup === null) {
      Logger.warn('SubtitleManager', 'PGS 字幕解析失败');
      return SubtitleLoadResult.FAILED;
    }
    this.sup = sup;
    Logger.info('SubtitleManager', `PGS 字幕就绪 ${localPath}`);
    return SubtitleLoadResult.OK;
  }

  /** 远程字幕先物化到缓存目录；本机直接返回原路径 */
  private async materialize(candidate: SubtitleCandidate): Promise<string> {
    const repository: FileRepository | null = this.repository;
    const source: FileSource | null = this.source;
    if (repository === null || source === null) {
      return '';
    }
    try {
      return await repository.materializeToPath(source, candidate.entry);
    } catch (err) {
      Logger.warn('SubtitleManager', `物化字幕失败 ${candidate.entry.name}`);
      return '';
    }
  }

  private releaseLoads(): void {
    this.cues = [];
    if (this.sup !== null) {
      this.sup.release();
      this.sup = null;
    }
  }

  release(): void {
    this.disposed = true;
    this.loadToken++;
    this.releaseLoads();
    this.activeId = SubtitleIds.OFF;
    this.embedded = [];
    this.candidates = [];
    this.embeddedText.clear();
  }
}