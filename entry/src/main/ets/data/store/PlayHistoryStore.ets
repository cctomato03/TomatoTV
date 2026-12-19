import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from '../../utils/Logger';

const STORE_NAME: string = 'tomato_play_history';
const KEY_STORAGE: string = 'storage_json';
const KEY_IPTV: string = 'iptv_json';

export class PlayHistoryScope {
  static readonly STORAGE: string = 'storage';
  static readonly IPTV: string = 'iptv';
}

export interface PlayHistoryRecord {
  key: string;
  title: string;
  path: string;
  sourceId: string;
  streamUrl: string;
  hideToolbar: boolean;
  playedAt: number;
}

export class PlayHistoryStore {
  private prefs: preferences.Preferences | null = null;
  private storageItems: PlayHistoryRecord[] = [];
  private iptvItems: PlayHistoryRecord[] = [];

  init(context: common.Context): void {
    try {
      this.prefs = preferences.getPreferencesSync(context, { name: STORE_NAME });
      this.storageItems = this.load(KEY_STORAGE);
      this.iptvItems = this.load(KEY_IPTV);
    } catch (err) {
      Logger.error('PlayHistoryStore', '初始化播放记录失败', err as Error);
      this.storageItems = [];
      this.iptvItems = [];
    }
  }

  private load(key: string): PlayHistoryRecord[] {
    if (this.prefs === null) {
      return [];
    }
    try {
      const raw: preferences.ValueType = this.prefs.getSync(key, '');
      if (typeof raw === 'string' && raw.length > 0) {
        const parsed: PlayHistoryRecord[] = JSON.parse(raw) as PlayHistoryRecord[];
        return Array.isArray(parsed) ? parsed : [];
      }
    } catch (err) {
      Logger.warn('PlayHistoryStore', '读取播放记录失败');
    }
    return [];
  }

  /** 每次读取前从持久化刷新，避免多个页面各自持有一份过期内存数据 */
  private reloadAll(): void {
    this.storageItems = this.load(KEY_STORAGE);
    this.iptvItems = this.load(KEY_IPTV);
  }

  list(scope: string): PlayHistoryRecord[] {
    this.reloadAll();
    return scope === PlayHistoryScope.IPTV ? this.iptvItems.slice() : this.storageItems.slice();
  }

  add(scope: string, record: PlayHistoryRecord, maxCount: number): void {
    if (maxCount <= 0) {
      return;
    }
    this.reloadAll();
    const current: PlayHistoryRecord[] =
      scope === PlayHistoryScope.IPTV ? this.iptvItems : this.storageItems;
    const next: PlayHistoryRecord[] = [];
    next.push(record);
    for (const item of current) {
      if (item.key !== record.key && next.length < maxCount) {
        next.push(item);
      }
    }
    if (scope === PlayHistoryScope.IPTV) {
      this.iptvItems = next;
      this.persist(KEY_IPTV, next);
    } else {
      this.storageItems = next;
      this.persist(KEY_STORAGE, next);
    }
  }

  remove(scope: string, key: string): void {
    this.reloadAll();
    if (scope === PlayHistoryScope.IPTV) {
      this.iptvItems = PlayHistoryStore.filtered(this.iptvItems, key);
      this.persist(KEY_IPTV, this.iptvItems);
    } else {
      this.storageItems = PlayHistoryStore.filtered(this.storageItems, key);
      this.persist(KEY_STORAGE, this.storageItems);
    }
  }

  clear(scope: string): void {
    this.reloadAll();
    if (scope === PlayHistoryScope.IPTV) {
      this.iptvItems = [];
      this.persist(KEY_IPTV, this.iptvItems);
    } else {
      this.storageItems = [];
      this.persist(KEY_STORAGE, this.storageItems);
    }
  }

  private static filtered(items: PlayHistoryRecord[], key: string): PlayHistoryRecord[] {
    const next: PlayHistoryRecord[] = [];
    for (const item of items) {
      if (item.key !== key) {
        next.push(item);
      }
    }
    return next;
  }

  private persist(key: string, items: PlayHistoryRecord[]): void {
    if (this.prefs === null) {
      return;
    }
    try {
      this.prefs.putSync(key, JSON.stringify(items));
      this.prefs.flush().catch((err: BusinessError) => {
        Logger.error('PlayHistoryStore', '保存播放记录失败', err as Error);
      });
    } catch (err) {
      Logger.error('PlayHistoryStore', '写入播放记录失败', err as Error);
    }
  }
}
