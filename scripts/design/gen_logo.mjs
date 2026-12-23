#!/usr/bin/env node
/**
 * 番茄TV 应用图标生成器（零第三方依赖，直接输出 PNG/SVG）。
 *
 * 造型：Q 版西红柿 —— 圆润的番茄果身 + 绿色花萼与果蒂 + 头顶两根带金色小球的天线。
 * 刻意不加入眼睛、嘴巴、手脚等拟人元素，靠胖乎乎的轮廓、暖色渐变和柔光表现「萌」。
 *
 * 用法：
 *   node scripts/design/gen_logo.mjs
 *   node scripts/design/gen_logo.mjs --verify
 *
 * 产物：
 *   design/logo/logo_{size}.png            应用图标（不透明、无圆角，平台自行裁切）
 *   design/logo/logo_{size}_round.png      圆形图标（透明圆角）
 *   design/logo/layered/*.png              鸿蒙分层图标（前景透明 + 背景）
 *   design/logo/banner_tv_*.png            智慧屏 banner
 *   design/logo/splash_*.png               启动图
 *   design/logo/logo.svg                   矢量源
 *   design/store/*.png                     应用市场直接上传的素材
 *   并把 1024/216/分层图标同步进 AppScope 与 entry 资源目录
 */

import fs from 'node:fs';
import path from 'node:path';
import zlib from 'node:zlib';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..', '..');
const LOGO_DIR = path.join(ROOT, 'design', 'logo');
const LAYERED_DIR = path.join(LOGO_DIR, 'layered');
const STORE_DIR = path.join(ROOT, 'design', 'store');
const SS = 3;

// ---------------------------------------------------------------- 配色
const C = {
  bgTop: [255, 252, 248],
  bgBottom: [251, 228, 222],
  glow: [255, 224, 210],
  outline: [75, 45, 34],
  redLight: [255, 122, 96],
  redMid: [229, 72, 53],
  redDark: [193, 47, 31],
  redShadow: [151, 27, 17],
  leaf: [89, 186, 94],
  leafAlt: [70, 165, 78],
  leafOutline: [44, 112, 50],
  stem: [77, 158, 74],
  gold: [255, 213, 106],
  goldDark: [243, 162, 42],
  goldOutline: [171, 106, 22],
  white: [255, 255, 255],
  sparkle: [255, 214, 190],
};

// ---------------------------------------------------------------- 几何（1024 基准）
const G = {
  cx: 512,
  cy: 588,
  rx: 266,
  ry: 248,
  outline: 30,
  leafCx: 512,
  leafCy: 368,
  stem: { cx: 512, top: 300, bottom: 392, width: 50, radius: 22 },
};

const LEAVES = [
  { angle: 196, len: 192, half: 46, color: C.leafAlt },
  { angle: 344, len: 192, half: 46, color: C.leafAlt },
  { angle: 232, len: 180, half: 44, color: C.leaf },
  { angle: 308, len: 180, half: 44, color: C.leaf },
  { angle: 270, len: 150, half: 48, color: C.leaf },
];

const ANTENNAS = [
  {
    base: [468, 344],
    c1: [444, 250],
    c2: [362, 244],
    tip: [386, 172],
    knot: [366, 236],
  },
  {
    base: [556, 342],
    c1: [580, 246],
    c2: [662, 230],
    tip: [642, 160],
    knot: [666, 222],
  },
];

// ---------------------------------------------------------------- 光栅画布
class Raster {
  constructor(w, h) {
    this.w = w;
    this.h = h;
    this.data = new Float32Array(w * h * 4);
  }

  paint(index, r, g, b, a) {
    if (a <= 0) {
      return;
    }
    const d = this.data;
    const inv = 1 - a;
    d[index] = r * a + d[index] * inv;
    d[index + 1] = g * a + d[index + 1] * inv;
    d[index + 2] = b * a + d[index + 2] * inv;
    d[index + 3] = a + d[index + 3] * inv;
  }
}

function forEachPixel(raster, x0, y0, x1, y1, callback) {
  const left = Math.max(0, Math.floor(x0));
  const top = Math.max(0, Math.floor(y0));
  const right = Math.min(raster.w, Math.ceil(x1));
  const bottom = Math.min(raster.h, Math.ceil(y1));
  for (let y = top; y < bottom; y++) {
    for (let x = left; x < right; x++) {
      const result = callback(x, y);
      if (result) {
        raster.paint((y * raster.w + x) * 4, result[0], result[1], result[2], result[3] === undefined ? 1 : result[3]);
      }
    }
  }
}

function mix(from, to, t) {
  const k = t < 0 ? 0 : t > 1 ? 1 : t;
  return [
    from[0] + (to[0] - from[0]) * k,
    from[1] + (to[1] - from[1]) * k,
    from[2] + (to[2] - from[2]) * k,
  ];
}

function clamp01(v) {
  return v < 0 ? 0 : v > 1 ? 1 : v;
}

function ellipse(x, y, cx, cy, rx, ry) {
  const dx = (x - cx) / rx;
  const dy = (y - cy) / ry;
  return dx * dx + dy * dy;
}

function fillEllipse(raster, scale, cx, cy, rx, ry, color) {
  forEachPixel(raster, (cx - rx) * scale, (cy - ry) * scale, (cx + rx) * scale, (cy + ry) * scale, (px, py) => {
    const x = (px + 0.5) / scale;
    const y = (py + 0.5) / scale;
    if (ellipse(x, y, cx, cy, rx, ry) <= 1) {
      return typeof color === 'function' ? color(x, y) : [color[0], color[1], color[2], 1];
    }
    return null;
  });
}

/** 只保留落在番茄果身内的部分（用于阴影、高光裁剪）。 */
function fillInBody(raster, scale, cx, cy, rx, ry, colorAt) {
  forEachPixel(raster, (G.cx - G.rx) * scale, (G.cy - G.ry) * scale, (G.cx + G.rx) * scale, (G.cy + G.ry) * scale,
    (px, py) => {
      const x = (px + 0.5) / scale;
      const y = (py + 0.5) / scale;
      if (ellipse(x, y, G.cx, G.cy, G.rx - G.outline / 2, G.ry - G.outline / 2) > 1) {
        return null;
      }
      return colorAt(cx, cy, rx, ry, x, y);
    });
}

function softRadial(cx, cy, rx, ry, color, maxAlpha, power) {
  return (x, y) => {
    const q = Math.sqrt(ellipse(x, y, cx, cy, rx, ry));
    if (q >= 1) {
      return null;
    }
    const alpha = maxAlpha * Math.pow(1 - q, power);
    return [color[0], color[1], color[2], alpha];
  };
}

function fillPolygon(raster, scale, points, color) {
  let minX = Infinity;
  let minY = Infinity;
  let maxX = -Infinity;
  let maxY = -Infinity;
  for (const [x, y] of points) {
    minX = Math.min(minX, x);
    minY = Math.min(minY, y);
    maxX = Math.max(maxX, x);
    maxY = Math.max(maxY, y);
  }
  forEachPixel(raster, minX * scale, minY * scale, maxX * scale, maxY * scale, (px, py) => {
    const x = (px + 0.5) / scale;
    const y = (py + 0.5) / scale;
    let inside = false;
    for (let i = 0, j = points.length - 1; i < points.length; j = i++) {
      const xi = points[i][0];
      const yi = points[i][1];
      const xj = points[j][0];
      const yj = points[j][1];
      if ((yi > y) !== (yj > y) && x < ((xj - xi) * (y - yi)) / (yj - yi) + xi) {
        inside = !inside;
      }
    }
    return inside ? [color[0], color[1], color[2], 1] : null;
  });
}

function fillRoundRect(raster, scale, x0, y0, x1, y1, radius, color) {
  forEachPixel(raster, x0 * scale, y0 * scale, x1 * scale, y1 * scale, (px, py) => {
    const x = (px + 0.5) / scale;
    const y = (py + 0.5) / scale;
    if (x < x0 || x > x1 || y < y0 || y > y1) {
      return null;
    }
    const dx = Math.max(x0 + radius - x, 0, x - (x1 - radius));
    const dy = Math.max(y0 + radius - y, 0, y - (y1 - radius));
    return dx * dx + dy * dy <= radius * radius ? [color[0], color[1], color[2], 1] : null;
  });
}

function stampDisc(raster, scale, cx, cy, radius, color) {
  forEachPixel(raster, (cx - radius) * scale, (cy - radius) * scale, (cx + radius) * scale, (cy + radius) * scale,
    (px, py) => {
      const x = (px + 0.5) / scale;
      const y = (py + 0.5) / scale;
      const dx = x - cx;
      const dy = y - cy;
      return dx * dx + dy * dy <= radius * radius ? [color[0], color[1], color[2], 1] : null;
    });
}

function strokePath(raster, scale, points, width, color) {
  const radius = width / 2;
  let previous = points[0];
  stampDisc(raster, scale, previous[0], previous[1], radius, color);
  for (let i = 1; i < points.length; i++) {
    const current = points[i];
    const dx = current[0] - previous[0];
    const dy = current[1] - previous[1];
    const length = Math.hypot(dx, dy);
    const steps = Math.max(1, Math.ceil(length / 0.55));
    for (let s = 1; s <= steps; s++) {
      const t = s / steps;
      stampDisc(raster, scale, previous[0] + dx * t, previous[1] + dy * t, radius, color);
    }
    previous = current;
  }
}

function quadratic(p0, c, p1, steps) {
  const out = [];
  for (let i = 0; i <= steps; i++) {
    const t = i / steps;
    const k = 1 - t;
    out.push([
      k * k * p0[0] + 2 * k * t * c[0] + t * t * p1[0],
      k * k * p0[1] + 2 * k * t * c[1] + t * t * p1[1],
    ]);
  }
  return out;
}

function cubic(p0, c1, c2, p1, steps) {
  const out = [];
  for (let i = 0; i <= steps; i++) {
    const t = i / steps;
    const k = 1 - t;
    out.push([
      k * k * k * p0[0] + 3 * k * k * t * c1[0] + 3 * k * t * t * c2[0] + t * t * t * p1[0],
      k * k * k * p0[1] + 3 * k * k * t * c1[1] + 3 * k * t * t * c2[1] + t * t * t * p1[1],
    ]);
  }
  return out;
}

function leafPoints(leaf) {
  const rad = (leaf.angle * Math.PI) / 180;
  const dir = [Math.cos(rad), Math.sin(rad)];
  const perp = [-dir[1], dir[0]];
  const base = [G.leafCx, G.leafCy];
  const tip = [base[0] + dir[0] * leaf.len, base[1] + dir[1] * leaf.len];
  const mid = [base[0] + dir[0] * leaf.len * 0.52, base[1] + dir[1] * leaf.len * 0.52];
  const left = [mid[0] + perp[0] * leaf.half, mid[1] + perp[1] * leaf.half];
  const right = [mid[0] - perp[0] * leaf.half, mid[1] - perp[1] * leaf.half];
  return quadratic(base, left, tip, 12).concat(quadratic(tip, right, base, 12).slice(1));
}

function starPoints(cx, cy, r) {
  const inner = r * 0.18;
  return [
    [cx, cy - r], [cx + inner, cy - inner], [cx + r, cy], [cx + inner, cy + inner],
    [cx, cy + r], [cx - inner, cy + inner], [cx - r, cy], [cx - inner, cy - inner],
  ];
}

// ---------------------------------------------------------------- 主体绘制
function paintBackground(raster, scale, width, height) {
  forEachPixel(raster, 0, 0, width * scale, height * scale, (px, py) => {
    const x = (px + 0.5) / scale;
    const y = (py + 0.5) / scale;
    const t = clamp01(0.62 * (y / height) + 0.38 * ((x + y) / (width + height)));
    const rgb = mix(C.bgTop, C.bgBottom, t);
    return [rgb[0], rgb[1], rgb[2], 1];
  });
}

function paintSparkles(raster, scale) {
  const sparkles = [
    { x: 228, y: 292, r: 30, a: 0.9 },
    { x: 806, y: 408, r: 22, a: 0.8 },
    { x: 742, y: 800, r: 17, a: 0.7 },
    { x: 286, y: 742, r: 13, a: 0.55 },
  ];
  for (const s of sparkles) {
    fillPolygon(raster, scale, starPoints(s.x, s.y, s.r), [C.sparkle[0], C.sparkle[1], C.sparkle[2]]);
    // 星芒中心叠一层更亮的圆点
    fillEllipse(raster, scale, s.x, s.y, s.r * 0.22, s.r * 0.22,
      [255, 255, 255]);
  }
}

function paintShadow(raster, scale) {
  fillEllipse(raster, scale, G.cx, G.cy + G.ry * 0.94, G.rx * 0.98, G.ry * 0.24,
    softRadial(G.cx, G.cy + G.ry * 0.94, G.rx * 1.08, G.ry * 0.4, C.outline, 0.22, 1.6));
}

function paintAntennas(raster, scale) {
  for (const a of ANTENNAS) {
    const points = cubic(a.base, a.c1, a.c2, a.tip, 60);
    // 金色柔光
    fillEllipse(raster, scale, a.tip[0], a.tip[1], 92, 92,
      softRadial(a.tip[0], a.tip[1], 92, 92, C.gold, 0.28, 1.8));
    // 天线杆：深色外描边 + 亮绿内芯
    strokePath(raster, scale, points, 27, C.leafOutline);
    strokePath(raster, scale, points, 14, C.leaf);
    // 顶端小球
    fillEllipse(raster, scale, a.tip[0], a.tip[1], 43, 43, C.goldOutline);
    fillEllipse(raster, scale, a.tip[0], a.tip[1], 34, 34, (x, y) => {
      const q = clamp01(Math.sqrt(ellipse(x, y, a.tip[0] - 8, a.tip[1] - 10, 68, 68)));
      const rgb = mix(C.gold, C.goldDark, q);
      return [rgb[0], rgb[1], rgb[2], 1];
    });
    fillEllipse(raster, scale, a.tip[0] - 10, a.tip[1] - 12, 11, 9, [255, 255, 255]);
  }
}

function paintBody(raster, scale) {
  const edge = G.outline / 2;
  fillEllipse(raster, scale, G.cx, G.cy, G.rx + edge, G.ry + edge, C.outline);
  fillEllipse(raster, scale, G.cx, G.cy, G.rx - edge, G.ry - edge, (x, y) => {
    const d = Math.hypot(x - 430, y - 446) / 760;
    const vertical = clamp01((y - (G.cy - G.ry)) / (G.ry * 2)) * 0.22;
    const t = clamp01(d * 0.92 + vertical);
    const rgb = mix(C.redLight, C.redDark, t);
    return [rgb[0], rgb[1], rgb[2], 1];
  });
  // 右下体积阴影
  fillInBody(raster, scale, 636, 754, 400, 340, (cx, cy, rx, ry, x, y) => {
    const q = clamp01(Math.sqrt(ellipse(x, y, cx, cy, rx, ry)));
    if (q >= 1) {
      return null;
    }
    return [C.redShadow[0], C.redShadow[1], C.redShadow[2], 0.34 * Math.pow(1 - q, 1.5)];
  });
  // 左上大高光
  fillInBody(raster, scale, 404, 462, 138, 116, (cx, cy, rx, ry, x, y) => {
    const q = clamp01(Math.sqrt(ellipse(x, y, cx, cy, rx, ry)));
    if (q >= 1) {
      return null;
    }
    return [255, 255, 255, 0.32 * Math.pow(1 - q, 1.4)];
  });
  // 小而亮的高光点
  fillEllipse(raster, scale, 356, 418, 32, 25,
    softRadial(356, 418, 44, 38, C.white, 0.95, 1.1));
}

function paintCalyx(raster, scale) {
  for (const leaf of LEAVES) {
    const points = leafPoints(leaf);
    fillPolygon(raster, scale, points, leaf.color);
    strokePath(raster, scale, points.concat([points[0]]), 15, C.leafOutline);
  }
  // 果蒂
  const s = G.stem;
  fillRoundRect(raster, scale, s.cx - s.width / 2 - 7, s.top - 7, s.cx + s.width / 2 + 7,
    s.bottom + 7, s.radius + 7, C.leafOutline);
  fillRoundRect(raster, scale, s.cx - s.width / 2, s.top, s.cx + s.width / 2, s.bottom, s.radius, C.stem);
  fillRoundRect(raster, scale, s.cx - s.width / 2 + 8, s.top + 10, s.cx - s.width / 2 + 20,
    s.bottom - 12, 6, [122, 199, 112]);
}

function paintArt(raster, scale, options) {
  paintSparkles(raster, scale);
  if (options.shadow) {
    paintShadow(raster, scale);
  }
  paintAntennas(raster, scale);
  paintBody(raster, scale);
  paintCalyx(raster, scale);
}

// ---------------------------------------------------------------- 缩放 / 合成
function axisWeights(sourceSize, targetSize) {
  const list = [];
  const ratio = sourceSize / targetSize;
  for (let i = 0; i < targetSize; i++) {
    const start = i * ratio;
    const end = (i + 1) * ratio;
    const from = Math.floor(start);
    const to = Math.min(sourceSize, Math.ceil(end));
    const weights = [];
    let sum = 0;
    for (let s = from; s < to; s++) {
      const w = Math.min(end, s + 1) - Math.max(start, s);
      if (w > 0) {
        weights.push([s, w]);
        sum += w;
      }
    }
    for (const item of weights) {
      item[1] /= sum;
    }
    list.push(weights);
  }
  return list;
}

function resizeRaster(source, targetW, targetH) {
  const out = new Float32Array(targetW * targetH * 4);
  const xw = axisWeights(source.w, targetW);
  const yw = axisWeights(source.h, targetH);
  for (let y = 0; y < targetH; y++) {
    for (let x = 0; x < targetW; x++) {
      let r = 0;
      let g = 0;
      let b = 0;
      let a = 0;
      for (const [sy, wy] of yw[y]) {
        for (const [sx, wx] of xw[x]) {
          const idx = (sy * source.w + sx) * 4;
          const w = wx * wy;
          r += source.data[idx] * w;
          g += source.data[idx + 1] * w;
          b += source.data[idx + 2] * w;
          a += source.data[idx + 3] * w;
        }
      }
      const idx = (y * targetW + x) * 4;
      out[idx] = r;
      out[idx + 1] = g;
      out[idx + 2] = b;
      out[idx + 3] = a;
    }
  }
  return { w: targetW, h: targetH, data: out };
}

function toRGBA(raster) {
  const out = new Uint8ClampedArray(raster.w * raster.h * 4);
  for (let i = 0; i < raster.data.length; i += 4) {
    const a = raster.data[i + 3];
    if (a <= 0.0001) {
      out[i] = 0;
      out[i + 1] = 0;
      out[i + 2] = 0;
      out[i + 3] = 0;
      continue;
    }
    out[i] = Math.round(raster.data[i] / a);
    out[i + 1] = Math.round(raster.data[i + 1] / a);
    out[i + 2] = Math.round(raster.data[i + 2] / a);
    out[i + 3] = Math.round(a * 255);
  }
  return out;
}

function pasteRaster(base, layer, left, top) {
  for (let y = 0; y < layer.h; y++) {
    const by = y + top;
    if (by < 0 || by >= base.h) {
      continue;
    }
    for (let x = 0; x < layer.w; x++) {
      const bx = x + left;
      if (bx < 0 || bx >= base.w) {
        continue;
      }
      const si = (y * layer.w + x) * 4;
      const a = layer.data[si + 3];
      if (a <= 0) {
        continue;
      }
      const di = (by * base.w + bx) * 4;
      const inv = 1 - a;
      base.data[di] = layer.data[si] + base.data[di] * inv;
      base.data[di + 1] = layer.data[si + 1] + base.data[di + 1] * inv;
      base.data[di + 2] = layer.data[si + 2] + base.data[di + 2] * inv;
      base.data[di + 3] = a + base.data[di + 3] * inv;
    }
  }
}

// ---------------------------------------------------------------- PNG 输出
const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let n = 0; n < 256; n++) {
    let c = n;
    for (let k = 0; k < 8; k++) {
      c = (c & 1) ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    }
    table[n] = c >>> 0;
  }
  return table;
})();

function crc32(buffer) {
  let c = 0xffffffff;
  for (let i = 0; i < buffer.length; i++) {
    c = CRC_TABLE[(c ^ buffer[i]) & 0xff] ^ (c >>> 8);
  }
  return (c ^ 0xffffffff) >>> 0;
}

function chunk(type, data) {
  const length = Buffer.alloc(4);
  length.writeUInt32BE(data.length, 0);
  const body = Buffer.concat([Buffer.from(type, 'ascii'), data]);
  const crc = Buffer.alloc(4);
  crc.writeUInt32BE(crc32(body), 0);
  return Buffer.concat([length, body, crc]);
}

function encodePNG(rgba, width, height, opaque) {
  const colorType = opaque ? 2 : 6;
  const channels = opaque ? 3 : 4;
  const raw = Buffer.alloc((width * channels + 1) * height);
  let o = 0;
  for (let y = 0; y < height; y++) {
    raw[o++] = 0;
    for (let x = 0; x < width; x++) {
      const i = (y * width + x) * 4;
      raw[o++] = rgba[i];
      raw[o++] = rgba[i + 1];
      raw[o++] = rgba[i + 2];
      if (!opaque) {
        raw[o++] = rgba[i + 3];
      }
    }
  }
  const ihdr = Buffer.alloc(13);
  ihdr.writeUInt32BE(width, 0);
  ihdr.writeUInt32BE(height, 4);
  ihdr[8] = 8;
  ihdr[9] = colorType;
  ihdr[10] = 0;
  ihdr[11] = 0;
  ihdr[12] = 0;
  const header = Buffer.concat([Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]), chunk('IHDR', ihdr)]);
  const srgb = chunk('sRGB', Buffer.from([0]));
  const idat = chunk('IDAT', zlib.deflateSync(raw, { level: 9 }));
  return Buffer.concat([header, srgb, idat, chunk('IEND', Buffer.alloc(0))]);
}

function savePNG(file, raster, opaque) {
  fs.writeFileSync(file, encodePNG(toRGBA(raster), raster.w, raster.h, opaque));
}

// ---------------------------------------------------------------- 素材生成
function renderIcon(size, options) {
  const span = size * SS;
  const scale = span / 1024;
  const work = new Raster(span, span);
  if (options.background) {
    paintBackground(work, scale, 1024, 1024);
  }
  const art = new Raster(span, span);
  paintArt(art, scale, { shadow: options.background });
  if (options.padding && options.padding !== 1) {
    const inner = Math.round(span * options.padding);
    const scaled = resizeRaster(art, inner, inner);
    const offset = Math.round((span - inner) / 2);
    pasteRaster(work, scaled, offset, offset);
  } else {
    pasteRaster(work, art, 0, 0);
  }
  return resizeRaster(work, size, size);
}

function applyCircleMask(raster) {
  const r = raster.w / 2;
  for (let y = 0; y < raster.h; y++) {
    for (let x = 0; x < raster.w; x++) {
      const d = Math.hypot(x + 0.5 - r, y + 0.5 - r);
      const coverage = clamp01(r - d + 0.5);
      const i = (y * raster.w + x) * 4;
      raster.data[i] *= coverage;
      raster.data[i + 1] *= coverage;
      raster.data[i + 2] *= coverage;
      raster.data[i + 3] *= coverage;
    }
  }
}

function renderBanner(width, height, logoScale) {
  const scale = 2;
  const work = new Raster(width * scale, height * scale);
  paintBackground(work, scale, width, height);
  const artSize = Math.round(height * logoScale);
  const art = renderIcon(artSize, { background: false, padding: 1 });
  const logo = resizeRaster(art, artSize * scale, artSize * scale);
  const x = Math.round(width * 0.06) * scale;
  const y = Math.round(((height - artSize) / 2) * scale);
  pasteRaster(work, logo, x, y);
  return resizeRaster(work, width, height);
}

function renderSplash(width, height) {
  const scale = 2;
  const work = new Raster(width * scale, height * scale);
  paintBackground(work, scale, width, height);
  const artSize = Math.round(Math.min(width, height) * 0.64);
  const art = renderIcon(artSize, { background: false, padding: 1 });
  const logo = resizeRaster(art, artSize * scale, artSize * scale);
  pasteRaster(work, logo, Math.round((width * scale - artSize * scale) / 2),
    Math.round((height * scale - artSize * scale) / 2));
  return resizeRaster(work, width, height);
}

// ---------------------------------------------------------------- SVG
function svg() {
  const leafSvg = LEAVES.map((leaf) => {
    const rad = (leaf.angle * Math.PI) / 180;
    const dir = [Math.cos(rad), Math.sin(rad)];
    const perp = [-dir[1], dir[0]];
    const base = [G.leafCx, G.leafCy];
    const tip = [base[0] + dir[0] * leaf.len, base[1] + dir[1] * leaf.len];
    const mid = [base[0] + dir[0] * leaf.len * 0.52, base[1] + dir[1] * leaf.len * 0.52];
    const left = [mid[0] + perp[0] * leaf.half, mid[1] + perp[1] * leaf.half];
    const right = [mid[0] - perp[0] * leaf.half, mid[1] - perp[1] * leaf.half];
    const color = leaf.color === C.leaf ? '#59BA5E' : '#46A54E';
    return `<path d="M${base[0]} ${base[1]} Q${left[0]} ${left[1]} ${tip[0]} ${tip[1]} Q${right[0]} ${right[1]} ${base[0]} ${base[1]} Z" fill="${color}" stroke="#2C7032" stroke-width="15" stroke-linejoin="round"/>`;
  }).join('\n  ');

  const antennaSvg = ANTENNAS.map((a) => `
  <path d="M${a.base[0]} ${a.base[1]} C${a.c1[0]} ${a.c1[1]} ${a.c2[0]} ${a.c2[1]} ${a.tip[0]} ${a.tip[1]}" fill="none" stroke="#2C7032" stroke-width="27" stroke-linecap="round"/>
  <path d="M${a.base[0]} ${a.base[1]} C${a.c1[0]} ${a.c1[1]} ${a.c2[0]} ${a.c2[1]} ${a.tip[0]} ${a.tip[1]}" fill="none" stroke="#59BA5E" stroke-width="14" stroke-linecap="round"/>
  <circle cx="${a.tip[0]}" cy="${a.tip[1]}" r="43" fill="#AB6A16"/>
  <circle cx="${a.tip[0]}" cy="${a.tip[1]}" r="34" fill="url(#gold)"/>
  <circle cx="${a.tip[0] - 10}" cy="${a.tip[1] - 12}" r="10" fill="#FFFFFF"/>`).join('');

  return `<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
  <defs>
    <linearGradient id="bg" x1="0" y1="0" x2="1" y2="1">
      <stop offset="0" stop-color="#FFFCF8"/>
      <stop offset="1" stop-color="#FBE4DE"/>
    </linearGradient>
    <radialGradient id="body" cx="0.34" cy="0.28" r="0.86">
      <stop offset="0" stop-color="#FF7A60"/>
      <stop offset="0.55" stop-color="#E54835"/>
      <stop offset="1" stop-color="#C12F1F"/>
    </radialGradient>
    <radialGradient id="shade" cx="0.7" cy="0.82" r="0.62">
      <stop offset="0" stop-color="#971B11" stop-opacity="0.5"/>
      <stop offset="1" stop-color="#971B11" stop-opacity="0"/>
    </radialGradient>
    <radialGradient id="gold" cx="0.38" cy="0.32" r="0.72">
      <stop offset="0" stop-color="#FFE49A"/>
      <stop offset="0.55" stop-color="#FFD56A"/>
      <stop offset="1" stop-color="#F3A22A"/>
    </radialGradient>
    <radialGradient id="glow" cx="0.5" cy="0.5" r="0.5">
      <stop offset="0" stop-color="#FFE0D2" stop-opacity="0.95"/>
      <stop offset="1" stop-color="#FFE0D2" stop-opacity="0"/>
    </radialGradient>
    <filter id="soft" x="-40%" y="-40%" width="180%" height="180%">
      <feGaussianBlur stdDeviation="26"/>
    </filter>
  </defs>
  <rect width="1024" height="1024" fill="url(#bg)"/>
  <ellipse cx="512" cy="540" rx="560" ry="520" fill="url(#glow)"/>
  <g fill="#FFD6BE">
    <path d="M228 262 L236 284 L258 292 L236 300 L228 322 L220 300 L198 292 L220 284 Z"/>
    <path d="M806 386 L812 402 L828 408 L812 414 L806 430 L800 414 L784 408 L800 402 Z"/>
    <path d="M742 783 L747 796 L760 801 L747 806 L742 819 L737 806 L724 801 L737 796 Z"/>
  </g>
  <ellipse cx="512" cy="821" rx="266" ry="60" fill="#4B2D22" opacity="0.16" filter="url(#soft)"/>
  ${antennaSvg}
  <circle cx="512" cy="588" r="281" fill="#4B2D22"/>
  <circle cx="512" cy="588" r="266" fill="url(#body)"/>
  <circle cx="512" cy="588" r="266" fill="url(#shade)"/>
  <ellipse cx="404" cy="462" rx="120" ry="100" fill="#FFFFFF" opacity="0.24"/>
  <ellipse cx="356" cy="418" rx="30" ry="23" fill="#FFFFFF" opacity="0.85"/>
  ${leafSvg}
  <rect x="487" y="300" width="50" height="92" rx="22" fill="#4D9E4A" stroke="#2C7032" stroke-width="14"/>
</svg>
`;
}

// ---------------------------------------------------------------- 自检
function verify(file) {
  const icon = renderIcon(216, { background: true, padding: 1 });
  const read = (x, y) => {
    const i = (Math.round(y) * icon.w + Math.round(x)) * 4;
    const a = icon.data[i + 3] || 1;
    return [icon.data[i] / a, icon.data[i + 1] / a, icon.data[i + 2] / a];
  };
  const center = read(108, 132);
  const corner = read(6, 6);
  const antennaLeft = read(81, 40);
  const antennaRight = read(135, 38);
  console.log(`center=${center.map((v) => Math.round(v)).join(',')}`);
  console.log(`corner=${corner.map((v) => Math.round(v)).join(',')}`);
  console.log(`antennaL=${antennaLeft.map((v) => Math.round(v)).join(',')}`);
  console.log(`antennaR=${antennaRight.map((v) => Math.round(v)).join(',')}`);
  if (!(center[0] > 150 && center[0] > center[1] + 40)) {
    throw new Error('番茄果身颜色异常：中心应为番茄红');
  }
  if (!(corner[0] > 225 && corner[1] > 200)) {
    throw new Error('背景颜色异常：四角应为暖米白');
  }
  const leaf = read(108, 73);
  if (!(leaf[1] > leaf[0])) {
    throw new Error('花萼颜色异常：番茄顶部应为绿色');
  }
  console.log(`verify OK -> ${path.relative(ROOT, file)}`);
}

// ---------------------------------------------------------------- 主流程
function main() {
  fs.mkdirSync(LOGO_DIR, { recursive: true });
  fs.mkdirSync(LAYERED_DIR, { recursive: true });
  fs.mkdirSync(STORE_DIR, { recursive: true });

  const sizes = [1024, 512, 384, 256, 216, 192, 180, 167, 152, 144, 128, 120, 108, 96, 88, 80, 72, 66, 64, 60, 58, 48, 36, 32];
  const roundSizes = [1024, 512, 216, 192, 144, 96, 72, 48];

  console.log('生成平面图标…');
  for (const size of sizes) {
    const raster = renderIcon(size, { background: true, padding: 1 });
    savePNG(path.join(LOGO_DIR, `logo_${size}.png`), raster, true);
  }
  for (const size of roundSizes) {
    const raster = renderIcon(size, { background: true, padding: 1 });
    applyCircleMask(raster);
    savePNG(path.join(LOGO_DIR, `logo_${size}_round.png`), raster, false);
  }

  console.log('生成鸿蒙分层图标…');
  for (const size of [1024, 512, 216]) {
    const foreground = renderIcon(size, { background: false, padding: 0.74 });
    savePNG(path.join(LAYERED_DIR, `foreground_${size}.png`), foreground, false);
    const background = new Raster(1024 * SS, 1024 * SS);
    paintBackground(background, SS, 1024, 1024);
    savePNG(path.join(LAYERED_DIR, `background_${size}.png`), resizeRaster(background, size, size), true);
  }

  console.log('生成启动图…');
  savePNG(path.join(LOGO_DIR, 'splash_1024.png'), renderSplash(1024, 1024), true);
  savePNG(path.join(LOGO_DIR, 'splash_216.png'), renderSplash(216, 216), true);
  savePNG(path.join(LOGO_DIR, 'splash_1080x1920.png'), renderSplash(1080, 1920), true);
  savePNG(path.join(LOGO_DIR, 'splash_1920x1080.png'), renderSplash(1920, 1080), true);

  console.log('生成智慧屏 banner…');
  const banners = [[1920, 1080], [1280, 720], [640, 360], [320, 180]];
  for (const [w, h] of banners) {
    savePNG(path.join(LOGO_DIR, `banner_tv_${w}x${h}.png`), renderBanner(w, h, 0.82), true);
  }

  console.log('生成应用市场素材…');
  const storeIcons = [1024, 512, 216, 192];
  for (const size of storeIcons) {
    savePNG(path.join(STORE_DIR, `icon_${size}.png`), renderIcon(size, { background: true, padding: 1 }), true);
  }
  const round512 = renderIcon(512, { background: true, padding: 1 });
  applyCircleMask(round512);
  savePNG(path.join(STORE_DIR, 'icon_512_round.png'), round512, false);
  savePNG(path.join(STORE_DIR, 'banner_tv_1920x1080.png'), renderBanner(1920, 1080, 0.82), true);
  savePNG(path.join(STORE_DIR, 'banner_tv_1280x720.png'), renderBanner(1280, 720, 0.82), true);
  savePNG(path.join(STORE_DIR, 'banner_tv_640x360.png'), renderBanner(640, 360, 0.82), true);
  savePNG(path.join(STORE_DIR, 'banner_tv_320x180.png'), renderBanner(320, 180, 0.82), true);
  savePNG(path.join(STORE_DIR, 'promo_1024x500.png'), renderBanner(1024, 500, 0.9), true);
  fs.copyFileSync(path.join(STORE_DIR, 'promo_1024x500.png'), path.join(STORE_DIR, 'promo_1024x500_plain.png'));
  savePNG(path.join(STORE_DIR, 'splash_1080x1920.png'), renderSplash(1080, 1920), true);
  savePNG(path.join(STORE_DIR, 'splash_1920x1080.png'), renderSplash(1920, 1080), true);

  console.log('写入矢量源…');
  fs.writeFileSync(path.join(LOGO_DIR, 'logo.svg'), svg(), 'utf8');

  console.log('同步工程资源…');
  fs.copyFileSync(path.join(LOGO_DIR, 'logo_1024.png'), path.join(ROOT, 'AppScope', 'resources', 'base', 'media', 'app_icon.png'));
  fs.copyFileSync(path.join(LOGO_DIR, 'logo_216.png'), path.join(ROOT, 'entry', 'src', 'main', 'resources', 'base', 'media', 'app_icon.png'));
  fs.copyFileSync(path.join(LAYERED_DIR, 'foreground_1024.png'), path.join(ROOT, 'entry', 'src', 'main', 'resources', 'base', 'media', 'icon_foreground.png'));
  fs.copyFileSync(path.join(LAYERED_DIR, 'background_1024.png'), path.join(ROOT, 'entry', 'src', 'main', 'resources', 'base', 'media', 'icon_background.png'));

  const manifest = {
    app: '番茄TV',
    design: 'Q 版西红柿 + 两根金色天线（无拟人元素）',
    base: 1024,
    generatedAt: new Date().toISOString(),
    icons: sizes.map((s) => `design/logo/logo_${s}.png`),
    roundIcons: roundSizes.map((s) => `design/logo/logo_${s}_round.png`),
    layered: ['foreground_1024', 'foreground_512', 'foreground_216', 'background_1024', 'background_512', 'background_216']
      .map((n) => `design/logo/layered/${n}.png`),
    splash: ['splash_1024', 'splash_216', 'splash_1080x1920', 'splash_1920x1080'].map((n) => `design/logo/${n}.png`),
    tvBanners: banners.map(([w, h]) => `design/logo/banner_tv_${w}x${h}.png`),
    store: fs.readdirSync(STORE_DIR).filter((n) => n.endsWith('.png') && !n.includes('_plain')).sort().map((n) => `design/store/${n}`),
  };
  fs.writeFileSync(path.join(LOGO_DIR, 'manifest.json'), `${JSON.stringify(manifest, null, 2)}\n`, 'utf8');
  console.log(`完成：${sizes.length} 个图标尺寸、${roundSizes.length} 个圆形图标、分层图标、banner、启动图、商店素材。`);

  if (process.argv.includes('--verify')) {
    verify(path.join(LOGO_DIR, 'logo_216.png'));
  }
}

main();
