export const probeTracksAsync: (url: string) => Promise<string>;
/** 内嵌 PGS 提取：成功 resolve 输出文件路径，失败 resolve 空串。startMs>0 时先 seek 再扫 */
export const extractPgsAsync: (url: string, outputPath: string, streamIndex: number,
  startMs?: number) => Promise<string>;
/**
 * 内嵌文本字幕提取：成功 resolve 完整 SRT 文本，失败 resolve 空串。
 * outputPath 非空时同步写增量 SRT（每句立即落盘），便于页面侧边扫描边显示。
 * startMs>0 时从该毫秒位置附近 seek 后开始扫描，避免整文件从头扫描。
 */
export const extractTextAsync: (url: string, streamIndex: number, outputPath?: string,
  startMs?: number) => Promise<string>;
/** 取消正在进行的字幕提取：旧任务尽快退出并删除半成品 */
export const cancelExtraction: () => void;
export const configureHdrWindow: (surfaceId: string, hdrType: number) => number;
