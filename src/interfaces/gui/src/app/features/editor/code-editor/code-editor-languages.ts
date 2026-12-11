import { cpp } from '@codemirror/lang-cpp';
import { StreamLanguage, type StreamParser } from '@codemirror/language';
import { gasArm } from '@codemirror/legacy-modes/mode/gas';
import { type Extension } from '@codemirror/state';

const ZIG_KEYWORDS = new Set([
  'addrspace', 'align', 'allowzero', 'and', 'anyframe', 'asm', 'async', 'await',
  'break', 'callconv', 'catch', 'comptime', 'const', 'continue', 'defer', 'else',
  'enum', 'errdefer', 'error', 'export', 'extern', 'fn', 'for', 'if', 'inline',
  'linksection', 'noalias', 'noinline', 'nosuspend', 'opaque', 'or', 'orelse',
  'packed', 'pub', 'resume', 'return', 'struct', 'suspend', 'switch', 'test',
  'threadlocal', 'try', 'union', 'unreachable', 'usingnamespace', 'var',
  'volatile', 'while',
]);

const ZIG_ATOMS = new Set(['true', 'false', 'null', 'undefined']);

const ZIG_TYPES = new Set([
  'anyerror', 'anyopaque', 'anytype', 'bool', 'c_char', 'c_int', 'c_long',
  'c_longdouble', 'c_longlong', 'c_short', 'c_uint', 'c_ulong', 'c_ulonglong',
  'c_ushort', 'c_void', 'comptime_float', 'comptime_int', 'f16', 'f32', 'f64',
  'f80', 'f128', 'isize', 'noreturn', 'type', 'usize', 'void',
]);

interface ZigParserState {
  inString: boolean;
}

const zigStreamParser: StreamParser<ZigParserState> = {
  startState: () => ({ inString: false }),
  token(stream, state) {
    if (state.inString) {
      while (!stream.eol()) {
        const ch = stream.next();
        if (ch === '\\') {
          stream.next();
        } else if (ch === '"') {
          state.inString = false;
          break;
        }
      }
      return 'string';
    }
    if (stream.eatSpace()) return null;
    if (stream.match('//')) {
      stream.skipToEnd();
      return 'comment';
    }
    if (stream.match('\\\\')) {
      stream.skipToEnd();
      return 'string';
    }
    const ch = stream.peek();
    if (ch === '"') {
      stream.next();
      state.inString = true;
      return 'string';
    }
    if (ch === "'" && stream.match(/^'(?:[^'\\]|\\.)+'/)) return 'string';
    if (ch === '@' && stream.match(/^@[A-Za-z_][A-Za-z0-9_]*/)) return 'builtin';
    if (stream.match(/^0[xX][0-9a-fA-F_]+|^0[bB][01_]+|^0[oO][0-7_]+|^\d[\d_]*(?:\.[\d_]+)?(?:[eE][+-]?\d+)?/)) {
      return 'number';
    }
    if (stream.match(/^[A-Za-z_][A-Za-z0-9_]*/)) {
      const word = stream.current();
      if (ZIG_KEYWORDS.has(word)) return 'keyword';
      if (ZIG_ATOMS.has(word)) return 'atom';
      if (ZIG_TYPES.has(word) || /^[ui]\d+$/.test(word)) return 'type';
      return stream.peek() === '(' ? 'def' : 'variable';
    }
    stream.next();
    return 'punctuation';
  },
};

const zigLanguage = StreamLanguage.define(zigStreamParser);
const armAsmLanguage = StreamLanguage.define(gasArm);

function fileExtension(path: string): string {
  const base = path.split(/[\\/]/).pop() ?? '';
  const dot = base.lastIndexOf('.');
  return dot > 0 ? base.slice(dot + 1).toLowerCase() : '';
}

/** Resolves the CodeMirror syntax extension for C/C++, Zig, ARM assembly, or plain text. */
export function resolveLanguageExtension(path: string, language: string): Extension {
  const ext = fileExtension(path);
  const lang = language.trim().toLowerCase();
  if (
    ext === 'c' || ext === 'h' || ext === 'cc' || ext === 'cpp' ||
    ext === 'cxx' || ext === 'hpp' || ext === 'hh' || ext === 'hxx' ||
    lang === 'c' || lang === 'c header' || lang === 'c++' || lang === 'c++ header'
  ) {
    return cpp();
  }
  if (ext === 'zig' || lang === 'zig') {
    return zigLanguage;
  }
  if (ext === 's' || ext === 'asm' || lang === 'assembly' || lang === 'arm assembly') {
    return armAsmLanguage;
  }
  return [];
}
