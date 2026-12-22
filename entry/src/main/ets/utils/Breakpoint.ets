import { deviceInfo } from '@kit.BasicServicesKit';

export enum Breakpoint {
  SM = 'sm',
  MD = 'md',
  LG = 'lg',
  TV = 'tv'
}

/**
 * 断点与布局计算（规范 §3.2）。
 * 手机 < 600vp；平板/折叠 600–840vp；PC/2in1/智慧屏 > 840vp。
 *
 * 适配约定（对齐官方「多设备界面开发」建议）：
 *  - 宽度到达 lg（840vp）起，底部 TabBar 挪移为左侧导航栏，内容区随之扩展。
 *  - 列表/网格按断点增加列数，避免大屏上元素被拉得过大。
 *  - 阅读/表单类页面在宽屏限制最大行宽，保证阅读舒适度。
 *  - 智慧屏（tv）与「强制大屏」开关统一走焦点导航。
 */
export class Layout {
  static staticTvWidth: number = 960;

  /** 当前运行设备是否为智慧屏 */
  static isTvDevice(): boolean {
    try {
      return deviceInfo.deviceType === 'tv';
    } catch (err) {
      return false;
    }
  }

  /** 平板 / 2in1 等大屏触控设备 */
  static isTabletLikeDevice(): boolean {
    try {
      const type: string = deviceInfo.deviceType;
      return type === 'tablet' || type === '2in1';
    } catch (err) {
      return false;
    }
  }

  static ofWidth(widthVp: number, forceTv: boolean): Breakpoint {
    // 断点按屏幕宽度划分；「智慧屏」是设备形态，不能仅凭宽度判定，
    // 否则 13 寸平板/2in1 会被误判成 TV，触发不必要的焦点导航。
    // 「强制大屏布局」只在宽屏（>=840vp）上升级为 TV，避免手机/窄屏被塞进 5 列网格。
    if ((Layout.isTvDevice() && widthVp >= 600) || (forceTv && widthVp >= 840)) {
      return Breakpoint.TV;
    }
    if (widthVp >= 840) {
      return Breakpoint.LG;
    }
    if (widthVp >= 600) {
      return Breakpoint.MD;
    }
    return Breakpoint.SM;
  }

  /** 网格列数 */
  static gridColumns(bp: Breakpoint): number {
    switch (bp) {
      case Breakpoint.TV:
        return 5;
      case Breakpoint.LG:
        return 4;
      case Breakpoint.MD:
        return 3;
      default:
        return 2;
    }
  }

  /** 来源卡片等大卡片的列数（卡片比文件格更大，列数略少） */
  static cardColumns(bp: Breakpoint): number {
    switch (bp) {
      case Breakpoint.TV:
        return 3;
      case Breakpoint.LG:
        return 2;
      case Breakpoint.MD:
        return 2;
      default:
        return 1;
    }
  }

  /** 列表模式在多宽屏下改为多列，提升大屏信息密度 */
  static listLanes(bp: Breakpoint): number {
    if (bp === Breakpoint.TV) {
      return 3;
    }
    if (bp === Breakpoint.LG || bp === Breakpoint.MD) {
      return 2;
    }
    return 1;
  }

  static isWide(bp: Breakpoint): boolean {
    return bp === Breakpoint.LG || bp === Breakpoint.TV;
  }

  /** 大屏使用分栏 Navigation，小屏使用单栏 */
  static useSplit(bp: Breakpoint): boolean {
    return Layout.isWide(bp);
  }

  /** 宽屏时把底部 TabBar 挪移为左侧导航栏 */
  static useSideBar(bp: Breakpoint): boolean {
    return Layout.isWide(bp);
  }

  static sideBarWidth(bp: Breakpoint): number {
    return bp === Breakpoint.TV ? 224 : 208;
  }

  /** 智慧屏/大屏焦点导航 */
  static focusDriven(bp: Breakpoint, forceTv: boolean): boolean {
    return forceTv || bp === Breakpoint.TV;
  }

  static isTv(bp: Breakpoint, forceTv: boolean): boolean {
    return bp === Breakpoint.TV || forceTv;
  }

  /** 表单/设置等内容区的最大宽度，避免宽屏上行宽过长 */
  static contentMaxWidth(bp: Breakpoint): number {
    switch (bp) {
      case Breakpoint.TV:
        return 1180;
      case Breakpoint.LG:
        return 960;
      case Breakpoint.MD:
        return 720;
      default:
        return 0;
    }
  }

  /** 表单类页面最大宽度 */
  static formMaxWidth(bp: Breakpoint): number {
    return Layout.isWide(bp) ? 760 : 0;
  }

  /** 文本阅读左右留白（vp） */
  static readingInset(bp: Breakpoint): number {
    switch (bp) {
      case Breakpoint.TV:
        return 160;
      case Breakpoint.LG:
        return 72;
      case Breakpoint.MD:
        return 24;
      default:
        return 0;
    }
  }
}
