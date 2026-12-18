import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { BusinessError } from '@kit.BasicServicesKit';
import { Logger } from '../../utils/Logger';

const STORE_NAME: string = 'tomato_audio_tags';
const KEY_TAGS: string = 'tags_json';

/** 用户编辑的歌曲元数据（按文件路径保存；空字符串表示沿用文件内原有标签） */
export interface AudioTagOverride {
  path: string;
  title: string;
  artist: string;
  album: string;
  albumArtist: string;
  composer: string;
  genre: string;
  date: string;
  comment: string;
  /** 用户替换的封面图片本地缓存路径；空字符串表示沿用文件内封面 */
  coverPath: string;
}

interface AudioTagRecord {
  path: string;
  tag: AudioTagOverride;
}

export class AudioTagStore {
  private prefs: preferences.Preferences | null = null;
  private records: AudioTagRecord[] = [];

  init(context: common.Context): void {
    try {
      this.prefs = preferences.getPreferencesSync(context, { name: STORE_NAME });
      this.reload();
    } catch (err) {
      Logger.error('AudioTagStore', '初始化元数据存储失败', err as Error);
      this.records = [];
    }
  }

  private reload(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      const raw: preferences.ValueType = this.prefs.getSync(KEY_TAGS, '');
      if (typeof raw === 'string' && raw.length > 0) {
        const parsed: AudioTagRecord[] = JSON.parse(raw) as AudioTagRecord[];
        if (Array.isArray(parsed)) {
          this.records = parsed;
        }
      }
    } catch (err) {
      Logger.warn('AudioTagStore', '读取元数据缓存失败');
      this.records = [];
    }
  }

  find(path: string): AudioTagOverride | null {
    if (path.length === 0) {
      return null;
    }
    for (const record of this.records) {
      if (record.path === path) {
        return record.tag;
      }
    }
    return null;
  }

  save(tag: AudioTagOverride): void {
    if (tag.path.length === 0) {
      return;
    }
    let replaced: boolean = false;
    const next: AudioTagRecord[] = [];
    for (const record of this.records) {
      if (record.path === tag.path) {
        next.push({ path: tag.path, tag: tag });
        replaced = true;
      } else {
        next.push(record);
      }
    }
    if (!replaced) {
      next.push({ path: tag.path, tag: tag });
    }
    this.records = next;
    this.persist();
  }

  private persist(): void {
    if (this.prefs === null) {
      return;
    }
    try {
      this.prefs.putSync(KEY_TAGS, JSON.stringify(this.records));
      this.prefs.flush().catch((err: BusinessError) => {
        Logger.error('AudioTagStore', '写盘元数据失败', err as Error);
      });
    } catch (err) {
      Logger.error('AudioTagStore', '保存元数据失败', err as Error);
    }
  }
}
