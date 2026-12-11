import { parseAnsiSegments } from './console-ansi';
import { type ElfSymbolSource, resolveNearestElfSymbol } from './console-model';

export interface DecodedConsoleSegment {
  text: string;
  fg: string | null;
  bold: boolean;
  symbol: string | null;
  address: number | null;
}

const CRASH_RE = /\b(HardFault|MemManage|BusFault|UsageFault|Backtrace|Guru Meditation|PANIC|FATAL)\b/i;
const HEX_ADDR_RE = /\b0x[0-9a-fA-F]{6,8}\b/g;

export function isCrashOrFaultLine(text: string): boolean {
  const plain = parseAnsiSegments(text).map((s) => s.text).join('');
  return CRASH_RE.test(plain);
}

/** Decode ANSI SGR colors and inline hex ELF symbols in one monitor stream line. */
export function decodeConsoleSegments(
  rawText: string,
  symbols: ElfSymbolSource,
  decodeSymbols: boolean
): DecodedConsoleSegment[] {
  const ansiSpans = parseAnsiSegments(rawText);
  if (ansiSpans.length === 0) return [];
  const hasSyms = decodeSymbols && ('size' in symbols ? symbols.size > 0 : symbols.length > 0);
  if (!hasSyms) {
    return ansiSpans.map((span) => ({ ...span, symbol: null, address: null }));
  }

  const out: DecodedConsoleSegment[] = [];
  for (const span of ansiSpans) {
    HEX_ADDR_RE.lastIndex = 0;
    let cursor = 0;
    let match = HEX_ADDR_RE.exec(span.text);
    while (match !== null) {
      if (match.index > cursor) {
        out.push({
          text: span.text.slice(cursor, match.index),
          fg: span.fg,
          bold: span.bold,
          symbol: null,
          address: null,
        });
      }
      const token = match[0];
      const addr = Number.parseInt(token.slice(2), 16) >>> 0;
      const symbol = resolveNearestElfSymbol(addr, symbols);
      out.push({
        text: token,
        fg: span.fg,
        bold: span.bold,
        symbol,
        address: symbol ? addr : null,
      });
      cursor = match.index + token.length;
      match = HEX_ADDR_RE.exec(span.text);
    }
    if (cursor < span.text.length) {
      out.push({
        text: span.text.slice(cursor),
        fg: span.fg,
        bold: span.bold,
        symbol: null,
        address: null,
      });
    }
  }
  return out;
}
