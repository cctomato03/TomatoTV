import { window } from '@kit.ArkUI';
import { ConfigurationConstant } from '@kit.AbilityKit';
import { AppContainer } from '../app/AppContainer';
import { Logger } from './Logger';

/**
 * 系统栏配色：让状态栏/导航栏颜色与当前页面背景一致。
 * 首页与普通页面系统栏全透明，让番茄鸡蛋背景铺满；视频/图片页使用沉浸式黑底，音频页用播放器深色底。
 */
export class WindowTheme {
  private static mainWindow(): window.Window | null {
    const stage: window.WindowStage | null = AppContainer.get().windowStage();
    if (stage === null) {
      return null;
    }
    try {
      return stage.getMainWindowSync();
    } catch (err) {
      Logger.warn('WindowTheme', '获取主窗口失败');
      return null;
    }
  }

  private static apply(background: string, content: string,
    navigationBackground: string = background): void {
    const win: window.Window | null = WindowTheme.mainWindow();
    if (win === null) {
      return;
    }
    const properties: window.SystemBarProperties = {
      statusBarColor: background,
      statusBarContentColor: content,
      navigationBarColor: navigationBackground,
      navigationBarContentColor: content
    };
    win.setWindowSystemBarProperties(properties).catch((err: Error) => {
      Logger.warn('WindowTheme', '设置系统栏颜色失败');
    });
  }

  /** 普通页面：状态栏透明，让页面沉浸光感标题栏延伸到状态栏下方 */
  static light(): void {
    const context = AppContainer.get().context();
    const dark: boolean = context !== null &&
      context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    if (dark) {
      WindowTheme.apply('#00000000', '#F7F0EB', '#00000000');
    } else {
      WindowTheme.apply('#00000000', '#241B18', '#00000000');
    }
  }

  /** 深色页面：保留系统栏，颜色与页面背景一致 */
  static dark(background: string): void {
    WindowTheme.apply(background, '#FFFFFF');
  }

  /** 全屏播放/看图：隐藏状态栏和导航栏，内容铺满 */
  static immersive(background: string): void {
    const win: window.Window | null = WindowTheme.mainWindow();
    if (win === null) {
      return;
    }
    win.setWindowSystemBarEnable([]).catch((err: Error) => {
      Logger.warn('WindowTheme', '隐藏系统栏失败');
    });
    WindowTheme.apply(background, '#FFFFFF');
  }

  /**
   * 视频播放：保持状态栏可见（跟随顶部工具栏），只隐藏底部导航栏；
   * 页面内容仍然铺满全屏（窗口本身是全屏布局）。
   */
  static enterVideoPlayback(): void {
    const win: window.Window | null = WindowTheme.mainWindow();
    if (win === null) {
      return;
    }
    win.setSpecificSystemBarEnabled('navigation', false).catch((err: Error) => {
      Logger.warn('WindowTheme', '隐藏导航栏失败');
    });
    win.setSpecificSystemBarEnabled('status', true).catch((err: Error) => {
      Logger.warn('WindowTheme', '显示状态栏失败');
    });
    // 状态栏透明，让视频画面直接延伸到状态栏下方
    WindowTheme.apply('#00000000', '#FFFFFF');
  }

  /** 状态栏显隐：视频页跟随顶部工具栏一起显示/隐藏（同时保持导航栏隐藏与黑底） */
  static setStatusBarVisible(visible: boolean): void {
    const win: window.Window | null = WindowTheme.mainWindow();
    if (win === null) {
      return;
    }
    win.setSpecificSystemBarEnabled('status', visible).then(() => {
      // 部分设备在切换状态栏后会把导航栏一并恢复，需再次隐藏并重设系统栏颜色
      win.setSpecificSystemBarEnabled('navigation', false).catch((err: Error) => {
        Logger.warn('WindowTheme', '保持导航栏隐藏失败');
      });
      WindowTheme.apply('#00000000', '#FFFFFF');
    }).catch((err: Error) => {
      Logger.warn('WindowTheme', `设置状态栏可见性失败 visible=${visible}`);
    });
  }

  /** 退出视频播放：恢复状态栏/导航栏 */
  static leaveVideoPlayback(): void {
    const win: window.Window | null = WindowTheme.mainWindow();
    if (win === null) {
      return;
    }
    win.setSpecificSystemBarEnabled('status', true).catch((err: Error) => {
      Logger.warn('WindowTheme', '恢复状态栏失败');
    });
    win.setSpecificSystemBarEnabled('navigation', true).catch((err: Error) => {
      Logger.warn('WindowTheme', '恢复导航栏失败');
    });
    WindowTheme.light();
  }

  /** 退出全屏页面：恢复系统栏并回到普通页面配色 */
  static exitImmersive(): void {
    const win: window.Window | null = WindowTheme.mainWindow();
    if (win === null) {
      return;
    }
    win.setWindowSystemBarEnable(['status', 'navigation']).catch((err: Error) => {
      Logger.warn('WindowTheme', '恢复系统栏失败');
    });
    WindowTheme.light();
  }
}