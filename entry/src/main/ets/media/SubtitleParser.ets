/** 一条字幕：起止时间（毫秒）与文本；align 为 VTT/ASS 提供的水平对齐（可空） */
export interface SubtitleCue {
  startMs: number;
  endMs: number;
  text: string;
}

/**
 * 文本字幕解析：SRT / WebVTT / ASS / SSA。
 * 统一的输入是解码后的字符串，输出按时间升序的 SubtitleCue 数组，
 * 因此上层（IjkVideoEngine / VideoPlayerPage）不需要区分具体格式。
 */
export class SubtitleParser {
  static parse(content: string, extension: string): SubtitleCue[] {
    const ext: string = extension.toLowerCase();
    const normalized: string = SubtitleParser.normalize(content);
    let cues: SubtitleCue[];
    if (ext === 'ass' || ext === 'ssa') {
      cues = SubtitleParser.parseAss(normalized);
    } else if (ext === 'vtt' || normalized.startsWith('WEBVTT')) {
      cues = SubtitleParser.parseSrtOrVtt(normalized, true);
    } else {
      cues = SubtitleParser.parseSrtOrVtt(normalized, false);
    }
    cues.sort((a: SubtitleCue, b: SubtitleCue): number => a.startMs - b.startMs);
    return cues;
  }

  /** 去掉 BOM，统一换行，并把 UTF-16 风格的 NUL 字符剔除 */
  private static normalize(content: string): string {
    let text: string = content;
    if (text.length > 0 && text.charCodeAt(0) === 0xFEFF) {
      text = text.substring(1);
    }
    text = text.replace(/\r\n/g, '\n').replace(/\r/g, '\n');
    if (text.indexOf('\u0000') >= 0) {
      text = text.split('\u0000').join('');
    }
    return text;
  }

  private static parseSrtOrVtt(content: string, isVtt: boolean): SubtitleCue[] {
    const cues: SubtitleCue[] = [];
    const blocks: string[] = content.split('\n\n');
    for (const rawBlock of blocks) {
      const block: string = rawBlock.trim();
      if (block.length === 0) {
        continue;
      }
      // WebVTT 的 NOTE / STYLE / REGION 块不是字幕
      if (isVtt && (block.startsWith('NOTE') || block.startsWith('STYLE') || block.startsWith('REGION'))) {
        continue;
      }
      const lines: string[] = block.split('\n');
      let timeLineIndex: number = -1;
      for (let i = 0; i < lines.length; i++) {
        if (lines[i].indexOf('-->') >= 0) {
          timeLineIndex = i;
          break;
        }
      }
      if (timeLineIndex < 0) {
        continue;
      }
      const timeLine: string = lines[timeLineIndex];
      const arrow: number = timeLine.indexOf('-->');
      const startText: string = timeLine.substring(0, arrow).trim();
      const afterArrow: string = timeLine.substring(arrow + 3).trim();
      // 结束时间之后可能跟 WebVTT 位置参数（align:start position:10%），只取时间部分
      let endText: string = afterArrow;
      const space: number = afterArrow.search(/\s/);
      if (space > 0) {
        endText = afterArrow.substring(0, space);
      }
      const startMs: number = SubtitleParser.parseTime(startText);
      const endMs: number = SubtitleParser.parseTime(endText);
      if (startMs < 0 || endMs <= startMs) {
        continue;
      }
      const textLines: string[] = [];
      for (let i = timeLineIndex + 1; i < lines.length; i++) {
        const line: string = lines[i].trim();
        if (line.length > 0) {
          textLines.push(SubtitleParser.cleanText(line, isVtt));
        }
      }
      const text: string = textLines.join('\n').trim();
      if (text.length > 0) {
        cues.push({ startMs: startMs, endMs: endMs, text: text });
      }
    }
    return cues;
  }

  private static parseAss(content: string): SubtitleCue[] {
    const cues: SubtitleCue[] = [];
    const lines: string[] = content.split('\n');
    for (const line of lines) {
      const trimmed: string = line.trim();
      if (trimmed.indexOf('Dialogue:') !== 0) {
        continue;
      }
      const body: string = trimmed.substring(9).trim();
      // ASS 的 Text 字段本身可能含逗号：按前 9 个逗号切分，其余全部并回文本
      const parts: string[] = [];
      let cursor: number = 0;
      let commas: number = 0;
      while (commas < 9 && cursor < body.length) {
        const next: number = body.indexOf(',', cursor);
        if (next < 0) {
          break;
        }
        parts.push(body.substring(cursor, next));
        cursor = next + 1;
        commas++;
      }
      if (commas < 9) {
        continue;
      }
      parts.push(body.substring(cursor));
      const startMs: number = SubtitleParser.parseTime(parts[1].trim());
      const endMs: number = SubtitleParser.parseTime(parts[2].trim());
      if (startMs < 0 || endMs <= startMs) {
        continue;
      }
      const text: string = SubtitleParser.cleanText(parts[9], false);
      if (text.length > 0) {
        cues.push({ startMs: startMs, endMs: endMs, text: text });
      }
    }
    return cues;
  }

  private static parseTime(raw: string): number {
    const text: string = raw.replace(',', '.').trim();
    const parts: string[] = text.split(':');
    if (parts.length < 2 || parts.length > 3) {
      return -1;
    }
    let hours: number = 0;
    let minutes: number = 0;
    let secondsPart: string = '';
    if (parts.length === 3) {
      hours = Number(parts[0]);
      minutes = Number(parts[1]);
      secondsPart = parts[2];
    } else {
      minutes = Number(parts[0]);
      secondsPart = parts[1];
    }
    if (!Number.isFinite(hours) || !Number.isFinite(minutes)) {
      return -1;
    }
    const secParts: string[] = secondsPart.split('.');
    const seconds: number = Number(secParts[0]);
    if (!Number.isFinite(seconds)) {
      return -1;
    }
    let millis: number = 0;
    if (secParts.length > 1) {
      let frac: string = secParts[1];
      if (frac.length > 3) {
        frac = frac.substring(0, 3);
      }
      while (frac.length < 3) {
        frac += '0';
      }
      millis = Number(frac);
      if (!Number.isFinite(millis)) {
        millis = 0;
      }
    }
    return Math.round(hours * 3600000 + minutes * 60000 + seconds * 1000 + millis);
  }

  /**
   * 清理一条字幕文本：
   *  - ASS 的 {...} 覆盖标签直接删除；\N / \n / \h 转义还原；
   *  - VTT 的 <...> 标签删除，并还原 &amp; &lt; &gt; &nbsp; 等实体；
   *  - SRT 的 <i>/<b>/<font> 等标签删除。
   */
  private static cleanText(raw: string, isVtt: boolean): string {
    let text: string = raw;
    if (text.indexOf('{') >= 0) {
      text = SubtitleParser.stripBraces(text);
    }
    text = text.split('\\N').join('\n').split('\\n').join('\n');
    text = text.split('\\h').join(' ');
    if (text.indexOf('<') >= 0) {
      text = SubtitleParser.stripTags(text);
    }
    if (isVtt) {
      text = SubtitleParser.decodeEntities(text);
    }
    return text.trim();
  }

  private static stripBraces(raw: string): string {
    let text: string = raw;
    let guard: number = 0;
    while (guard < 512) {
      const start: number = text.indexOf('{');
      if (start < 0) {
        break;
      }
      const end: number = text.indexOf('}', start + 1);
      if (end < 0) {
        break;
      }
      text = text.substring(0, start) + text.substring(end + 1);
      guard++;
    }
    return text;
  }

  private static stripTags(raw: string): string {
    let text: string = raw;
    let guard: number = 0;
    while (guard < 512) {
      const start: number = text.indexOf('<');
      if (start < 0) {
        break;
      }
      const end: number = text.indexOf('>', start + 1);
      if (end < 0) {
        break;
      }
      text = text.substring(0, start) + text.substring(end + 1);
      guard++;
    }
    return text;
  }

  private static decodeEntities(raw: string): string {
    let text: string = raw;
    if (text.indexOf('&') < 0) {
      return text;
    }
    text = text.split('&lt;').join('<');
    text = text.split('&gt;').join('>');
    text = text.split('&nbsp;').join(' ');
    text = text.split('&lrm;').join('').split('&rlm;').join('');
    text = text.split('&amp;').join('&');
    return text;
  }
}