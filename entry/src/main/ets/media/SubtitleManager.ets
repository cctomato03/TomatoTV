import { fileIo as fs, ReadOptions } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { FileEntry } from '../model/FileEntry';
import { PreviewKind } from '../model/FileKinds';
import { FileSource } from '../model/FileSource';
import { PlayableMedia } from '../data/fs/FileSystemClient';
import { FileRepository, TextDecoderUtil } from '../data/repo/FileRepository';
import { SubtitleIds, SubtitleKind, SubtitleOrigin, SubtitleTrackInfo } from './MediaTypes';
import { SubtitleCue, SubtitleParser } from './SubtitleParser';
import { SupSubtitle } from './SupSubtitle';
import { cancelExtraction, extractPgsAsync, extractTextAsync } from 'libffprobe.so';
import { Logger } from '../utils/Logger';

/** 外挂字幕候选（同目录同名 .srt/.vtt/.ass/.ssa/.sup，可带语言后缀） */
export interface SubtitleCandidate {
  id: number;
  entry: FileEntry;
  extension: string;
  kind: string;
  label: string;
  /** 用户从本地选择的字幕：直接使用该路径，不再回源下载 */
  localPath: string;
}

export class SubtitleLoadResult {
  static readonly OK: string = 'ok';
  static readonly UNSUPPORTED: string = 'unsupported';
  static readonly FAILED: string = 'failed';
}

type JobResolver = (result: string) => void;

const BITMAP_EXTENSIONS: string[] = ['sup'];
const ALL_EXTENSIONS: string[] = ['srt', 'vtt', 'ass', 'ssa', 'sup'];
const MAX_TEXT_BYTES: number = 8 * 1024 * 1024;
/** 内嵌 PGS 缓存上限（4K REMUX 的 PGS 轨通常几十 MB） */
const EMBEDDED_PGS_MAX_BYTES: number = 512 * 1024 * 1024;
/** 边扫描边读取的轮询间隔：既要尽快出首句，又不能把 UI 线程压满 */
const POLL_INTERVAL_MS: number = 400;
/** 单次轮询最多读取的增量字节数 */
const MAX_POLL_BYTES: number = 4 * 1024 * 1024;

/**
 * 一次内嵌字幕提取任务。
 *
 * native 的 extractTextAsync / extractPgsAsync 是整文件顺序扫描，4K REMUX 通过
 * SMB/WebDAV 转发时可能要扫几分钟。任务把结果写进唯一的 .part 文件，JS 侧轮询
 * 增量读取：先解析出已落盘的部分立即显示，扫完后再落成最终缓存。
 * 每次任务用独立的 .part 文件名——被取消的旧任务退出时会删除自己的输出文件，
 * 绝不能让旧任务删掉新任务的数据。
 */
class SubtitleLoadJob {
  token: number = 0;
  streamIndex: number = -1;
  bitmap: boolean = false;
  url: string = '';
  partPath: string = '';
  finalPath: string = '';
  aborted: boolean = false;
  /** native 调用已结束（成功或失败） */
  done: boolean = false;
  /** 已向 activate 的等待者兑现结果 */
  settled: boolean = false;
  /** >0 表示从该毫秒位置附近 seek 后开始扫描（窗口提取，产出不落最终缓存） */
  startMs: number = 0;
  /** native 返回值：完整 SRT 文本或 .sup 路径，失败为空串 */
  extractResult: string = '';
  /** 增量文件已读到的偏移 */
  fileOffset: number = 0;
  /** 上一次轮询剩下的不完整 SRT 块 */
  carry: Uint8Array = new Uint8Array(0);
  cues: SubtitleCue[] = [];
  sup: SupSubtitle | null = null;
  resolve: JobResolver | null = null;
}

/**
 * 统一字幕管理器：把"内嵌文本 / 内嵌 PGS / 外挂文本 / 外挂 SUP"收敛成同一套
 * SubtitleTrackInfo 列表与同一个选中 id。
 *
 * - 文本字幕（内嵌）：native demux 把字幕包抽成 SRT（不调用解码器），边扫描边
 *   写增量文件；本类轮询解析增量部分，首批字幕几秒内就能显示；
 * - 文本字幕（外挂）：本类按需读取、解码、解析成 cues，由页面按进度取文本；
 * - 图形字幕（外挂 .sup / 内嵌 PGS）：统一交给 SupSubtitle 栅格化，
 *   内嵌 PGS 由 native demux 抽成 .sup 记录流写入 .part 文件，SupSubtitle 渐进
 *   解析同一份文件，扫完整片后才改名为最终缓存。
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
  private jobs: SubtitleLoadJob[] = [];

  configure(repository: FileRepository, source: FileSource, playable: PlayableMedia,
    cacheDir: string, canvasWidth: number, canvasHeight: number): void {
    this.repository = repository;
    this.source = source;
    this.playable = playable;
    this.cacheDir = cacheDir;
    this.canvasWidth = canvasWidth;
    this.canvasHeight = canvasHeight;
    // 重新配置说明页面重新准备播放：允许复用本实例，并停掉上一部片子的扫描
    this.disposed = false;
    this.loadToken++;
    this.releaseLoads();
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
        label: label,
        localPath: ''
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

  /**
   * 把用户从本地选择的字幕文件加入候选轨（仅当前播放会话有效）。
   * 返回新轨信息；格式不支持时返回 null。
   */
  addLocalSubtitle(localPath: string, displayName: string): SubtitleTrackInfo | null {
    if (localPath.length === 0) {
      return null;
    }
    const dot: number = displayName.lastIndexOf('.');
    const extension: string = dot > 0 ? displayName.substring(dot + 1).toLowerCase() : '';
    if (ALL_EXTENSIONS.indexOf(extension) < 0) {
      return null;
    }
    // 同一个文件重复选择时直接复用
    for (const existing of this.candidates) {
      if (existing.localPath === localPath) {
        return {
          id: existing.id,
          label: existing.label,
          codec: existing.extension,
          kind: existing.kind,
          origin: SubtitleOrigin.EXTERNAL,
          supported: true
        };
      }
    }
    const kind: string = BITMAP_EXTENSIONS.indexOf(extension) >= 0 ? SubtitleKind.BITMAP : SubtitleKind.TEXT;
    const id: number = SubtitleIds.externalId(this.candidates.length);
    const label: string = `本地 · ${displayName}`;
    const candidate: SubtitleCandidate = {
      id: id,
      entry: {
        name: displayName,
        path: localPath,
        isDirectory: false,
        size: 0,
        lastModified: 0,
        mimeType: '',
        kind: PreviewKind.OTHER
      },
      extension: extension,
      kind: kind,
      label: label,
      localPath: localPath
    };
    this.candidates.push(candidate);
    Logger.info('SubtitleManager', `已添加本地字幕 ${displayName}`);
    return {
      id: id,
      label: label,
      codec: extension,
      kind: kind,
      origin: SubtitleOrigin.EXTERNAL,
      supported: true
    };
  }

  /**
   * 选中某条字幕并准备渲染资源；返回 SubtitleLoadResult。
   * startMs > 0 时内嵌字幕从该播放位置附近开始扫描（seek），
   * 避免大文件每次都从头整文件扫描导致字幕迟迟不出现、并抢占播放带宽。
   */
  async activate(id: number, startMs: number = 0): Promise<string> {
    this.loadToken++;
    const token: number = this.loadToken;
    // 先取消旧任务再启动新任务：native 线程池只有 4 个 worker，
    // 不取消的旧扫描会把新任务饿死（正是"字幕准备中"卡死的根源）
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
    const fromMs: number = startMs > 0 ? Math.max(0, startMs - 5000) : 0;
    if (track.kind === SubtitleKind.TEXT) {
      return await this.loadEmbeddedText(id, token, fromMs);
    }
    if (!track.supported) {
      return SubtitleLoadResult.UNSUPPORTED;
    }
    return await this.loadEmbeddedPgs(id, token, fromMs);
  }

  /**
   * 后台预加载外挂字幕：先把新字幕完整读入内存/解析完成，成功后再切换当前字幕，
   * 加载期间旧的文本/图形字幕继续显示，视频播放完全不受影响。
   * 只有外挂字幕走这里（内嵌字幕由 mpv 直接切换）。
   */
  async prepareExternal(id: number): Promise<string> {
    this.loadToken++;
    const token: number = this.loadToken;
    // 不调用 cancelExtraction：外挂字幕加载不涉及 native 扫描，
    // 避免切换字幕时去打断任何正在进行的后台字幕任务而影响播放。
    if (!SubtitleIds.isExternal(id)) {
      return SubtitleLoadResult.FAILED;
    }
    const candidate: SubtitleCandidate | null = this.findCandidate(id);
    if (candidate === null) {
      return SubtitleLoadResult.FAILED;
    }
    if (candidate.kind === SubtitleKind.BITMAP) {
      return await this.prepareExternalBitmap(candidate, token);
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
      if (cues.length === 0) {
        return SubtitleLoadResult.FAILED;
      }
      this.commitText(id, cues);
      Logger.info('SubtitleManager', `外挂字幕后台就绪 ${candidate.entry.name} ${cues.length} 条`);
      return SubtitleLoadResult.OK;
    } catch (err) {
      Logger.warn('SubtitleManager', `后台读取外挂字幕失败 ${candidate.entry.name}`);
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

  private async prepareExternalBitmap(candidate: SubtitleCandidate, token: number): Promise<string> {
    const localPath: string = await this.materialize(candidate);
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
    this.commitBitmap(candidate.id, sup);
    Logger.info('SubtitleManager', `PGS 字幕后台就绪 ${localPath}`);
    return SubtitleLoadResult.OK;
  }

  /** 切换到文本字幕（提交后才影响页面正在显示的字幕） */
  private commitText(id: number, cues: SubtitleCue[]): void {
    if (this.sup !== null) {
      this.sup.release();
      this.sup = null;
    }
    this.cues = cues;
    this.activeId = id;
  }

  /** 切换到图形字幕（提交后才影响页面正在显示的字幕） */
  private commitBitmap(id: number, sup: SupSubtitle): void {
    if (this.sup !== null && this.sup !== sup) {
      this.sup.release();
    }
    this.cues = [];
    this.sup = sup;
    this.activeId = id;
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

  // ------------------------------------------------------------------
  // 内嵌文本：native 只做 demux（不调用解码器），边扫描边写增量 SRT
  // ------------------------------------------------------------------

  private async loadEmbeddedText(streamIndex: number, token: number,
    startMs: number = 0): Promise<string> {
    // startMs>0 是"从当前播放位置开始的窗口提取"，只产出局部 cues，不能复用/写入整片缓存
    if (startMs <= 0) {
      const cached: SubtitleCue[] | undefined = this.embeddedText.get(streamIndex);
      if (cached !== undefined && cached.length > 0) {
        this.cues = cached;
        Logger.info('SubtitleManager', `复用内嵌文本字幕缓存 stream=${streamIndex} ${cached.length} 条`);
        return SubtitleLoadResult.OK;
      }
    }
    const playable: PlayableMedia | null = this.playable;
    if (playable === null) {
      return SubtitleLoadResult.FAILED;
    }
    const url: string = playable.url.length > 0 ? playable.url : playable.path;
    if (url.length === 0) {
      return SubtitleLoadResult.FAILED;
    }
    const dir: string = this.ensureSubtitleDir();
    if (dir.length === 0) {
      // 没有缓存目录就无法边扫描边读，退回整文件扫描（旧行为）
      return await this.loadEmbeddedTextDirect(url, streamIndex, token, startMs);
    }
    const key: string = await SubtitleManager.cacheKey(url);
    if (token !== this.loadToken || this.disposed) {
      return SubtitleLoadResult.FAILED;
    }
    const finalPath: string = `${dir}/text-${key}-${streamIndex}.srt`;
    if (startMs <= 0) {
      // 只有整片扫描成功才会改名到 finalPath，所以文件存在即代表完整
      const reused: SubtitleCue[] | null = this.readCachedText(finalPath);
      if (reused !== null) {
        this.cues = reused;
        this.embeddedText.set(streamIndex, reused);
        Logger.info('SubtitleManager', `复用内嵌文本字幕缓存 stream=${streamIndex} ${reused.length} 条`);
        return SubtitleLoadResult.OK;
      }
    }
    const job: SubtitleLoadJob = this.createJob(token, streamIndex, false, url, finalPath, startMs);
    return await this.startJob(job);
  }

  /** 无缓存目录时的兜底：整文件扫描后一次性解析 */
  private async loadEmbeddedTextDirect(url: string, streamIndex: number, token: number,
    startMs: number = 0): Promise<string> {
    let srt: string = '';
    try {
      srt = await extractTextAsync(url, streamIndex, '', startMs > 0 ? startMs : 0);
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

  /** 读取已完成的文本缓存；不存在/超限/解析为空都返回 null */
  private readCachedText(path: string): SubtitleCue[] | null {
    let size: number = 0;
    try {
      size = fs.statSync(path).size;
    } catch (err) {
      return null;
    }
    if (size <= 0 || size > MAX_TEXT_BYTES) {
      return null;
    }
    let file: fs.File | null = null;
    try {
      file = fs.openSync(path, fs.OpenMode.READ_ONLY);
      const buffer: ArrayBuffer = new ArrayBuffer(size);
      const read: number = fs.readSync(file.fd, buffer);
      if (read <= 0) {
        return null;
      }
      const actual: ArrayBuffer = read < size ? buffer.slice(0, read) : buffer;
      const content: string = TextDecoderUtil.decode(actual);
      const cues: SubtitleCue[] = SubtitleParser.parse(content, 'srt');
      return cues.length > 0 ? cues : null;
    } catch (err) {
      return null;
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (err) {
          Logger.debug('SubtitleManager', '关闭字幕缓存失败');
        }
      }
    }
  }

  private async runTextJob(job: SubtitleLoadJob): Promise<void> {
    try {
      extractTextAsync(job.url, job.streamIndex, job.partPath, job.startMs)
        .then((value: string) => {
          job.extractResult = value;
          job.done = true;
        })
        .catch((err: Error) => {
          job.done = true;
          Logger.warn('SubtitleManager', `内嵌文本字幕提取异常 stream=${job.streamIndex} ${err.message}`);
        });
    } catch (err) {
      job.done = true;
      Logger.warn('SubtitleManager', `内嵌文本字幕提取启动失败 stream=${job.streamIndex}`);
    }
    while (!job.done) {
      if (this.jobObsolete(job)) {
        this.abandonJob(job, '文本');
        return;
      }
      this.pollTextJob(job);
      if (job.done) {
        break;
      }
      await SubtitleManager.delay(POLL_INTERVAL_MS);
    }
    if (this.jobObsolete(job)) {
      this.abandonJob(job, '文本');
      return;
    }
    // 扫描结束：以 native 返回的完整 SRT 为准（增量文件只是用于先显示）
    const full: string = job.extractResult;
    if (full.length === 0) {
      this.removeFile(job.partPath);
      if (!job.settled) {
        this.settleJob(job, SubtitleLoadResult.FAILED);
        Logger.warn('SubtitleManager', `内嵌文本字幕未提取到数据 stream=${job.streamIndex}`);
      }
      return;
    }
    const cues: SubtitleCue[] = SubtitleParser.parse(full, 'srt');
    if (cues.length === 0) {
      this.removeFile(job.partPath);
      if (!job.settled) {
        this.settleJob(job, SubtitleLoadResult.FAILED);
        Logger.warn('SubtitleManager', `内嵌文本字幕解析为空 stream=${job.streamIndex}`);
      }
      return;
    }
    this.cues = cues;
    if (job.startMs <= 0) {
      // 只有从头开始的整片扫描结果才可作为整片缓存复用
      this.embeddedText.set(job.streamIndex, cues);
    }
    if (!job.settled) {
      this.settleJob(job, SubtitleLoadResult.OK);
    }
    // 整片扫描完成才落成最终缓存；窗口提取/半成品绝不改名
    if (job.startMs <= 0) {
      this.renameFile(job.partPath, job.finalPath);
    } else {
      this.removeFile(job.partPath);
    }
    Logger.info('SubtitleManager',
      `内嵌文本字幕就绪 stream=${job.streamIndex} ${cues.length} 条${job.startMs > 0 ? ` @${job.startMs}ms` : ''}`);
  }

  /** 同步读取增量 SRT 中已经完整写出的块，解析后立即替换当前 cues */
  private pollTextJob(job: SubtitleLoadJob): void {
    let size: number = 0;
    try {
      size = fs.statSync(job.partPath).size;
    } catch (err) {
      return;
    }
    if (size <= job.fileOffset) {
      return;
    }
    const want: number = Math.min(size - job.fileOffset, MAX_POLL_BYTES);
    if (want <= 0) {
      return;
    }
    const buffer: ArrayBuffer = new ArrayBuffer(want);
    let read: number = 0;
    let file: fs.File | null = null;
    try {
      file = fs.openSync(job.partPath, fs.OpenMode.READ_ONLY);
      const options: ReadOptions = { offset: job.fileOffset, length: want };
      read = fs.readSync(file.fd, buffer, options);
    } catch (err) {
      Logger.warn('SubtitleManager', `读取增量字幕失败 stream=${job.streamIndex}`);
      return;
    } finally {
      if (file !== null) {
        try {
          fs.closeSync(file);
        } catch (err) {
          Logger.debug('SubtitleManager', '关闭增量字幕失败');
        }
      }
    }
    if (read <= 0) {
      return;
    }
    job.fileOffset += read;
    const fresh: Uint8Array = read === want ? new Uint8Array(buffer) : new Uint8Array(buffer.slice(0, read));
    const merged: Uint8Array = new Uint8Array(job.carry.length + fresh.length);
    merged.set(job.carry, 0);
    merged.set(fresh, job.carry.length);
    // SRT 块以空行分隔；只解析最后一个完整空行之前的内容，剩余部分留到下次
    let cut: number = -1;
    for (let i = merged.length - 2; i >= 0; i--) {
      if (merged[i] === 0x0A && merged[i + 1] === 0x0A) {
        cut = i + 2;
        break;
      }
    }
    if (cut < 0) {
      job.carry = merged;
      return;
    }
    job.carry = merged.slice(cut);
    // 必须 slice 成独立缓冲区：decodeWith 解码的是整个 ArrayBuffer
    const complete: Uint8Array = merged.slice(0, cut);
    const text: string = TextDecoderUtil.decodeWith(complete.buffer as ArrayBuffer, 'utf-8');
    if (text.length === 0) {
      return;
    }
    const parsed: SubtitleCue[] = SubtitleParser.parse(text, 'srt');
    if (parsed.length === 0) {
      return;
    }
    for (const cue of parsed) {
      job.cues.push(cue);
    }
    job.cues.sort((a: SubtitleCue, b: SubtitleCue): number => a.startMs - b.startMs);
    if (this.jobObsolete(job)) {
      return;
    }
    // 与任务共享同一个数组：后续追加会直接反映到页面的 textAt
    this.cues = job.cues;
    if (!job.settled) {
      this.settleJob(job, SubtitleLoadResult.OK);
      Logger.info('SubtitleManager', `内嵌文本字幕首批就绪 stream=${job.streamIndex} ${job.cues.length} 条`);
    }
  }

  // ------------------------------------------------------------------
  // 内嵌 PGS：native 只做 demux，把字幕包重排成 .sup 记录流，渐进解析
  // ------------------------------------------------------------------

  private async loadEmbeddedPgs(streamIndex: number, token: number,
    startMs: number = 0): Promise<string> {
    const playable: PlayableMedia | null = this.playable;
    if (playable === null) {
      return SubtitleLoadResult.FAILED;
    }
    const url: string = playable.url.length > 0 ? playable.url : playable.path;
    if (url.length === 0) {
      return SubtitleLoadResult.FAILED;
    }
    const dir: string = this.ensureSubtitleDir();
    if (dir.length === 0) {
      Logger.warn('SubtitleManager', '缺少 cacheDir，无法缓存内嵌 PGS');
      return SubtitleLoadResult.FAILED;
    }
    // 缓存按片源区分：同一部片的不同 PGS 流（中字/英字）绝不能共用同一个文件名，
    // 否则先抽的那条会被当成另一条的缓存直接复用；截断的路径部分也可能撞名。
    // v2 前缀：旧版本直接把半成品写进最终路径，可能留下被误当完整的截断文件。
    const key: string = await SubtitleManager.cacheKey(url);
    if (token !== this.loadToken || this.disposed) {
      return SubtitleLoadResult.FAILED;
    }
    const finalPath: string = `${dir}/pgs-v2-${key}-${streamIndex}.sup`;
    if (startMs <= 0) {
      let cached: number = 0;
      try {
        cached = fs.statSync(finalPath).size;
      } catch (err) {
        cached = 0;
      }
      if (cached > 0 && cached <= EMBEDDED_PGS_MAX_BYTES) {
        Logger.info('SubtitleManager', `复用内嵌 PGS 缓存 ${finalPath}`);
        const reused: string = await this.openSupFile(async (): Promise<string> => finalPath, token);
        if (reused === SubtitleLoadResult.OK) {
          return reused;
        }
        if (token !== this.loadToken || this.disposed) {
          return SubtitleLoadResult.FAILED;
        }
        Logger.warn('SubtitleManager', '内嵌 PGS 缓存不可用，重新提取');
        this.removeFile(finalPath);
      } else if (cached > EMBEDDED_PGS_MAX_BYTES) {
        this.removeFile(finalPath);
      }
    }
    const job: SubtitleLoadJob = this.createJob(token, streamIndex, true, url, finalPath, startMs);
    return await this.startJob(job);
  }

  private async runPgsJob(job: SubtitleLoadJob): Promise<void> {
    try {
      extractPgsAsync(job.url, job.partPath, job.streamIndex, job.startMs)
        .then((value: string) => {
          job.extractResult = value;
          job.done = true;
        })
        .catch((err: Error) => {
          job.done = true;
          Logger.warn('SubtitleManager', `内嵌 PGS 提取异常 stream=${job.streamIndex} ${err.message}`);
        });
    } catch (err) {
      job.done = true;
      Logger.warn('SubtitleManager', `内嵌 PGS 提取启动失败 stream=${job.streamIndex}`);
    }
    while (!job.done) {
      if (this.jobObsolete(job)) {
        this.abandonJob(job, ' PGS ');
        return;
      }
      await this.pollPgsJob(job);
      if (job.done) {
        break;
      }
      await SubtitleManager.delay(POLL_INTERVAL_MS);
    }
    if (this.jobObsolete(job)) {
      this.abandonJob(job, ' PGS ');
      return;
    }
    let sup: SupSubtitle | null = job.sup;
    if (sup === null && job.extractResult.length > 0) {
      sup = this.attachSupParser(job);
      job.sup = sup;
    }
    if (sup !== null) {
      // 收尾：把 native 已完成写入的记录全部纳入，之后不再做渐进限制
      await sup.syncFromFile();
      if (sup.isReleased()) {
        return;
      }
      sup.setProgressive(false);
    }
    if (this.jobObsolete(job)) {
      this.abandonJob(job, ' PGS ');
      return;
    }
    const extracted: string = job.extractResult;
    if (extracted.length === 0) {
      // 扫描失败（超时/取消/网络中断）：已经解析到的帧仍然可用，保留显示
      this.removeFile(job.partPath);
      if (!job.settled) {
        if (sup !== null && sup.hasContent()) {
          this.sup = sup;
          this.settleJob(job, SubtitleLoadResult.OK);
        } else {
          this.releaseJobSup(job);
          this.settleJob(job, SubtitleLoadResult.FAILED);
          Logger.warn('SubtitleManager', `内嵌 PGS 未提取到数据 stream=${job.streamIndex}`);
        }
      }
      return;
    }
    if (sup === null || !sup.hasContent()) {
      Logger.warn('SubtitleManager', `内嵌 PGS 解析为空 stream=${job.streamIndex}`);
      this.releaseJobSup(job);
      this.removeFile(job.partPath);
      this.settleJob(job, SubtitleLoadResult.FAILED);
      return;
    }
    if (!job.settled) {
      this.sup = sup;
      this.settleJob(job, SubtitleLoadResult.OK);
    }
    // 整片扫描完成才落成最终缓存；窗口提取/半成品绝不改名，避免下次误当完整缓存复用
    if (job.startMs <= 0) {
      this.renameFile(job.partPath, job.finalPath);
    } else {
      this.removeFile(job.partPath);
    }
    Logger.info('SubtitleManager',
      `内嵌 PGS 字幕就绪 stream=${job.streamIndex}${job.startMs > 0 ? ` @${job.startMs}ms` : ''}`);
  }

  /** 增量解析 .part 里的 PGS 记录；解析出第一帧可显示画面后立即兑现 activate */
  private async pollPgsJob(job: SubtitleLoadJob): Promise<void> {
    let sup: SupSubtitle | null = job.sup;
    if (sup === null) {
      let size: number = 0;
      try {
        size = fs.statSync(job.partPath).size;
      } catch (err) {
        return;
      }
      if (size <= 0) {
        return;
      }
      sup = this.attachSupParser(job);
      job.sup = sup;
      if (sup === null) {
        return;
      }
    }
    await sup.syncFromFile();
    if (sup.isReleased() || this.jobObsolete(job)) {
      return;
    }
    if (!job.settled && sup.hasContent()) {
      this.sup = sup;
      this.settleJob(job, SubtitleLoadResult.OK);
      Logger.info('SubtitleManager', `内嵌 PGS 首批画面就绪 stream=${job.streamIndex}`);
    }
  }

  /** 接管 .part 文件 fd，交给渐进解析器（fd 所有权转交，由 SupSubtitle 关闭） */
  private attachSupParser(job: SubtitleLoadJob): SupSubtitle | null {
    let file: fs.File | null = null;
    try {
      file = fs.openSync(job.partPath, fs.OpenMode.READ_ONLY);
    } catch (err) {
      Logger.warn('SubtitleManager', `打开 PGS 半成品失败 ${job.partPath}`);
      return null;
    }
    const sup: SupSubtitle = SupSubtitle.create(file.fd, this.canvasWidth, this.canvasHeight);
    sup.setProgressive(true);
    return sup;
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
    // 本地选择的字幕已经是可读路径，直接使用
    if (candidate.localPath.length > 0) {
      return candidate.localPath;
    }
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

  // ------------------------------------------------------------------
  // 任务调度与缓存文件
  // ------------------------------------------------------------------

  private createJob(token: number, streamIndex: number, bitmap: boolean, url: string,
    finalPath: string, startMs: number = 0): SubtitleLoadJob {
    const job: SubtitleLoadJob = new SubtitleLoadJob();
    job.token = token;
    job.streamIndex = streamIndex;
    job.bitmap = bitmap;
    job.url = url;
    job.finalPath = finalPath;
    job.startMs = startMs > 0 ? startMs : 0;
    // 每次任务独立文件名：旧任务被取消时 native 会删除自己的输出，
    // 若复用同一个路径就会误删新任务刚写的数据
    job.partPath = `${finalPath}.${token}-${Date.now()}.part`;
    return job;
  }

  private startJob(job: SubtitleLoadJob): Promise<string> {
    const promise: Promise<string> = new Promise<string>((resolve: JobResolver) => {
      job.resolve = resolve;
    });
    this.jobs.push(job);
    const run: Promise<void> = job.bitmap ? this.runPgsJob(job) : this.runTextJob(job);
    run.then(() => {
      // 兜底：任务正常返回却没有兑现结果时按失败处理，避免页面一直"字幕准备中"
      if (!job.settled) {
        Logger.warn('SubtitleManager', `内嵌字幕任务未产出结果 stream=${job.streamIndex}`);
        this.settleJob(job, SubtitleLoadResult.FAILED);
      }
      this.forgetJob(job);
    }).catch((err: Error) => {
      Logger.warn('SubtitleManager', `内嵌字幕任务异常 stream=${job.streamIndex} ${err.message}`);
      this.releaseJobSup(job);
      this.settleJob(job, SubtitleLoadResult.FAILED);
      this.forgetJob(job);
    });
    return promise;
  }

  private jobObsolete(job: SubtitleLoadJob): boolean {
    return job.aborted || this.disposed || job.token !== this.loadToken;
  }

  private settleJob(job: SubtitleLoadJob, result: string): void {
    if (job.settled) {
      return;
    }
    job.settled = true;
    const resolve: JobResolver | null = job.resolve;
    job.resolve = null;
    if (resolve !== null) {
      resolve(result);
    }
  }

  private abandonJob(job: SubtitleLoadJob, label: string): void {
    this.releaseJobSup(job);
    this.removeFile(job.partPath);
    this.settleJob(job, SubtitleLoadResult.FAILED);
    Logger.info('SubtitleManager', `内嵌${label}字幕加载已取消 stream=${job.streamIndex}`);
  }

  private releaseJobSup(job: SubtitleLoadJob): void {
    const sup: SupSubtitle | null = job.sup;
    job.sup = null;
    if (sup !== null) {
      sup.release();
    }
  }

  private forgetJob(job: SubtitleLoadJob): void {
    const index: number = this.jobs.indexOf(job);
    if (index >= 0) {
      this.jobs.splice(index, 1);
    }
  }

  private ensureSubtitleDir(): string {
    if (this.cacheDir.length === 0) {
      return '';
    }
    const dir: string = `${this.cacheDir}/subtitles`;
    try {
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
      return dir;
    } catch (err) {
      Logger.warn('SubtitleManager', '创建字幕缓存目录失败');
      return '';
    }
  }

  private removeFile(path: string): void {
    if (path.length === 0) {
      return;
    }
    try {
      fs.unlinkSync(path);
    } catch (err) {
      // 文件不存在或已被 native 删除，忽略
    }
  }

  private renameFile(from: string, to: string): void {
    if (from.length === 0 || to.length === 0 || from === to) {
      return;
    }
    try {
      fs.renameSync(from, to);
    } catch (err) {
      Logger.warn('SubtitleManager', `字幕缓存落盘失败 ${to}`);
    }
  }

  private static delay(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, ms);
    });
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

  /** 只取消在跑的后台任务，保留当前正在显示的字幕（后台预加载时使用） */
  private cancelPendingJobs(): void {
    // 先让 native 停掉所有在跑的扫描：旧任务不退出会占满 libuv 线程池，
    // 新任务的 avformat_open_input 排队永远轮不到，表现就是"字幕准备中"卡死
    try {
      cancelExtraction();
    } catch (err) {
      Logger.warn('SubtitleManager', '取消字幕提取失败');
    }
    const jobs: SubtitleLoadJob[] = this.jobs;
    this.jobs = [];
    for (const job of jobs) {
      job.aborted = true;
      this.releaseJobSup(job);
      this.removeFile(job.partPath);
      this.settleJob(job, SubtitleLoadResult.FAILED);
    }
  }

  private releaseLoads(): void {
    this.cancelPendingJobs();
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
