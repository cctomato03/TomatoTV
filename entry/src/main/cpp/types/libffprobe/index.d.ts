export const probeTracksAsync: (url: string) => Promise<string>;
/** 内嵌 PGS 提取：成功 resolve 输出文件路径，失败 resolve 空串 */
export const extractPgsAsync: (url: string, outputPath: string, streamIndex: number) => Promise<string>;
export const configureHdrWindow: (surfaceId: string, hdrType: number) => number;
