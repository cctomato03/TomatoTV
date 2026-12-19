import { fileIo as fs } from '@kit.CoreFileKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { FsError, FsErrorKind, FileSystemClient } from '../fs/FileSystemClient';
import { Logger } from '../../utils/Logger';

export interface CacheEntryMeta {
  sourceId: string;
  path: string;
  size: number;
  complete: boolean;
  updatedAt: number;
}

export interface CacheStats {
  fileCount: number;
  totalBytes: number;
}

export interface SourceCacheStat {
  sourceId: string;
  fileCount: number;
  totalBytes: number;
}

interface IndexRecord {
  key: string;
  sourceId: string;
  path: string;
  size: number;
  updatedAt: number;
}

/**
 * 远程缓存（规范 §8.6）。
 * 目录结构：cacheDir/remote/<sourceId>/<sha256(path)>/data + meta.json，索引 cacheDir/remote/index.json。
 * 只写应用私有缓存目录；LRU 清理；视频按 Range 片段复用由播放器/下载器决定。
 */
export class RemoteCache {
  private root: string;
  private index: IndexRecord[] = [];
  private encoder: util.TextEncoder = new util.TextEncoder('utf-8');
  private decoder: util.TextDecoder = util.TextDecoder.create('utf-8');

  constructor(cacheDir: string) {
    this.root = `${cacheDir}/remote`;
    this.ensureDir(this.root);
    this.loadIndex();
  }

  private ensureDir(path: string): void {
    try {
      if (!fs.accessSync(path)) {
        fs.mkdirSync(path, true);
      }
    } catch (err) {
      Logger.error('RemoteCache', `创建缓存目录失败 ${path}`, err as Error);
    }
  }

  private indexFile(): string {
    return `${this.root}/index.json`;
  }

  private loadIndex(): void {
    this.index = [];
    try {
      if (!fs.accessSync(this.indexFile())) {
        return;
      }
      const text: string = fs.readTextSync(this.indexFile());
      if (text.length === 0) {
        return;
      }
      const parsed: IndexRecord[] = JSON.parse(text) as IndexRecord[];
      for (const item of parsed) {
        this.index.push(item);
      }
    } catch (err) {
      Logger.warn('RemoteCache', '读取缓存索引失败');
      this.index = [];
    }
  }

  private saveIndex(): void {
    try {
      RemoteCache.writeTextFile(this.indexFile(), JSON.stringify(this.index));
    } catch (err) {
      Logger.error('RemoteCache', '写入缓存索引失败', err as Error);
    }
  }

  private static writeTextFile(path: string, text: string): void {
    const file: fs.File = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.WRITE_ONLY | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, text);
    } finally {
      fs.closeSync(file);
    }
  }

  private async keyOf(path: string): Promise<string> {
    const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
    await md.update({ data: this.encoder.encodeInto(path) });
    const digest: cryptoFramework.DataBlob = await md.digest();
    let hex: string = '';
    const bytes: Uint8Array = digest.data;
    for (let i = 0; i < bytes.length; i++) {
      const part: string = bytes[i].toString(16);
      hex += part.length === 1 ? `0${part}` : part;
    }
    return hex;
  }

  private entryDir(sourceId: string, key: string): string {
    return `${this.root}/${sourceId}/${key}`;
  }

  dataPath(sourceId: string, key: string): string {
    return `${this.entryDir(sourceId, key)}/data`;
  }

  /** 命中且完整的缓存文件路径 */
  async find(sourceId: string, path: string): Promise<string> {
    const key: string = await this.keyOf(path);
    const data: string = this.dataPath(sourceId, key);
    try {
      if (!fs.accessSync(data)) {
        return '';
      }
      const metaPath: string = `${this.entryDir(sourceId, key)}/meta.json`;
      let expectedSize: number = 0;
      if (fs.accessSync(metaPath)) {
        const meta: CacheEntryMeta = JSON.parse(fs.readTextSync(metaPath)) as CacheEntryMeta;
        if (meta.complete !== true) {
          return '';
        }
        expectedSize = meta.size;
      }
      // 旧版本可能写入过 0 字节的"已完成"条目：这里再校验一次文件大小，避免命中坏缓存
      const actualSize: number = fs.statSync(data).size;
      if (actualSize === 0 || (expectedSize > 0 && actualSize !== expectedSize)) {
        Logger.warn('RemoteCache', `缓存条目不完整，重新下载 size=${actualSize}/${expectedSize}`);
        this.discard(sourceId, path);
        return '';
      }
      this.touch(key);
      return data;
    } catch (err) {
      return '';
    }
  }

  /** 打开一个可写入的缓存文件（供流式下载使用），返回本地路径与 fd */
  async beginWrite(sourceId: string, path: string): Promise<string> {
    const key: string = await this.keyOf(path);
    this.ensureDir(`${this.root}/${sourceId}`);
    this.ensureDir(this.entryDir(sourceId, key));
    const data: string = this.dataPath(sourceId, key);
    const file: fs.File = fs.openSync(data, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC);
    fs.closeSync(file);
    this.upsert(key, sourceId, path, 0);
    return data;
  }

  async finishWrite(sourceId: string, path: string, size: number, complete: boolean): Promise<void> {
    const key: string = await this.keyOf(path);
    const meta: CacheEntryMeta = {
      sourceId: sourceId,
      path: path,
      size: size,
      complete: complete,
      updatedAt: Date.now()
    };
    try {
      RemoteCache.writeTextFile(`${this.entryDir(sourceId, key)}/meta.json`, JSON.stringify(meta));
    } catch (err) {
      throw new FsError(FsErrorKind.CACHE, (err as Error).message);
    }
    this.upsert(key, sourceId, path, size);
    this.saveIndex();
  }

  private upsert(key: string, sourceId: string, path: string, size: number): void {
    for (let i = 0; i < this.index.length; i++) {
      if (this.index[i].key === key) {
        this.index[i].size = size;
        this.index[i].updatedAt = Date.now();
        return;
      }
    }
    this.index.push({ key: key, sourceId: sourceId, path: path, size: size, updatedAt: Date.now() });
  }

  private touch(key: string): void {
    for (let i = 0; i < this.index.length; i++) {
      if (this.index[i].key === key) {
        this.index[i].updatedAt = Date.now();
        return;
      }
    }
  }

  /** 统计缓存文件数与总大小 */
  stats(): CacheStats {
    let count: number = 0;
    let bytes: number = 0;
    for (const item of this.index) {
      const size: number = this.sizeOf(item.sourceId, item.key);
      if (size > 0) {
        count++;
        bytes += size;
      }
    }
    return { fileCount: count, totalBytes: bytes };
  }

  /** 按来源统计缓存占用 */
  statsBySource(): SourceCacheStat[] {
    const groups: Map<string, SourceCacheStat> = new Map<string, SourceCacheStat>();
    for (const item of this.index) {
      const size: number = this.sizeOf(item.sourceId, item.key);
      if (size <= 0) {
        continue;
      }
      const existing: SourceCacheStat | undefined = groups.get(item.sourceId);
      if (existing === undefined) {
        groups.set(item.sourceId, { sourceId: item.sourceId, fileCount: 1, totalBytes: size });
      } else {
        existing.fileCount += 1;
        existing.totalBytes += size;
      }
    }
    const result: SourceCacheStat[] = [];
    groups.forEach((value: SourceCacheStat) => {
      result.push(value);
    });
    result.sort((a: SourceCacheStat, b: SourceCacheStat): number => b.totalBytes - a.totalBytes);
    return result;
  }

  /** 只清理某个来源的缓存 */
  clearSource(sourceId: string): void {
    const survivors: IndexRecord[] = [];
    for (const item of this.index) {
      if (item.sourceId === sourceId) {
        this.removeEntry(item);
      } else {
        survivors.push(item);
      }
    }
    this.index = survivors;
    this.saveIndex();
    try {
      fs.rmdirSync(`${this.root}/${sourceId}`);
    } catch (err) {
      // 目录可能已不存在
    }
  }

  private sizeOf(sourceId: string, key: string): number {
    try {
      const stat: fs.Stat = fs.statSync(this.dataPath(sourceId, key));
      return stat.size;
    } catch (err) {
      return 0;
    }
  }

  /** 清理全部缓存（不影响来源配置） */
  clearAll(): void {
    try {
      fs.rmdirSync(this.root);
    } catch (err) {
      Logger.warn('RemoteCache', '删除缓存目录失败');
    }
    this.index = [];
    this.ensureDir(this.root);
    this.saveIndex();
  }

  /** 按上限做 LRU 清理 */
  pruneToLimit(limitMb: number): void {
    const limitBytes: number = limitMb * 1024 * 1024;
    const ordered: IndexRecord[] = this.index.slice();
    ordered.sort((a: IndexRecord, b: IndexRecord): number => a.updatedAt - b.updatedAt);
    let total: number = 0;
    for (const item of ordered) {
      total += this.sizeOf(item.sourceId, item.key);
    }
    const survivors: IndexRecord[] = [];
    for (const item of ordered) {
      if (total > limitBytes) {
        total -= this.sizeOf(item.sourceId, item.key);
        this.removeEntry(item);
      } else {
        survivors.push(item);
      }
    }
    this.index = survivors;
    this.saveIndex();
  }

  private removeEntry(item: IndexRecord): void {
    try {
      fs.rmdirSync(this.entryDir(item.sourceId, item.key));
    } catch (err) {
      Logger.warn('RemoteCache', 'LRU 删除失败');
    }
  }

  private downloads: Map<string, Promise<string>> = new Map<string, Promise<string>>();

  /**
   * 把远程文件完整下载到缓存，返回本地数据文件路径。
   * 同一个 sourceId/path 的并发请求会复用同一个下载任务，避免图片解码和元数据读取重复下载。
   */
  async download(client: FileSystemClient, sourceId: string, path: string, size: number,
    onProgress?: (received: number, total: number) => void): Promise<string> {
    const key: string = `${sourceId}|${path}`;
    const pending: Promise<string> | undefined = this.downloads.get(key);
    if (pending !== undefined) {
      return pending;
    }
    const task: Promise<string> = this.downloadOnce(client, sourceId, path, size, onProgress);
    this.downloads.set(key, task);
    try {
      return await task;
    } finally {
      this.downloads.delete(key);
    }
  }

  private async downloadOnce(client: FileSystemClient, sourceId: string, path: string, size: number,
    onProgress?: (received: number, total: number) => void): Promise<string> {
    const cached: string = await this.find(sourceId, path);
    if (cached.length > 0) {
      return cached;
    }
    const target: string = await this.beginWrite(sourceId, path);
    const file: fs.File = fs.openSync(target, fs.OpenMode.WRITE_ONLY);
    const chunkSize: number = 1024 * 1024;
    let offset: number = 0;
    let received: number = 0;
    try {
      while (true) {
        let buffer: ArrayBuffer;
        try {
          buffer = await client.readRange(path, offset, chunkSize);
        } catch (err) {
          throw new FsError(FsErrorKind.CACHE, (err as Error).message);
        }
        if (buffer.byteLength === 0) {
          break;
        }
        // 服务端忽略 Range 时可能一直返回整文件：已收满即停止，避免无限追加
        if (size > 0 && offset > 0 && buffer.byteLength > chunkSize) {
          Logger.warn('RemoteCache', '服务端未按 Range 返回数据，已提前结束');
          break;
        }
        const written: number = fs.writeSync(file.fd, buffer);
        received += written;
        offset += buffer.byteLength;
        if (onProgress !== undefined) {
          onProgress(received, size);
        }
        if (size > 0 && received >= size) {
          break;
        }
        if (buffer.byteLength < chunkSize) {
          break;
        }
      }
    } finally {
      try {
        fs.closeSync(file);
      } catch (err) {
        Logger.warn('RemoteCache', '关闭缓存文件失败');
      }
    }
    // 校验：空数据或与已知大小不一致都视为失败，避免把坏缓存当成"已缓存"永久命中
    if (received === 0 || (size > 0 && received !== size)) {
      this.discard(sourceId, path);
      throw new FsError(FsErrorKind.CACHE, `缓存下载不完整 received=${received} expected=${size}`);
    }
    await this.finishWrite(sourceId, path, received, true);
    return target;
  }

  /** 丢弃某个缓存条目（文件 + 索引 + meta），用于下载失败时清理 */
  discard(sourceId: string, path: string): void {
    this.keyOf(path).then((key: string) => {
      try {
        fs.rmdirSync(this.entryDir(sourceId, key));
      } catch (err) {
        Logger.debug('RemoteCache', '删除缓存条目失败');
      }
      const next: IndexRecord[] = [];
      for (const item of this.index) {
        if (item.key !== key) {
          next.push(item);
        }
      }
      this.index = next;
      this.saveIndex();
    }).catch((err: Error) => {
      Logger.warn('RemoteCache', '清理缓存条目失败');
    });
  }

  decode(bytes: Uint8Array): string {
    return this.decoder.decodeWithStream(bytes);
  }
}
