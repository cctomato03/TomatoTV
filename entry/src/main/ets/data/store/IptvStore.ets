import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from '../../utils/Logger';

const STORE_NAME: string = 'tomato_iptv';
const KEY_CHANNELS: string = 'channels_json';

export interface IptvChannel {
  name: string;
  url: string;
  group: string;
  /** 播放列表中的台标地址 */
  logo: string;
  /** m3u 的 tvg-id，用于匹配 EPG */
  tvgId: string;
}

export class IptvStore {
  private prefs: preferences.Preferences | null = null;
  private items: IptvChannel[] = [];

  init(context: common.Context): void {
    try {
      this.prefs = preferences.getPreferencesSync(context, { name: STORE_NAME });
      this.reload();
    } catch (err) {
      Logger.error('IptvStore', '初始化 IPTV 存储失败', err as Error);
      this.items = [];
    }
  }

  private reload(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      const raw: preferences.ValueType = this.prefs.getSync(KEY_CHANNELS, '');
      if (typeof raw === 'string' && raw.length > 0) {
        const parsed: IptvChannel[] = JSON.parse(raw) as IptvChannel[];
        const list: IptvChannel[] = [];
        if (Array.isArray(parsed)) {
          for (const item of parsed) {
            list.push({
              name: item.name !== undefined ? item.name : '',
              url: item.url !== undefined ? item.url : '',
              group: item.group !== undefined ? item.group : '',
              logo: item.logo !== undefined ? item.logo : '',
              tvgId: item.tvgId !== undefined ? item.tvgId : ''
            });
          }
        }
        this.items = list;
      }
    } catch (err) {
      Logger.warn('IptvStore', '读取 IPTV 频道失败');
      this.items = [];
    }
  }

  list(): IptvChannel[] {
    return this.items.slice();
  }

  replaceAll(channels: IptvChannel[]): void {
    this.items = channels.slice();
    this.persist();
  }

  addMany(channels: IptvChannel[]): void {
    if (channels.length === 0) {
      return;
    }
    const merged: IptvChannel[] = this.items.slice();
    for (const channel of channels) {
      let exists: boolean = false;
      for (const item of merged) {
        if (item.url === channel.url) {
          exists = true;
          break;
        }
      }
      if (!exists) {
        merged.push(channel);
      }
    }
    this.items = merged;
    this.persist();
  }

  clear(): void {
    this.items = [];
    this.persist();
  }

  private persist(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      this.prefs.putSync(KEY_CHANNELS, JSON.stringify(this.items));
      this.prefs.flush().catch((err: BusinessError) => {
        Logger.error('IptvStore', '保存 IPTV 频道失败', err as Error);
      });
    } catch (err) {
      Logger.error('IptvStore', '写入 IPTV 频道失败', err as Error);
    }
  }
}
