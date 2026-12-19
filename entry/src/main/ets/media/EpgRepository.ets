import { util } from '@kit.ArkTS';
import { http } from '@kit.NetworkKit';
import { Logger } from '../utils/Logger';

export interface EpgIndex {
  byId: Map<string, string>;
  byName: Map<string, string>;
}

/** EPG（XMLTV）台标索引：优先按 tvg-id，其次按频道名匹配 */
export class EpgRepository {
  private static readonly MAX_BYTES: number = 16 * 1024 * 1024;

  static empty(): EpgIndex {
    return { byId: new Map<string, string>(), byName: new Map<string, string>() };
  }

  static async load(url: string): Promise<EpgIndex> {
    const result: EpgIndex = EpgRepository.empty();
    if (url.length === 0) {
      return result;
    }
    const request: http.HttpRequest = http.createHttp();
    try {
      const headers: Record<string, string> = {
        'User-Agent': 'Mozilla/5.0 (Linux; HarmonyOS) AppleWebKit/537.36',
        'Accept': 'application/xml, text/xml, */*'
      };
      const response: http.HttpResponse = await request.request(url, {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        usingProtocol: http.HttpProtocol.HTTP1_1,
        connectTimeout: 10000,
        readTimeout: 25000,
        header: headers
      });
      if (response.responseCode !== 200) {
        Logger.warn('EpgRepository', `EPG 响应异常 code=${response.responseCode}`);
        return result;
      }
      const xml: string = EpgRepository.decodeBody(response.result);
      if (xml.length === 0) {
        return result;
      }
      EpgRepository.parse(xml.substring(0, EpgRepository.MAX_BYTES), result);
      Logger.info('EpgRepository', `EPG 台标 ${result.byId.size + result.byName.size} 项`);
      return result;
    } catch (err) {
      Logger.warn('EpgRepository', '读取 EPG 失败');
      return result;
    } finally {
      request.destroy();
    }
  }

  private static decodeBody(result: string | Object | ArrayBuffer): string {
    if (typeof result === 'string') {
      return result as string;
    }
    if (result instanceof ArrayBuffer) {
      try {
        const decoder: util.TextDecoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
        return decoder.decodeWithStream(new Uint8Array(result));
      } catch (err) {
        return '';
      }
    }
    return '';
  }

  private static parse(xml: string, result: EpgIndex): void {
    const channelPattern: RegExp = /<channel\b([^>]*)>([\s\S]*?)<\/channel>/g;
    let match: RegExpExecArray | null = channelPattern.exec(xml);
    while (match !== null) {
      const attrs: string = match[1];
      const body: string = match[2];
      const id: string = EpgRepository.attr(attrs, 'id');
      const icon: string = EpgRepository.iconOf(body);
      if (icon.length > 0 && id.length > 0) {
        result.byId.set(id.trim(), icon);
      }
      if (icon.length > 0) {
        const names: string[] = EpgRepository.displayNames(body);
        for (const name of names) {
          result.byName.set(EpgRepository.normalize(name), icon);
        }
      }
      match = channelPattern.exec(xml);
    }
  }

  private static attr(attrs: string, name: string): string {
    const pattern: RegExp = new RegExp(`${name}="([^"]*)"`);
    const match: RegExpExecArray | null = pattern.exec(attrs);
    return match !== null && match[1] !== undefined ? match[1] : '';
  }

  private static iconOf(body: string): string {
    const match: RegExpExecArray | null = /<icon\b[^>]*src="([^"]*)"/.exec(body);
    return match !== null && match[1] !== undefined ? match[1].trim() : '';
  }

  private static displayNames(body: string): string[] {
    const names: string[] = [];
    const pattern: RegExp = /<display-name\b[^>]*>([^<]*)<\/display-name>/g;
    let match: RegExpExecArray | null = pattern.exec(body);
    while (match !== null) {
      const name: string = match[1].trim();
      if (name.length > 0) {
        names.push(name);
      }
      match = pattern.exec(body);
    }
    return names;
  }

  private static normalize(value: string): string {
    return value.toLowerCase().replace(/[\s\-_.,，。·:：'"“”‘’!！?？()（）\[\]【】]/g, '');
  }
}
