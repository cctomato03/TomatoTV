import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from '../../utils/Logger';

const STORE_NAME: string = 'tomato_stream_history';
const KEY_LINKS: string = 'links_json';
const MAX_LINKS: number = 10;

export interface StreamLink {
  name: string;
  url: string;
  at: number;
}

export class StreamHistoryStore {
  private prefs: preferences.Preferences | null = null;
  private items: StreamLink[] = [];

  init(context: common.Context): void {
    try {
      this.prefs = preferences.getPreferencesSync(context, { name: STORE_NAME });
      this.reload();
    } catch (err) {
      Logger.error('StreamHistoryStore', '初始化流媒体历史失败', err as Error);
      this.items = [];
    }
  }

  private reload(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      const raw: preferences.ValueType = this.prefs.getSync(KEY_LINKS, '');
      if (typeof raw === 'string' && raw.length > 0) {
        const parsed: StreamLink[] = JSON.parse(raw) as StreamLink[];
        this.items = Array.isArray(parsed) ? parsed : [];
      }
    } catch (err) {
      Logger.warn('StreamHistoryStore', '读取流媒体历史失败');
      this.items = [];
    }
  }

  list(): StreamLink[] {
    return this.items.slice();
  }

  add(name: string, url: string): void {
    const next: StreamLink[] = [];
    next.push({ name: name, url: url, at: Date.now() });
    for (const item of this.items) {
      if (item.url !== url) {
        next.push(item);
      }
      if (next.length >= MAX_LINKS) {
        break;
      }
    }
    this.items = next;
    this.persist();
  }

  remove(url: string): void {
    const next: StreamLink[] = [];
    for (const item of this.items) {
      if (item.url !== url) {
        next.push(item);
      }
    }
    this.items = next;
    this.persist();
  }

  private persist(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      this.prefs.putSync(KEY_LINKS, JSON.stringify(this.items));
      this.prefs.flush().catch((err: BusinessError) => {
        Logger.error('StreamHistoryStore', '保存流媒体历史失败', err as Error);
      });
    } catch (err) {
      Logger.error('StreamHistoryStore', '写入流媒体历史失败', err as Error);
    }
  }
}
