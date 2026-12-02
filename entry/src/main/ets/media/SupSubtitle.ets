import { image } from '@kit.ImageKit';
import { fileIo as fs, ReadOptions } from '@kit.CoreFileKit';
import { Logger } from '../utils/Logger';

/** PGS 图形字幕的一个可见图层（一个 PCS 最多两个对象） */
export interface PgsOverlayLayer {
  pixelMap: image.PixelMap;
  /** 相对视频画面的百分比坐标（0~1） */
  xPct: number;
  yPct: number;
  wPct: number;
  hPct: number;
  layerKey: string;
}

export interface PgsOverlayFrame {
  displayIndex: number;
  layers: PgsOverlayLayer[];
}

/** .sup 文件中一段连续的 RLE 数据（首次 ODS / 后续 ODS 续传） */
interface PgsRange {
  offset: number;
  length: number;
}

interface PgsObjectState {
  width: number;
  height: number;
  ranges: PgsRange[];
  /** 按对象数据长度尚未补齐的 RLE 字节数 */
  remaining: number;
}

interface PgsRef {
  objectId: number;
  x: number;
  y: number;
}

/** 某个 END 时刻的对象摆放快照（RLE 数据仍留在文件里，按需读取） */
interface PgsPlacedObject {
  objectId: number;
  x: number;
  y: number;
  width: number;
  height: number;
  ranges: PgsRange[];
}

/** 一帧字幕：从 startMs 起显示，直到下一帧的 startMs；空白帧用于清除 */
interface PgsDisplay {
  startMs: number;
  canvasWidth: number;
  canvasHeight: number;
  /** 调色板快照（不可变引用，后续 PDS 更新会生成新数组） */
  palette: Uint8Array | null;
  objects: PgsPlacedObject[];
}

const PGS_SEGMENT_PDS: number = 0x14;
const PGS_SEGMENT_ODS: number = 0x15;
const PGS_SEGMENT_PCS: number = 0x16;
const PGS_SEGMENT_WDS: number = 0x17;
const PGS_SEGMENT_END: number = 0x80;

/** .sup 记录头："PG" + PTS(4) + DTS(4) + 段类型(1) + 段长度(2) */
const SUP_PGS_MAGIC: number = 0x5047;
const RECORD_HEADER_BYTES: number = 13;

const READ_CACHE_BYTES: number = 512 * 1024;
const PCS_PREFIX_BYTES: number = 64;
const PDS_PREFIX_BYTES: number = 1282;

const MAX_EPOCH_PALETTES: number = 8;
const MAX_EPOCH_OBJECTS: number = 64;
const MAX_OBJECT_REFS: number = 2;
const MAX_CACHED_FRAMES: number = 3;
const MAX_LAYER_PIXELS: number = 4 * 1024 * 1024;
const MAX_RLE_BYTES: number = 8 * 1024 * 1024;
// 每解析这么多条记录让出一次事件循环：既保证加载动画流畅，又避免大文件解析过慢
const PARSE_YIELD_RECORDS: number = 512;
// 渐进解析（文件仍在写入）时，扫到的最新字幕帧落后播放进度超过该值就先不显示：
// 扫描刚开始时只有影片开头的帧，继续挂在画面上会造成严重不同步
const PGS_PROGRESSIVE_LAG_MS: number = 60 * 1000;

const BT601_R_CR: number = 1634;
const BT601_G_CB: number = 401;
const BT601_G_CR: number = 832;
const BT601_B_CB: number = 2066;
const BT709_R_CR: number = 1836;
const BT709_G_CB: number = 218;
const BT709_G_CR: number = 546;
const BT709_B_CB: number = 2163;
const Y_SCALE: number = 1192;

/**
 * 外挂 .sup（HDMV PGS 图形字幕）解析与按需栅格化。
 *
 * 解析阶段只记录每条 RLE 在文件中的偏移与对象摆放/调色板快照，不保留像素数据；
 * 播放到某一帧时再按需读取对应对象、解码 RLE、生成透明 PixelMap 图层，
 * 由页面叠加在视频画面之上。这样 4K 高码率片源的几十 MB 字幕文件也不会常驻内存。
 *
 * 解析规则对齐 FFmpeg pgssubdec.c / supdec.c：
 * - .sup 记录头 13 字节，段类型在偏移 10，段长度在偏移 11（大端）；
 * - PDS/PCS/ODS 的边界与非法数据处理方式保持一致（损坏数据只丢弃对应帧/对象）；
 * - 调色板按 BT.709（画布高度 >576 或未知）或 BT.601 转 RGB，并预乘 alpha。
 */
export class SupSubtitle {
  private fd: number;
  private released: boolean = false;
  private cacheBuffer: ArrayBuffer;
  private cacheView: Uint8Array;
  private cacheStart: number = 0;
  private cacheLength: number = 0;

  private displays: PgsDisplay[] = [];
  private canvasWidth: number = 0;
  private canvasHeight: number = 0;

  private objectMap: Map<number, PgsObjectState> = new Map<number, PgsObjectState>();
  private paletteMap: Map<number, Uint8Array> = new Map<number, Uint8Array>();

  private hasPcs: boolean = false;
  private pcsPaletteId: number = 0;
  private pcsRefs: PgsRef[] = [];
  /** 最近一个 PCS 段的时间戳（毫秒）。与 FFmpeg 一致：帧起点取 PCS 的 PTS，而不是 END 的 PTS */
  private pcsStartMs: number = -1;

  private frames: Map<number, PgsOverlayFrame> = new Map<number, PgsOverlayFrame>();
  private frameOrder: number[] = [];
  private frameSeq: number = 0;
  private lastRequested: number = -1;
  private lastDisplayed: number = -1;

  /** 渐进解析：.sup 文件仍在被 native 追加写入，可反复 syncFromFile 增量解析 */
  private progressive: boolean = false;
  /** 下一条待解析记录的文件偏移（只提交完整记录，保证追加写入期间状态一致） */
  private parseOffset: number = 0;
  private recordCount: number = 0;
  /** 遇到非法记录头：停止继续解析，但已解析出的帧仍然可用 */
  private broken: boolean = false;

  constructor(fd: number, fallbackWidth: number, fallbackHeight: number) {
    this.fd = fd;
    this.cacheBuffer = new ArrayBuffer(READ_CACHE_BYTES);
    this.cacheView = new Uint8Array(this.cacheBuffer);
    // PCS 之前的 ODS/PDS 校验用视频尺寸兜底；正常流里 PCS 一定最先到达并覆盖
    if (fallbackWidth > 0 && fallbackHeight > 0) {
      this.canvasWidth = fallbackWidth;
      this.canvasHeight = fallbackHeight;
    }
  }

  /**
   * 接管 fd 但不解析：供渐进模式使用（文件仍在写入）。
   * 调用方负责反复调用 syncFromFile 增量解析，并在结束时 release。
   */
  static create(fd: number, fallbackWidth: number, fallbackHeight: number): SupSubtitle {
    return new SupSubtitle(fd, fallbackWidth, fallbackHeight);
  }

  /** 接管 fd（成功或失败都会关闭），解析失败返回 null */
  static async open(fd: number, fallbackWidth: number, fallbackHeight: number): Promise<SupSubtitle | null> {
    const parser: SupSubtitle = new SupSubtitle(fd, fallbackWidth, fallbackHeight);
    let ok: boolean = false;
    try {
      ok = await parser.parseAll();
    } catch (err) {
      Logger.warn('SupSubtitle', `解析 .sup 异常: ${(err as Error).message}`);
    }
    if (!ok || parser.displays.length === 0) {
      if (!ok) {
        Logger.warn('SupSubtitle', '未解析到可用的 PGS 字幕帧');
      }
      parser.release();
      return null;
    }
    Logger.info('SupSubtitle',
      `PGS 字幕就绪 帧数=${parser.displays.length} 画布=${parser.canvasWidth}x${parser.canvasHeight}`);
    return parser;
  }

  /** 文件仍在增长时置 true：只解析已完整落盘的记录，并限制显示明显落后的旧帧 */
  setProgressive(enabled: boolean): void {
    this.progressive = enabled;
  }

  isReleased(): boolean {
    return this.released;
  }

  /** 是否已解析到至少一帧真正可显示的字幕（空白清除帧不算） */
  hasContent(): boolean {
    for (const display of this.displays) {
      if (display.palette !== null && display.objects.length > 0) {
        return true;
      }
    }
    return false;
  }

  /**
   * 从上次停下的位置继续读取并解析 .sup 记录，可反复调用。
   * 只有整条记录（13 字节头 + 段数据末字节）都已存在于文件中才提交解析状态，
   * 因此 native 仍在追加写入时调用不会把半条记录解析坏。
   */
  async syncFromFile(): Promise<boolean> {
    return await this.parseRecords();
  }

  /** 当前时刻应显示的帧序号；-1 表示无字幕（含空白帧） */
  visibleIndexAt(positionMs: number): number {
    const index: number = this.indexAt(positionMs);
    if (index < 0) {
      return -1;
    }
    const display: PgsDisplay = this.displays[index];
    if (display.palette === null || display.objects.length === 0) {
      return -1;
    }
    return index;
  }

  /**
   * 取得某帧的像素图层。返回 null 表示该帧没有可显示对象；
   * layers 为空数组表示这是一帧空白字幕，应清除上一帧。
   */
  async frameAt(positionMs: number): Promise<PgsOverlayFrame | null> {
    if (this.released) {
      return null;
    }
    const index: number = this.indexAt(positionMs);
    if (index < 0) {
      return null;
    }
    this.lastRequested = index;
    const cached: PgsOverlayFrame | undefined = this.frames.get(index);
    if (cached !== undefined) {
      return cached;
    }
    const rendered: PgsOverlayFrame | null = await this.renderDisplay(index);
    if (rendered === null) {
      return null;
    }
    return this.cacheFrame(index, rendered);
  }

  /** 页面真正把某帧挂到界面上时调用，避免缓存淘汰释放正在显示的 PixelMap */
  markDisplayed(index: number): void {
    this.lastDisplayed = index;
  }

  /** 关闭文件并释放所有缓存图层（幂等） */
  release(): void {
    if (this.released) {
      return;
    }
    this.released = true;
    try {
      fs.closeSync(this.fd);
    } catch (err) {
      Logger.warn('SupSubtitle', `关闭 .sup 句柄失败: ${(err as Error).message}`);
    }
    this.frames.forEach((frame: PgsOverlayFrame) => {
      SupSubtitle.releaseFrame(frame);
    });
    this.frames.clear();
    this.frameOrder = [];
    this.displays = [];
    this.objectMap.clear();
    this.paletteMap.clear();
    this.pcsRefs = [];
  }

  // ------------------------------------------------------------------
  // .sup 解析
  // ------------------------------------------------------------------

  /**
   * 增量解析循环：从 parseOffset 起逐条读取记录。
   * 记录不完整（文件还没写到）时直接返回，等下一次 syncFromFile；
   * 返回 true 表示本次调用正常结束，false 表示解析器已释放。
   */
  private async parseRecords(): Promise<boolean> {
    const header: Uint8Array = new Uint8Array(RECORD_HEADER_BYTES);
    const tail: Uint8Array = new Uint8Array(1);
    let records: number = 0;
    while (!this.released && !this.broken) {
      const offset: number = this.parseOffset;
      if (!this.readInto(offset, RECORD_HEADER_BYTES, header, 0)) {
        return true;
      }
      const magic: number = SupSubtitle.be16(header, 0);
      if (magic !== SUP_PGS_MAGIC) {
        if (this.recordCount === 0) {
          Logger.warn('SupSubtitle', `非法 .sup 文件头: 0x${magic.toString(16)}`);
        }
        this.broken = true;
        return true;
      }
      const pts: number = SupSubtitle.be32(header, 2);
      const segmentType: number = header[10];
      const segmentLength: number = SupSubtitle.be16(header, 11);
      const payloadOffset: number = offset + RECORD_HEADER_BYTES;
      const recordEnd: number = payloadOffset + segmentLength;
      // 整条记录必须已完整落盘才能动解析状态：末字节可读即证明记录完整
      //（native 严格顺序追加，已写入的字节永远是文件前缀）
      if (!this.readInto(recordEnd - 1, 1, tail, 0)) {
        return true;
      }
      const startMs: number = Math.round(pts / 90);

      if (segmentType === PGS_SEGMENT_PCS) {
        this.parsePcs(payloadOffset, segmentLength, startMs);
      } else if (segmentType === PGS_SEGMENT_PDS) {
        this.parsePds(payloadOffset, segmentLength);
      } else if (segmentType === PGS_SEGMENT_ODS) {
        this.parseOds(payloadOffset, segmentLength);
      } else if (segmentType === PGS_SEGMENT_END) {
        this.parseEnd(startMs);
      }
      // WDS 与未知段直接跳过

      this.parseOffset = recordEnd;
      this.recordCount++;
      records++;
      if ((records % PARSE_YIELD_RECORDS) === 0) {
        await this.yieldToUi();
      }
    }
    return !this.released;
  }

  private async parseAll(): Promise<boolean> {
    await this.parseRecords();
    // 末尾的非法/截断数据不否定已解析出的帧（与旧的一次性解析行为一致）
    return this.recordCount > 0 && this.displays.length > 0;
  }

  /** PCS：画布尺寸、调色板 id 与对象摆放 */
  private parsePcs(payloadOffset: number, payloadLength: number, startMs: number): void {
    // 与 FFmpeg 一致：PCS 一到达就记录其 PTS，END 时用它作为帧起点
    this.pcsStartMs = startMs;
    if (payloadLength < 11) {
      this.hasPcs = false;
      return;
    }
    const want: number = Math.min(payloadLength, PCS_PREFIX_BYTES);
    const prefix: Uint8Array | null = this.readPrefix(payloadOffset, want);
    if (prefix === null || prefix.length < 11) {
      this.hasPcs = false;
      return;
    }
    const width: number = SupSubtitle.be16(prefix, 0);
    const height: number = SupSubtitle.be16(prefix, 2);
    if (width <= 0 || height <= 0) {
      this.hasPcs = false;
      return;
    }
    this.canvasWidth = width;
    this.canvasHeight = height;

    // composition_state 非 0 表示新 epoch，之前定义的调色板与对象全部失效
    const state: number = prefix[7] >> 6;
    if (state !== 0) {
      this.objectMap.clear();
      this.paletteMap.clear();
    }
    this.pcsPaletteId = prefix[9];
    let count: number = prefix[10];
    if (count > MAX_OBJECT_REFS) {
      // 与 FFmpeg 一致：超出上限的引用数量按 2 截断，而不是丢弃整段
      count = MAX_OBJECT_REFS;
    }
    const refs: PgsRef[] = [];
    let cursor: number = 11;
    for (let i = 0; i < count; i++) {
      if (cursor + 8 > prefix.length) {
        this.hasPcs = false;
        return;
      }
      const objectId: number = SupSubtitle.be16(prefix, cursor);
      const compositionFlag: number = prefix[cursor + 3];
      let x: number = SupSubtitle.be16(prefix, cursor + 4);
      let y: number = SupSubtitle.be16(prefix, cursor + 6);
      cursor += 8;
      // 裁剪标志后跟 8 字节裁剪参数；当前实现不支持裁剪，忽略即可
      if ((compositionFlag & 0x80) !== 0 && cursor + 8 <= prefix.length) {
        cursor += 8;
      }
      if (x > width || y > height) {
        x = 0;
        y = 0;
      }
      refs.push({ objectId: objectId, x: x, y: y });
    }
    this.pcsRefs = refs;
    this.hasPcs = true;
  }

  /** PDS：调色板，预乘 alpha 后存为 RGBA 字节 */
  private parsePds(payloadOffset: number, payloadLength: number): void {
    if (payloadLength < 2) {
      return;
    }
    const want: number = Math.min(payloadLength, PDS_PREFIX_BYTES);
    const prefix: Uint8Array | null = this.readPrefix(payloadOffset, want);
    if (prefix === null || prefix.length < 2) {
      return;
    }
    const paletteId: number = prefix[0];
    if (!this.paletteMap.has(paletteId) && this.paletteMap.size >= MAX_EPOCH_PALETTES) {
      Logger.warn('SupSubtitle', `epoch 调色板数量超限，忽略 ${paletteId}`);
      return;
    }
    const palette: Uint8Array = new Uint8Array(1024);
    // FFmpeg 用解码器高度（PCS 画布高度）决定色彩矩阵；未知高度按 BT.709
    const bt601: boolean = this.canvasHeight > 0 && this.canvasHeight <= 576;
    const rCr: number = bt601 ? BT601_R_CR : BT709_R_CR;
    const gCb: number = bt601 ? BT601_G_CB : BT709_G_CB;
    const gCr: number = bt601 ? BT601_G_CR : BT709_G_CR;
    const bCb: number = bt601 ? BT601_B_CB : BT709_B_CB;

    let cursor: number = 2; // 跳过 palette_id 与 version
    while (cursor + 5 <= prefix.length) {
      const colorId: number = prefix[cursor];
      const yByte: number = prefix[cursor + 1];
      const crByte: number = prefix[cursor + 2];
      const cbByte: number = prefix[cursor + 3];
      const alpha: number = prefix[cursor + 4];
      cursor += 5;

      const cb: number = cbByte - 128;
      const cr: number = crByte - 128;
      const y: number = (yByte - 16) * Y_SCALE;
      const r: number = SupSubtitle.clip255((y + 512 + rCr * cr) >> 10);
      const g: number = SupSubtitle.clip255((y + 512 - gCb * cb - gCr * cr) >> 10);
      const b: number = SupSubtitle.clip255((y + 512 + bCb * cb) >> 10);
      const p: number = colorId * 4;
      palette[p] = Math.floor(r * alpha / 255);
      palette[p + 1] = Math.floor(g * alpha / 255);
      palette[p + 2] = Math.floor(b * alpha / 255);
      palette[p + 3] = alpha;
    }
    // 每次整体替换为新的不可变数组，已有显示帧继续引用旧调色板快照
    this.paletteMap.set(paletteId, palette);
  }

  /** ODS：对象尺寸与 RLE 数据位置（可能是续传） */
  private parseOds(payloadOffset: number, payloadLength: number): void {
    if (payloadLength <= 4) {
      return;
    }
    const want: number = Math.min(payloadLength, 11);
    const prefix: Uint8Array | null = this.readPrefix(payloadOffset, want);
    if (prefix === null || prefix.length < 4) {
      return;
    }
    const objectId: number = SupSubtitle.be16(prefix, 0);
    const sequenceDesc: number = prefix[3];
    const existing: PgsObjectState | undefined = this.objectMap.get(objectId);

    if ((sequenceDesc & 0x80) === 0) {
      // 续传：只有已定义的尺寸有效的对象才能追加
      if (existing === undefined || existing.width <= 0 || existing.height <= 0) {
        return;
      }
      const dataLength: number = payloadLength - 4;
      if (dataLength < 0 || dataLength > existing.remaining) {
        return;
      }
      if (dataLength > 0) {
        existing.ranges.push({ offset: payloadOffset + 4, length: dataLength });
        existing.remaining -= dataLength;
      }
      return;
    }

    // 首次定义：payload 至少要有 11 字节头
    if (payloadLength <= 11 || prefix.length < 11) {
      return;
    }
    const stored: number = SupSubtitle.be24(prefix, 4) - 4;
    const dataLength: number = payloadLength - 11;
    if (stored < 0 || dataLength > stored) {
      return;
    }
    const width: number = SupSubtitle.be16(prefix, 7);
    const height: number = SupSubtitle.be16(prefix, 9);
    if (width <= 0 || height <= 0 || width > this.canvasWidth || height > this.canvasHeight) {
      return;
    }
    const ranges: PgsRange[] = [];
    if (dataLength > 0) {
      ranges.push({ offset: payloadOffset + 11, length: dataLength });
    }
    if (existing === undefined) {
      if (this.objectMap.size >= MAX_EPOCH_OBJECTS) {
        Logger.warn('SupSubtitle', `epoch 对象数量超限，忽略对象 ${objectId}`);
        return;
      }
      const created: PgsObjectState = {
        width: width,
        height: height,
        ranges: ranges,
        remaining: stored - dataLength
      };
      this.objectMap.set(objectId, created);
    } else {
      // 非法数据已在上面提前返回，这里替换不会破坏上一个合法对象
      existing.width = width;
      existing.height = height;
      existing.ranges = ranges;
      existing.remaining = stored - dataLength;
    }
  }

  /** END：把 PCS 指定的对象与当前调色板组合成一帧字幕（或空白帧） */
  private parseEnd(startMs: number): void {
    if (!this.hasPcs) {
      return;
    }
    this.hasPcs = false;
    // FFmpeg 用 PCS 的 PTS 作为显示起点（见 pgssubdec.c display_end_segment），
    // END 段自身的 PTS 仅作兜底；当前显示帧解析完即清空记录。
    const displayMs: number = this.pcsStartMs >= 0 ? this.pcsStartMs : startMs;
    this.pcsStartMs = -1;
    if (this.pcsRefs.length === 0) {
      // PCS 明确声明没有对象：清空画面，无需调色板
      this.appendDisplay(displayMs, this.canvasWidth, this.canvasHeight, null, []);
      return;
    }
    const palette: Uint8Array | undefined = this.paletteMap.get(this.pcsPaletteId);
    if (palette === undefined) {
      // 缺调色板：与 FFmpeg 一致，丢弃该帧（保留上一帧内容）
      Logger.warn('SupSubtitle', `缺少调色板 ${this.pcsPaletteId}，忽略该字幕帧`);
      return;
    }
    const placed: PgsPlacedObject[] = [];
    for (const ref of this.pcsRefs) {
      const obj: PgsObjectState | undefined = this.objectMap.get(ref.objectId);
      if (obj === undefined || obj.width <= 0 || obj.height <= 0) {
        // 缺对象按空矩形处理：该对象不显示，但本帧仍会替换上一帧
        continue;
      }
      placed.push({
        objectId: ref.objectId,
        x: ref.x,
        y: ref.y,
        width: obj.width,
        height: obj.height,
        ranges: obj.ranges.slice()
      });
    }
    if (placed.length === 0) {
      this.appendDisplay(displayMs, this.canvasWidth, this.canvasHeight, null, []);
      return;
    }
    this.appendDisplay(displayMs, this.canvasWidth, this.canvasHeight, palette, placed);
  }

  private appendDisplay(startMs: number, canvasWidth: number, canvasHeight: number,
    palette: Uint8Array | null, objects: PgsPlacedObject[]): void {
    let timestamp: number = startMs;
    if (this.displays.length > 0) {
      const previous: number = this.displays[this.displays.length - 1].startMs;
      if (timestamp < previous) {
        timestamp = previous;
      }
    }
    this.displays.push({
      startMs: timestamp,
      canvasWidth: canvasWidth,
      canvasHeight: canvasHeight,
      palette: palette,
      objects: objects
    });
  }

  // ------------------------------------------------------------------
  // 按需栅格化
  // ------------------------------------------------------------------

  private async renderDisplay(index: number): Promise<PgsOverlayFrame | null> {
    const display: PgsDisplay | undefined = this.displays[index];
    if (display === undefined) {
      return null;
    }
    if (display.palette === null || display.objects.length === 0) {
      return { displayIndex: index, layers: [] };
    }
    this.frameSeq++;
    const seq: number = this.frameSeq;
    const layers: PgsOverlayLayer[] = [];
    for (let slot = 0; slot < display.objects.length; slot++) {
      const layer: PgsOverlayLayer | null =
        await this.renderObject(display, display.objects[slot], slot, index, seq);
      if (this.released) {
        for (const built of layers) {
          SupSubtitle.releaseLayer(built);
        }
        if (layer !== null) {
          SupSubtitle.releaseLayer(layer);
        }
        return null;
      }
      if (layer !== null) {
        layers.push(layer);
      }
    }
    return { displayIndex: index, layers: layers };
  }

  private async renderObject(display: PgsDisplay, obj: PgsPlacedObject, slot: number,
    displayIndex: number, seq: number): Promise<PgsOverlayLayer | null> {
    const canvasWidth: number = display.canvasWidth;
    const canvasHeight: number = display.canvasHeight;
    const palette: Uint8Array | null = display.palette;
    if (palette === null || canvasWidth <= 0 || canvasHeight <= 0) {
      return null;
    }
    if (obj.x >= canvasWidth || obj.y >= canvasHeight) {
      return null;
    }
    const pixels: number = obj.width * obj.height;
    if (pixels <= 0 || pixels > MAX_LAYER_PIXELS) {
      Logger.warn('SupSubtitle', `字幕对象过大 ${obj.width}x${obj.height}，跳过`);
      return null;
    }
    // 超出画布的部分裁剪掉（FFmpeg 解码后按矩形显示，这里按画布范围裁切）
    const bitmapWidth: number = Math.min(obj.width, canvasWidth - obj.x);
    const bitmapHeight: number = Math.min(obj.height, canvasHeight - obj.y);
    if (bitmapWidth <= 0 || bitmapHeight <= 0) {
      return null;
    }

    let total: number = 0;
    for (const range of obj.ranges) {
      total += range.length;
    }
    if (total <= 0) {
      return null;
    }
    // 正常 RLE 每像素最少 1 字节，再加换行开销；上限防止恶意尺寸把内存打爆
    const byteCap: number = Math.min(total, MAX_RLE_BYTES, 4 * pixels);
    const rle: Uint8Array | null = this.readRanges(obj.ranges, byteCap);
    if (rle === null) {
      return null;
    }
    const indices: Uint8Array = new Uint8Array(pixels);
    if (!SupSubtitle.decodeRle(rle, indices, obj.width, obj.height)) {
      Logger.warn('SupSubtitle', `RLE 数据不完整，丢弃对象 ${obj.objectId}`);
      return null;
    }

    const buffer: ArrayBuffer = new ArrayBuffer(bitmapWidth * bitmapHeight * 4);
    const rgba: Uint8Array = new Uint8Array(buffer);
    for (let py = 0; py < bitmapHeight; py++) {
      const srcRow: number = py * obj.width;
      const dstRow: number = py * bitmapWidth;
      for (let px = 0; px < bitmapWidth; px++) {
        const colorId: number = indices[srcRow + px];
        const src: number = colorId * 4;
        const dst: number = (dstRow + px) * 4;
        // 调色板已经是预乘 alpha，直接拷贝
        rgba[dst] = palette[src];
        rgba[dst + 1] = palette[src + 1];
        rgba[dst + 2] = palette[src + 2];
        rgba[dst + 3] = palette[src + 3];
      }
    }

    let pixelMap: image.PixelMap | null = null;
    try {
      const options: image.InitializationOptions = {
        size: { width: bitmapWidth, height: bitmapHeight },
        pixelFormat: image.PixelMapFormat.RGBA_8888,
        alphaType: image.AlphaType.PREMUL,
        editable: false
      };
      pixelMap = await image.createPixelMap(buffer, options);
    } catch (err) {
      Logger.warn('SupSubtitle', `创建字幕图层失败: ${(err as Error).message}`);
      return null;
    }
    if (pixelMap === null) {
      return null;
    }
    if (this.released) {
      SupSubtitle.releasePixelMap(pixelMap);
      return null;
    }
    const layerPixelMap: image.PixelMap = pixelMap;
    return {
      pixelMap: layerPixelMap,
      xPct: obj.x / canvasWidth,
      yPct: obj.y / canvasHeight,
      wPct: bitmapWidth / canvasWidth,
      hPct: bitmapHeight / canvasHeight,
      layerKey: `${displayIndex}_${slot}_${seq}`
    };
  }

  private cacheFrame(index: number, frame: PgsOverlayFrame): PgsOverlayFrame {
    const existing: PgsOverlayFrame | undefined = this.frames.get(index);
    if (existing !== undefined) {
      SupSubtitle.releaseFrame(frame);
      return existing;
    }
    this.frames.set(index, frame);
    this.frameOrder.push(index);
    while (this.frames.size > MAX_CACHED_FRAMES) {
      if (!this.evictOne()) {
        break;
      }
    }
    return frame;
  }

  /** 先进先出淘汰，跳过正在请求/正在显示/正在渲染的帧 */
  private evictOne(): boolean {
    for (let i = 0; i < this.frameOrder.length; i++) {
      const key: number = this.frameOrder[i];
      if (key === this.lastRequested || key === this.lastDisplayed) {
        continue;
      }
      this.frameOrder.splice(i, 1);
      const frame: PgsOverlayFrame | undefined = this.frames.get(key);
      if (frame !== undefined) {
        this.frames.delete(key);
        SupSubtitle.releaseFrame(frame);
      }
      return true;
    }
    return false;
  }

  // ------------------------------------------------------------------
  // 文件读取（512KB 滑动缓存，RLE 原文按需读取）
  // ------------------------------------------------------------------

  private ensureCache(offset: number): boolean {
    if (offset >= this.cacheStart && offset < this.cacheStart + this.cacheLength) {
      return true;
    }
    if (this.released) {
      return false;
    }
    this.cacheStart = offset;
    this.cacheLength = 0;
    try {
      const options: ReadOptions = { offset: offset, length: READ_CACHE_BYTES };
      const bytes: number = fs.readSync(this.fd, this.cacheBuffer, options);
      this.cacheLength = bytes;
      return bytes > 0;
    } catch (err) {
      Logger.warn('SupSubtitle', `读取 .sup 失败 @${offset}: ${(err as Error).message}`);
      return false;
    }
  }

  private readInto(offset: number, length: number, dest: Uint8Array, destOffset: number): boolean {
    let cursor: number = offset;
    let remaining: number = length;
    while (remaining > 0) {
      if (!this.ensureCache(cursor)) {
        return false;
      }
      const cacheEnd: number = this.cacheStart + this.cacheLength;
      if (cursor >= cacheEnd) {
        return false;
      }
      const available: number = Math.min(remaining, cacheEnd - cursor);
      const from: number = cursor - this.cacheStart;
      dest.set(this.cacheView.subarray(from, from + available), destOffset + (cursor - offset));
      cursor += available;
      remaining -= available;
    }
    return true;
  }

  private readPrefix(offset: number, length: number): Uint8Array | null {
    const prefix: Uint8Array = new Uint8Array(length);
    if (!this.readInto(offset, length, prefix, 0)) {
      return null;
    }
    return prefix;
  }

  private readRanges(ranges: PgsRange[], cap: number): Uint8Array | null {
    const out: Uint8Array = new Uint8Array(cap);
    let written: number = 0;
    for (const range of ranges) {
      if (written >= cap) {
        break;
      }
      const take: number = Math.min(range.length, cap - written);
      if (!this.readInto(range.offset, take, out, written)) {
        if (written === 0) {
          return null;
        }
        break;
      }
      written += take;
    }
    if (written === 0) {
      return null;
    }
    if (written === cap) {
      return out;
    }
    return out.subarray(0, written);
  }

  // ------------------------------------------------------------------
  // 纯工具方法
  // ------------------------------------------------------------------

  /** RLE 解码，返回是否完整填充了 width*height 像素 */
  private static decodeRle(rle: Uint8Array, pixels: Uint8Array, width: number, height: number): boolean {
    const total: number = width * height;
    const length: number = rle.length;
    let index: number = 0;
    let pixel: number = 0;
    let lines: number = 0;
    // FFmpeg 的 bytestream 读取超出段尾时读到的是 0 填充；这里等价模拟
    while (index < length && lines < height) {
      let color: number = rle[index];
      index++;
      let run: number = 1;
      if (color === 0) {
        const flags: number = index < length ? rle[index] : 0;
        index++;
        run = flags & 0x3f;
        if ((flags & 0x40) !== 0) {
          run = (run << 8) + (index < length ? rle[index] : 0);
          index++;
        }
        if ((flags & 0x80) !== 0) {
          color = index < length ? rle[index] : 0;
          index++;
        } else {
          color = 0;
        }
      }
      if (run > 0) {
        if (pixel + run <= total) {
          pixels.fill(color, pixel, pixel + run);
          pixel += run;
        }
        // run 越界：与 FFmpeg 一致，忽略这次填充（数据已消费）
      } else {
        lines++;
      }
    }
    return pixel >= total;
  }

  private static clip255(value: number): number {
    if (value < 0) {
      return 0;
    }
    if (value > 255) {
      return 255;
    }
    return value;
  }

  private static be16(data: Uint8Array, offset: number): number {
    return data[offset] * 256 + data[offset + 1];
  }

  private static be24(data: Uint8Array, offset: number): number {
    return data[offset] * 65536 + data[offset + 1] * 256 + data[offset + 2];
  }

  private static be32(data: Uint8Array, offset: number): number {
    return data[offset] * 16777216 + data[offset + 1] * 65536 + data[offset + 2] * 256 + data[offset + 3];
  }

  private indexAt(positionMs: number): number {
    let low: number = 0;
    let high: number = this.displays.length - 1;
    let found: number = -1;
    while (low <= high) {
      const mid: number = (low + high) >> 1;
      if (this.displays[mid].startMs <= positionMs) {
        found = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    if (found >= 0 && this.progressive) {
      // 渐进解析还没扫到这个时间点：落后太多的旧帧绝不能继续显示，
      // 宁可不显示，等 native 的扫描追上播放进度
      const lag: number = positionMs - this.displays[found].startMs;
      if (lag > PGS_PROGRESSIVE_LAG_MS) {
        return -1;
      }
    }
    return found;
  }

  private yieldToUi(): Promise<void> {
    return new Promise<void>((resolve: () => void) => {
      setTimeout(() => {
        resolve();
      }, 0);
    });
  }

  private static releaseFrame(frame: PgsOverlayFrame): void {
    for (const layer of frame.layers) {
      SupSubtitle.releaseLayer(layer);
    }
  }

  private static releaseLayer(layer: PgsOverlayLayer): void {
    SupSubtitle.releasePixelMap(layer.pixelMap);
  }

  private static releasePixelMap(pixelMap: image.PixelMap): void {
    try {
      pixelMap.release();
    } catch (err) {
      Logger.warn('SupSubtitle', '释放 PixelMap 失败');
    }
  }
}