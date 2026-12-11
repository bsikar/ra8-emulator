export interface AnsiSpan {
  text: string;
  fg: string | null;
  bold: boolean;
}

const SGR_STANDARD: Record<number, string> = {
  30: '#64748b',
  31: '#e07a72',
  32: '#6cc08b',
  33: '#e6b35c',
  34: '#7ba7e1',
  35: '#c084fc',
  36: '#5eead4',
  37: '#dce3f0',
  90: '#94a3b8',
  91: '#fca5a5',
  92: '#86efac',
  93: '#fde047',
  94: '#93c5fd',
  95: '#d8b4fe',
  96: '#67e8f9',
  97: '#f8fafc',
};

const ANSI_ESC_RE = /\x1b\[([0-9;]*)m/g;
const OTHER_CSI_RE = /\x1b\[[0-9;?]*[A-Za-z]/g;

/** Parse ANSI SGR color sequences into styled span descriptors and strip other CSI escapes. */
export function parseAnsiSegments(raw: string): AnsiSpan[] {
  if (!raw) return [];
  const cleaned = raw.replace(OTHER_CSI_RE, (seq) => (seq.endsWith('m') ? seq : ''));
  const spans: AnsiSpan[] = [];
  let fg: string | null = null;
  let bold = false;
  let cursor = 0;
  ANSI_ESC_RE.lastIndex = 0;
  let match = ANSI_ESC_RE.exec(cleaned);
  while (match !== null) {
    if (match.index > cursor) {
      spans.push({ text: cleaned.slice(cursor, match.index), fg, bold });
    }
    const rawParams = match[1] ?? '';
    const codes = rawParams === '' ? [0] : rawParams.split(';').map((n) => Number.parseInt(n, 10));
    for (const code of codes) {
      if (code === 0 || Number.isNaN(code)) {
        fg = null;
        bold = false;
      } else if (code === 1) {
        bold = true;
      } else if (code === 22) {
        bold = false;
      } else if (code === 39) {
        fg = null;
      } else if (SGR_STANDARD[code]) {
        fg = SGR_STANDARD[code];
      }
    }
    cursor = match.index + match[0].length;
    match = ANSI_ESC_RE.exec(cleaned);
  }
  if (cursor < cleaned.length) {
    spans.push({ text: cleaned.slice(cursor), fg, bold });
  }
  return spans;
}
