import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppContainer } from '../app/AppContainer';
import { SafeArea } from '../utils/SafeArea';
import { WindowTheme } from '../utils/WindowTheme';
import { Logger } from '../utils/Logger';

const DOMAIN: number = 0x0001;

export default class EntryAbility extends UIAbility {
  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    AppContainer.get().attach(this.context);
    Logger.install();
    hilog.info(DOMAIN, 'TomatoTV', 'EntryAbility onCreate');
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(DOMAIN, 'TomatoTV', 'loadContent failed: %{public}s', JSON.stringify(err));
        return;
      }
      const win: window.Window = windowStage.getMainWindowSync();
      AppContainer.get().attachWindowStage(windowStage);
      // 全局沉浸式：窗口铺满状态栏/导航栏，页面（含状态栏区域）作为整体参与切换动画。
      // 是否真正全屏由 isLayoutFullScreen 判定，页面侧据此决定是否需要手动避让。
      win.setWindowLayoutFullScreen(true).then(() => {
        SafeArea.sync(win);
        SafeArea.watch(win);
        Logger.info('EntryAbility', `safeTopPx=${SafeArea.topPx()} safeBottomPx=${SafeArea.bottomPx()}`);
      }).catch((e: Error) => {
        Logger.warn('EntryAbility', `全屏布局设置失败: ${e.message}`);
        SafeArea.sync(win);
        SafeArea.watch(win);
      });
      WindowTheme.light();
    });
  }

  onWindowStageDestroy(): void {
    AppContainer.get().detachWindowStage();
  }

  onForeground(): void {
  }

  onBackground(): void {
  }

  onDestroy(): void {
    Logger.info('EntryAbility', 'onDestroy');
  }
}
