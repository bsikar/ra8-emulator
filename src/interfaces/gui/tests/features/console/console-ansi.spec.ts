import { describe, expect, it } from 'vitest';
import { parseAnsiSegments } from '../../../src/app/features/console/console-ansi';

describe('console-ansi', () => {
  it('parses SGR foreground colors, bold, and resets cleanly', () => {
    const out = parseAnsiSegments('\x1b[1;31mFAULT\x1b[0m ok \x1b[32mready\x1b[39m');
    expect(out).toEqual([
      { text: 'FAULT', fg: '#e07a72', bold: true },
      { text: ' ok ', fg: null, bold: false },
      { text: 'ready', fg: '#6cc08b', bold: false },
    ]);
  });

  it('strips non-SGR CSI cursor sequences without dropping text', () => {
    expect(parseAnsiSegments('\x1b[2Khello\x1b[1A!')).toEqual([
      { text: 'hello!', fg: null, bold: false },
    ]);
  });
});
