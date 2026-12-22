import { uiMaterial } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';

/**
 * 沉浸光感材质兼容层。
 * ImmersiveMaterial 自 API 26 起提供，在更低版本（如 TV 6.1.1 / API 24）上
 * 直接 new 会抛 "Constructor is false"，必须降级为 undefined。
 */
export class MaterialCompat {
  static supported(): boolean {
    try {
      return deviceInfo.sdkApiVersion >= 26;
    } catch (err) {
      return false;
    }
  }

  static immersive(options?: uiMaterial.ImmersiveOptions): uiMaterial.ImmersiveMaterial | undefined {
    if (!MaterialCompat.supported()) {
      return undefined;
    }
    try {
      return new uiMaterial.ImmersiveMaterial(options);
    } catch (err) {
      return undefined;
    }
  }
}
