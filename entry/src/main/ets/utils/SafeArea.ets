import { window } from '@kit.ArkUI';

const KEY_TOP: string = 'safeAreaTop';
const KEY_BOTTOM: string = 'safeAreaBottom';

/**
 * 全局沉浸式布局下的安全区（状态栏/导航条）避让高度。
 *
 * 关键点：
 *  - 只有窗口真正处于「沉浸式全屏布局」时（isLayoutFullScreen=true），组件才会铺到
 *    状态栏下方、需要手动避让；否则窗口本身已经避让，再加 padding 会多出一大段空白。
 *  - getWindowAvoidArea 返回的是像素(px)，而 ArkUI 的 padding 使用 vp，页面侧必须 px2vp。
 * 因此这里只在全屏布局生效时写入 px 高度，非全屏时写 0。
 */
export class SafeArea {
  static readonly KEY_TOP: string = KEY_TOP;
  static readonly KEY_BOTTOM: string = KEY_BOTTOM;

  static topPx(): number {
    const value: number | undefined = AppStorage.get<number>(KEY_TOP);
    return value === undefined ? 0 : value;
  }

  static bottomPx(): number {
    const value: number | undefined = AppStorage.get<number>(KEY_BOTTOM);
    return value === undefined ? 0 : value;
  }

  /** 读取并写入当前窗口的避让高度（px）。非沉浸式全屏时写 0，避免重复避让。 */
  static sync(win: window.Window): void {
    let fullScreen: boolean = false;
    try {
      fullScreen = win.getWindowProperties().isLayoutFullScreen;
    } catch (err) {
      fullScreen = false;
    }
    if (!fullScreen) {
      AppStorage.setOrCreate<number>(KEY_TOP, 0);
      AppStorage.setOrCreate<number>(KEY_BOTTOM, 0);
      return;
    }
    try {
      const system: window.AvoidArea = win.getWindowAvoidArea(window.AvoidAreaType.TYPE_SYSTEM);
      AppStorage.setOrCreate<number>(KEY_TOP, system.topRect.height);
    } catch (err) {
      AppStorage.setOrCreate<number>(KEY_TOP, 0);
    }
    try {
      const indicator: window.AvoidArea =
        win.getWindowAvoidArea(window.AvoidAreaType.TYPE_NAVIGATION_INDICATOR);
      AppStorage.setOrCreate<number>(KEY_BOTTOM, indicator.bottomRect.height);
    } catch (err) {
      AppStorage.setOrCreate<number>(KEY_BOTTOM, 0);
    }
  }

  /** 监听旋转/折叠/系统栏显隐导致的避让区变化，保持安全区实时更新 */
  static watch(win: window.Window): void {
    try {
      win.on('avoidAreaChange', () => {
        SafeArea.sync(win);
      });
    } catch (err) {
      // 部分设备不支持该事件
    }
  }
}