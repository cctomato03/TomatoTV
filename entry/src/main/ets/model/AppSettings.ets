import { display } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { SortMode } from './FileEntry';

export type ViewMode = 'list' | 'grid';

export interface AppSettings {
  /** 设置结构版本：用于把新默认值迁移到旧版本已保存的数据 */
  settingsVersion: number;
  viewMode: ViewMode;
  sortMode: SortMode;
  forceTvLayout: boolean;
  cacheLimitMb: number;
  /** 音频播放模式：list / single / shuffle */
  playMode: string;
  /** IPTV EPG（XMLTV）地址，用于频道台标 */
  epgUrl: string;
  /** IPTV 播放列表地址（最近一次添加，设置页输入框回显） */
  iptvUrl: string;
  /** 存储库添加入口的位置：true 左侧，false 右侧 */
  addButtonLeft: boolean;
  /** 视频播完自动连播同目录下一部 */
  videoAutoPlayNext: boolean;
  /** 启动时默认模块：library / stream / iptv */
  defaultTab: string;
  /** 存储库视频播放记录上限，0 表示不记录 */
  storageHistoryLimit: number;
  /** IPTV 播放记录上限，0 表示不记录 */
  iptvHistoryLimit: number;
}

export class SettingsDefaults {
  /** 当前设置结构版本 */
  static readonly version: number = 2;

  /** 平板 / 2in1 / 智慧屏等大屏设备：默认开启大屏焦点布局 */
  static isLargeScreenDevice(): boolean {
    // 优先按屏幕短边判定：手机（含折叠屏收起）短边 < 600vp，平板/智慧屏 >= 600vp。
    // 不只看 deviceType，部分模拟器实例的 deviceType 可能与实际屏幕形态不一致。
    try {
      const screen: display.Display = display.getDefaultDisplaySync();
      const scale: number = screen.densityPixels > 0 ? screen.densityPixels : 1;
      const minSideVp: number = Math.min(screen.width / scale, screen.height / scale);
      if (minSideVp > 0) {
        return minSideVp >= 600;
      }
    } catch (err) {
      // 读取屏幕信息失败时回退到设备类型
    }
    try {
      const type: string = deviceInfo.deviceType;
      return type === 'tablet' || type === '2in1' || type === 'tv';
    } catch (err) {
      return false;
    }
  }

  static create(): AppSettings {
    return {
      settingsVersion: SettingsDefaults.version,
      viewMode: 'list',
      sortMode: 'nameAsc',
      forceTvLayout: SettingsDefaults.isLargeScreenDevice(),
      cacheLimitMb: 512,
      playMode: 'list',
      epgUrl: '',
      iptvUrl: '',
      addButtonLeft: false,
      videoAutoPlayNext: true,
      defaultTab: 'library',
      storageHistoryLimit: 50,
      iptvHistoryLimit: 50
    };
  }
}

export class SettingsValidation {
  static normalize(value: AppSettings): AppSettings {
    const out: AppSettings = SettingsDefaults.create();
    out.viewMode = value.viewMode === 'grid' ? 'grid' : 'list';
    out.sortMode = SettingsValidation.validSort(value.sortMode);
    // 旧版本设置没有版本号：大屏设备迁移为默认开启大屏布局；
    // 新版本已保存的值（含用户手动关闭）按原值尊重。
    const rawVersion: number = Number(value.settingsVersion);
    const storedVersion: number = Number.isFinite(rawVersion) ? rawVersion : 1;
    if (storedVersion < 2) {
      out.forceTvLayout = SettingsDefaults.isLargeScreenDevice() || value.forceTvLayout === true;
    } else {
      out.forceTvLayout = value.forceTvLayout === true;
    }
    out.settingsVersion = SettingsDefaults.version;
    const limit: number = Number(value.cacheLimitMb);
    out.cacheLimitMb = Number.isFinite(limit) && limit >= 64 ? Math.floor(limit) : 512;
    out.playMode = SettingsValidation.validPlayMode(value.playMode);
    out.epgUrl = value.epgUrl !== undefined && typeof value.epgUrl === 'string' ? value.epgUrl : '';
    out.iptvUrl = value.iptvUrl !== undefined && typeof value.iptvUrl === 'string' ? value.iptvUrl : '';
    out.addButtonLeft = value.addButtonLeft === true;
    out.videoAutoPlayNext = value.videoAutoPlayNext !== false;
    out.defaultTab = SettingsValidation.validDefaultTab(value.defaultTab);
    out.storageHistoryLimit = SettingsValidation.validHistoryLimit(value.storageHistoryLimit);
    out.iptvHistoryLimit = SettingsValidation.validHistoryLimit(value.iptvHistoryLimit);
    return out;
  }

  static validHistoryLimit(limit: number): number {
    const value: number = Number(limit);
    if (!Number.isFinite(value) || value < 0) {
      return 50;
    }
    return Math.min(300, Math.floor(value));
  }

  static validDefaultTab(tab: string): string {
    if (tab === 'stream' || tab === 'iptv' || tab === 'library') {
      return tab;
    }
    return 'library';
  }

  static validPlayMode(mode: string): string {
    if (mode === 'single' || mode === 'shuffle' || mode === 'list') {
      return mode;
    }
    return 'list';
  }

  static validSort(mode: SortMode): SortMode {
    if (mode === 'nameDesc' || mode === 'sizeAsc' || mode === 'sizeDesc' || mode === 'dateAsc' ||
      mode === 'dateDesc') {
      return mode;
    }
    return 'nameAsc';
  }

  static sortLabel(mode: SortMode): string {
    switch (mode) {
      case 'nameDesc':
        return '名称降序';
      case 'sizeAsc':
        return '大小升序';
      case 'sizeDesc':
        return '大小降序';
      case 'dateAsc':
        return '时间升序';
      case 'dateDesc':
        return '时间降序';
      default:
        return '名称升序';
    }
  }
}
