import { http } from '@kit.NetworkKit';
import { Logger } from '../utils/Logger';

interface LrcLibRecord {
  id: number;
  trackName: string;
  artistName: string;
  syncedLyrics?: string;
  plainLyrics?: string;
}

/** LRCLIB 结果：同步歌词优先，纯文本作为兜底 */
interface LrcLibResult {
  synced: string | null;
  plain: string | null;
}

interface NeArtist {
  name: string;
}

interface NeAlbum {
  name: string;
}

interface NeSong {
  id: number;
  name: string;
  artists?: NeArtist[];
  album?: NeAlbum;
}

interface NeSearchData {
  songs?: NeSong[];
}

interface NeSearchResponse {
  result?: NeSearchData;
}

interface NeLyricContent {
  lyric?: string;
}

interface NeLyricResponse {
  lrc?: NeLyricContent;
}

/** 一行带时间戳的歌词；timeMs < 0 表示该行没有时间戳（纯文本歌词） */
export interface LyricLine {
  timeMs: number;
  text: string;
}

/**
 * 在线歌词（规范 §9.5）。
 *
 * 多源兜底，避免单一歌词库覆盖不足：
 *  1. LRCLIB：同步歌词优先（欧美/华语都有较好覆盖）；
 *  2. 网易云音乐：中文曲库覆盖最全，作为主兜底；
 *  3. LRCLIB 的纯文本歌词（前两个都没有同步歌词时使用）。
 *
 * 只发送清洗后的标题与艺术家，不发送任何路径/凭据。
 */
export class LyricsRepository {
  private static readonly LRCLIB_ENDPOINT: string = 'https://lrclib.net/api/search';
  private static readonly NETEASE_SEARCH: string = 'https://music.163.com/api/search/get/web';
  private static readonly NETEASE_LYRIC: string = 'https://music.163.com/api/song/lyric';

  static async search(title: string, artist: string): Promise<string | null> {
    let queryTitle: string = LyricsRepository.cleanTitle(title);
    let queryArtist: string = LyricsRepository.cleanArtist(artist);
    if (queryTitle.length === 0) {
      return null;
    }
    // 文件名常见格式为 "歌手 - 歌名"：没有内嵌艺术家时拆开再搜，命中率更高
    if (queryArtist.length === 0) {
      const sep: number = queryTitle.indexOf(' - ');
      if (sep > 0) {
        queryArtist = queryTitle.substring(0, sep).trim();
        queryTitle = queryTitle.substring(sep + 3).trim();
      }
    }
    if (queryTitle.length === 0) {
      return null;
    }

    const lrclib: LrcLibResult = await LyricsRepository.searchLrclib(queryTitle, queryArtist);
    if (lrclib.synced !== null) {
      return lrclib.synced;
    }

    const netease: string | null = await LyricsRepository.searchNetease(queryTitle, queryArtist);
    if (netease !== null) {
      return netease;
    }

    return lrclib.plain;
  }

  // ------------------------------------------------------------------
  // 数据清洗与匹配
  // ------------------------------------------------------------------

  private static cleanTitle(title: string): string {
    let value: string = title.trim();
    if (value.length === 0) {
      return '';
    }
    const dot: number = value.lastIndexOf('.');
    if (dot > 0) {
      const ext: string = value.substring(dot + 1).toLowerCase();
      if (['mp3', 'flac', 'm4a', 'aac', 'wav', 'ogg', 'wma', 'ape', 'dsf', 'dff', 'opus']
        .indexOf(ext) >= 0) {
        value = value.substring(0, dot);
      }
    }
    // 去掉 "01 - / 01. / 01_" 之类的音轨序号
    value = value.replace(/^\s*\d{1,3}\s*[.\-_ ]\s*/, '');
    value = value.replace(/_/g, ' ');
    // 去掉 (Live) [320K] 之类的附加标记，扩大搜索命中
    value = value.replace(/[\[(（【][^\])）】]*[\])）】]/g, ' ');
    value = value.replace(/\s+/g, ' ').trim();
    return value;
  }

  private static cleanArtist(artist: string): string {
    let value: string = artist.trim();
    const lower: string = value.toLowerCase();
    if (lower === '未知' || lower === '未知艺术家' || lower === 'unknown' ||
      lower === '<unknown>' || lower === 'various artists') {
      return '';
    }
    value = value.replace(/\s*\/\s*/g, ' / ');
    value = value.replace(/\s+/g, ' ').trim();
    return value;
  }

  /** 匹配用：去掉空格和常见标点，忽略大小写 */
  private static normalizeForMatch(value: string): string {
    return value.toLowerCase()
      .replace(/[\s\-_.,，。·:：'"“”‘’!！?？()（）\[\]【】]/g, '');
  }

  private static async requestText(url: string, headers: Record<string, string>): Promise<string> {
    const request: http.HttpRequest = http.createHttp();
    try {
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 6000,
        readTimeout: 8000,
        header: headers
      });
      if (response.responseCode !== 200) {
        return '';
      }
      return typeof response.result === 'string' ? response.result as string : '';
    } catch (err) {
      Logger.warn('LyricsRepository', '歌词网络请求失败');
      return '';
    } finally {
      request.destroy();
    }
  }

  // ------------------------------------------------------------------
  // LRCLIB
  // ------------------------------------------------------------------

  private static async searchLrclib(title: string, artist: string): Promise<LrcLibResult> {
    const empty: LrcLibResult = { synced: null, plain: null };
    let url: string = `${LyricsRepository.LRCLIB_ENDPOINT}?track_name=${encodeURIComponent(title)}`;
    if (artist.length > 0) {
      url += `&artist_name=${encodeURIComponent(artist)}`;
    }
    const headers: Record<string, string> = {
      'User-Agent': 'TomatoTV/1.0 (HarmonyOS)',
      'Accept': 'application/json'
    };
    const body: string = await LyricsRepository.requestText(url, headers);
    if (body.length === 0) {
      return empty;
    }
    try {
      const records: LrcLibRecord[] = JSON.parse(body) as LrcLibRecord[];
      const result: LrcLibResult = { synced: null, plain: null };
      for (const record of records) {
        if (result.synced === null && record.syncedLyrics !== undefined &&
          record.syncedLyrics.length > 0) {
          result.synced = record.syncedLyrics;
        }
        if (result.plain === null && record.plainLyrics !== undefined &&
          record.plainLyrics.length > 0) {
          result.plain = record.plainLyrics;
        }
        if (result.synced !== null && result.plain !== null) {
          break;
        }
      }
      return result;
    } catch (err) {
      Logger.warn('LyricsRepository', 'LRCLIB 解析失败');
      return empty;
    }
  }

  // ------------------------------------------------------------------
  // 网易云音乐
  // ------------------------------------------------------------------

  private static async searchNetease(title: string, artist: string): Promise<string | null> {
    const keyword: string = artist.length > 0 ? `${title} ${artist}` : title;
    const searchUrl: string = `${LyricsRepository.NETEASE_SEARCH}?csrf_token=&s=${encodeURIComponent(keyword)}` +
      '&type=1&offset=0&total=true&limit=10';
    const headers: Record<string, string> = {
      'User-Agent': 'Mozilla/5.0 (Linux; HarmonyOS) AppleWebKit/537.36',
      'Referer': 'https://music.163.com/',
      'Accept': 'application/json'
    };
    const body: string = await LyricsRepository.requestText(searchUrl, headers);
    if (body.length === 0) {
      return null;
    }
    let songs: NeSong[] = [];
    try {
      const parsed: NeSearchResponse = JSON.parse(body) as NeSearchResponse;
      if (parsed.result !== undefined && parsed.result.songs !== undefined) {
        songs = parsed.result.songs;
      }
    } catch (err) {
      Logger.warn('LyricsRepository', '网易云搜索解析失败');
      return null;
    }
    const best: NeSong | null = LyricsRepository.pickNeteaseSong(songs, title, artist);
    if (best === null) {
      return null;
    }
    const lyricUrl: string =
      `${LyricsRepository.NETEASE_LYRIC}?id=${best.id}&lv=-1&kv=-1&tv=-1`;
    const lyricBody: string = await LyricsRepository.requestText(lyricUrl, headers);
    if (lyricBody.length === 0) {
      return null;
    }
    try {
      const parsed: NeLyricResponse = JSON.parse(lyricBody) as NeLyricResponse;
      if (parsed.lrc !== undefined && parsed.lrc.lyric !== undefined &&
        parsed.lrc.lyric.length > 0) {
        Logger.info('LyricsRepository', `网易云歌词命中 ${best.name}`);
        return parsed.lrc.lyric;
      }
    } catch (err) {
      Logger.warn('LyricsRepository', '网易云歌词解析失败');
    }
    return null;
  }

  private static pickNeteaseSong(songs: NeSong[], title: string, artist: string): NeSong | null {
    const wantTitle: string = LyricsRepository.normalizeForMatch(title);
    const wantArtist: string = LyricsRepository.normalizeForMatch(artist);
    let best: NeSong | null = null;
    let bestScore: number = 0;
    for (const song of songs) {
      let score: number = 0;
      const songName: string = LyricsRepository.normalizeForMatch(song.name);
      if (songName.length === 0) {
        continue;
      }
      if (songName === wantTitle) {
        score += 5;
      } else if (songName.indexOf(wantTitle) >= 0 || wantTitle.indexOf(songName) >= 0) {
        score += 2;
      } else {
        continue;
      }
      // 伴奏/纯音乐/DJ 版本不作为首选
      if (song.name.indexOf('伴奏') >= 0 || song.name.indexOf('纯音乐') >= 0) {
        score -= 4;
      }
      if (wantArtist.length > 0 && song.artists !== undefined) {
        for (const item of song.artists) {
          const name: string = LyricsRepository.normalizeForMatch(item.name);
          if (name === wantArtist) {
            score += 4;
            break;
          }
          if (name.indexOf(wantArtist) >= 0 || wantArtist.indexOf(name) >= 0) {
            score += 1;
          }
        }
      }
      if (score > bestScore) {
        bestScore = score;
        best = song;
      }
    }
    return bestScore > 0 ? best : null;
  }

  /**
   * 解析 LRC 同步歌词：一行可带多个时间戳，按时间排序后返回。
   * 没有时间戳的行 timeMs 记为 -1，便于页面降级为纯文本展示。
   */
  static parseSynced(lyrics: string | null): LyricLine[] {
    if (lyrics === null || lyrics.length === 0) {
      return [];
    }
    const result: LyricLine[] = [];
    const lines: string[] = lyrics.split('\n');
    for (const raw of lines) {
      const line: string = raw.trim();
      if (line.length === 0) {
        continue;
      }
      const text: string = line.replace(/\[\d{1,2}:\d{2}([.:]\d{1,3})?\]/g, '').trim();
      const stamps: number[] = LyricsRepository.parseStamps(line);
      if (stamps.length === 0) {
        if (text.length > 0) {
          result.push({ timeMs: -1, text: text });
        }
        continue;
      }
      if (text.length === 0) {
        continue;
      }
      for (const stamp of stamps) {
        result.push({ timeMs: stamp, text: text });
      }
    }
    result.sort((a: LyricLine, b: LyricLine): number => a.timeMs - b.timeMs);
    return result;
  }

  private static parseStamps(line: string): number[] {
    const stamps: number[] = [];
    const pattern: RegExp = /\[(\d{1,2}):(\d{2})(?:[.:](\d{1,3}))?\]/g;
    let match: RegExpExecArray | null = pattern.exec(line);
    while (match !== null) {
      const minutes: number = Number(match[1]);
      const seconds: number = Number(match[2]);
      let fractionMs: number = 0;
      if (match[3] !== undefined) {
        const fraction: string = match[3];
        const value: number = Number(fraction);
        if (fraction.length === 1) {
          fractionMs = value * 100;
        } else if (fraction.length === 2) {
          fractionMs = value * 10;
        } else {
          fractionMs = value;
        }
      }
      if (Number.isFinite(minutes) && Number.isFinite(seconds)) {
        stamps.push(minutes * 60000 + seconds * 1000 + fractionMs);
      }
      match = pattern.exec(line);
    }
    return stamps;
  }

  /** 歌词是否为同步歌词（存在时间戳） */
  static isSynced(lines: LyricLine[]): boolean {
    for (const line of lines) {
      if (line.timeMs >= 0) {
        return true;
      }
    }
    return false;
  }

  /** 当前播放位置对应的歌词行下标；找不到返回 -1 */
  static indexAt(lines: LyricLine[], positionMs: number): number {
    let found: number = -1;
    let low: number = 0;
    let high: number = lines.length - 1;
    while (low <= high) {
      const mid: number = (low + high) >> 1;
      if (lines[mid].timeMs >= 0 && lines[mid].timeMs <= positionMs) {
        found = mid;
        low = mid + 1;
      } else {
        high = mid - 1;
      }
    }
    return found;
  }

  /** 解析 LRC：返回 [时间戳文本] 行，供简单展示使用 */
  static plainText(lyrics: string): string {
    if (lyrics.length === 0) {
      return '';
    }
    const lines: string[] = lyrics.split('\n');
    const out: string[] = [];
    for (const line of lines) {
      const clean: string = line.replace(/\[\d{2}:\d{2}(\.\d{1,3})?\]/g, '').trim();
      if (clean.length > 0) {
        out.push(clean);
      }
    }
    return out.join('\n');
  }
}
