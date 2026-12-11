import { describe, expect, it } from 'vitest';
import {
  decodeConsoleSegments,
  isCrashOrFaultLine,
} from '../../../src/app/features/console/console-crash-decoder';

describe('console-crash-decoder', () => {
  it('detects HardFault and crash lines and decodes ANSI + ELF symbols', () => {
    expect(isCrashOrFaultLine('*** HardFault at PC=0x02000108 ***')).toBe(true);
    expect(isCrashOrFaultLine('\x1b[31mHardFault\x1b[0m at PC=0x02000108')).toBe(true);
    expect(isCrashOrFaultLine('uart ready')).toBe(false);

    const syms = [
      { address: 0x02000100, size: 32, name: 'sensor_tick', kind: 'func' as const },
      { address: 0x02000200, size: 16, name: 'main', kind: 'func' as const },
    ];
    const segs = decodeConsoleSegments('\x1b[31mHardFault\x1b[0m pc=0x02000108', syms, true);
    expect(segs).toEqual([
      { text: 'HardFault', fg: '#e07a72', bold: false, symbol: null, address: null },
      { text: ' pc=', fg: null, bold: false, symbol: null, address: null },
      {
        text: '0x02000108',
        fg: null,
        bold: false,
        symbol: 'sensor_tick+0x8',
        address: 0x02000108,
      },
    ]);
  });
});
