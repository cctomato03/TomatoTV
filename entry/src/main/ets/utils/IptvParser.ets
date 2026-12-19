import { IptvChannel } from '../data/store/IptvStore';

/** IPTV 播放列表解析：支持 m3u/m3u8 与常见 TXT 频道列表 */
export class IptvParser {
  private static readonly SCHEMES: string[] = [
    'http://', 'https://', 'rtsp://', 'rtsps://', 'rtmp://', 'rtmps://', 'udp://', 'rtp://', 'mms://'
  ];

  static isUrl(value: string): boolean {
    const lower: string = value.trim().toLowerCase();
    for (const scheme of IptvParser.SCHEMES) {
      if (lower.startsWith(scheme)) {
        return true;
      }
    }
    return false;
  }

  /** m3u 头部声明的 EPG 地址（x-tvg-url） */
  static epgUrl(content: string): string {
    const match: RegExpMatchArray | null = content.match(/x-tvg-url="([^"]+)"/);
    if (match !== null && match[1] !== undefined) {
      return match[1].trim();
    }
    return '';
  }

  static parse(content: string): IptvChannel[] {
    const result: IptvChannel[] = [];
    if (content.length === 0) {
      return result;
    }
    const lines: string[] = content.replace(/\r/g, '').split('\n');
    let pendingName: string = '';
    let pendingGroup: string = '';
    let pendingLogo: string = '';
    let pendingTvgId: string = '';
    let currentGroup: string = '';
    for (const raw of lines) {
      const line: string = raw.trim();
      if (line.length === 0 || line.startsWith('#')) {
        if (line.startsWith('#EXTINF')) {
          pendingName = IptvParser.extinfName(line);
          pendingGroup = IptvParser.extinfGroup(line);
          pendingLogo = IptvParser.extinfAttr(line, 'tvg-logo');
          pendingTvgId = IptvParser.extinfAttr(line, 'tvg-id');
        } else if (line.indexOf('#genre#') >= 0) {
          currentGroup = IptvParser.genreName(line);
        }
        continue;
      }
      if (IptvParser.isUrl(line)) {
        const name: string = pendingName.length > 0 ? pendingName : IptvParser.nameFromUrl(line);
        result.push({ name: name, url: line, group: pendingGroup, logo: pendingLogo, tvgId: pendingTvgId });
        pendingName = '';
        pendingGroup = '';
        pendingLogo = '';
        pendingTvgId = '';
        continue;
      }
      if (line.indexOf('#genre#') >= 0) {
        currentGroup = IptvParser.genreName(line);
        continue;
      }
      // TXT：频道名,播放地址 / 频道名 播放地址
      const index: number = IptvParser.urlIndexIn(line);
      if (index > 0) {
        let name: string = line.substring(0, index).replace(/[,，\t|]+$/g, '').trim();
        const url: string = line.substring(index).trim();
        if (name.length === 0) {
          name = IptvParser.nameFromUrl(url);
        }
        result.push({ name: name, url: url, group: currentGroup, logo: '', tvgId: '' });
      }
    }
    return result;
  }

  /** TXT 分组行：频道分类,#genre# */
  private static genreName(line: string): string {
    const index: number = line.indexOf('#genre#');
    let name: string = index > 0 ? line.substring(0, index) : '';
    name = name.replace(/[,，\t|]+$/g, '').trim();
    return name;
  }

  private static extinfAttr(line: string, name: string): string {
    const pattern: RegExp = new RegExp(`${name}="([^"]*)"`);
    const match: RegExpMatchArray | null = line.match(pattern);
    if (match !== null && match[1] !== undefined) {
      return match[1].trim();
    }
    return '';
  }

  private static urlIndexIn(line: string): number {
    const lower: string = line.toLowerCase();
    let best: number = -1;
    for (const scheme of IptvParser.SCHEMES) {
      const index: number = lower.indexOf(scheme);
      if (index >= 0 && (best < 0 || index < best)) {
        best = index;
      }
    }
    return best;
  }

  private static extinfName(line: string): string {
    const comma: number = line.lastIndexOf(',');
    let name: string = comma >= 0 ? line.substring(comma + 1).trim() : '';
    if (name.length === 0) {
      const match: RegExpMatchArray | null = line.match(/tvg-name="([^"]*)"/);
      if (match !== null && match[1] !== undefined) {
        name = match[1].trim();
      }
    }
    return name;
  }

  private static extinfGroup(line: string): string {
    const match: RegExpMatchArray | null = line.match(/group-title="([^"]*)"/);
    if (match !== null && match[1] !== undefined) {
      return match[1].trim();
    }
    return '';
  }

  private static nameFromUrl(url: string): string {
    let clean: string = url;
    const query: number = clean.indexOf('?');
    if (query >= 0) {
      clean = clean.substring(0, query);
    }
    const slash: number = clean.lastIndexOf('/');
    let name: string = slash >= 0 ? clean.substring(slash + 1) : clean;
    if (name.length === 0) {
      name = '频道';
    }
    try {
      name = decodeURIComponent(name);
    } catch (err) {
      // 保留原始名称
    }
    return name;
  }
}
