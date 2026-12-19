import type { LogicTransition, ParsedLogicSnapshot } from 'ra8-rpc-client';

/** Build a deterministic multi-bus capture (UART + SPI + I2C) for offline demo/testing. */
export function createSampleLogicSnapshot(): ParsedLogicSnapshot {
  const transitions: LogicTransition[] = [];
  const bitNs = Math.round(1_000_000_000 / 115200);
  // UART TX (ch 0): "OK" (0x4F, 0x4B)
  let t = 5_000;
  for (const ch of [0x4f, 0x4b]) {
    transitions.push({ tsNs: t, channelId: 0, value: 0 });
    t += bitNs;
    for (let b = 0; b < 8; b++) {
      transitions.push({ tsNs: t, channelId: 0, value: (ch >>> b) & 1 });
      t += bitNs;
    }
    transitions.push({ tsNs: t, channelId: 0, value: 1 });
    t += bitNs * 2;
  }
  // SPI (ch 1=SCK, ch 2=SDO, ch 3=CS): byte 0xA5
  let st = 12_000;
  transitions.push({ tsNs: st - 1000, channelId: 3, value: 0 });
  const spiByte = 0xa5;
  for (let b = 7; b >= 0; b--) {
    transitions.push({ tsNs: st, channelId: 2, value: (spiByte >>> b) & 1 });
    transitions.push({ tsNs: st + 500, channelId: 1, value: 1 });
    transitions.push({ tsNs: st + 1500, channelId: 1, value: 0 });
    st += 2000;
  }
  transitions.push({ tsNs: st + 500, channelId: 3, value: 1 });
  // I2C (ch 4=SCL, ch 5=SDA): START, addr 0x50 W ACK, data 0x42 ACK, STOP
  let it = 40_000;
  transitions.push({ tsNs: it, channelId: 5, value: 0 });
  it += 1000;
  transitions.push({ tsNs: it, channelId: 4, value: 0 });
  for (const byteVal of [(0x50 << 1) | 0, 0x42]) {
    for (let b = 7; b >= 0; b--) {
      it += 500;
      transitions.push({ tsNs: it, channelId: 5, value: (byteVal >>> b) & 1 });
      it += 500;
      transitions.push({ tsNs: it, channelId: 4, value: 1 });
      it += 1000;
      transitions.push({ tsNs: it, channelId: 4, value: 0 });
    }
    it += 500;
    transitions.push({ tsNs: it, channelId: 5, value: 0 });
    it += 500;
    transitions.push({ tsNs: it, channelId: 4, value: 1 });
    it += 1000;
    transitions.push({ tsNs: it, channelId: 4, value: 0 });
  }
  it += 500;
  transitions.push({ tsNs: it, channelId: 5, value: 0 });
  it += 500;
  transitions.push({ tsNs: it, channelId: 4, value: 1 });
  it += 1000;
  transitions.push({ tsNs: it, channelId: 5, value: 1 });

  return {
    schemaVersion: 1,
    nowNs: 220_000,
    totalEvents: transitions.length,
    truncated: false,
    channels: [
      { id: 0, name: 'UART0_TX', kind: 'uart', width: 1, initial: 1 },
      { id: 1, name: 'SPI0_SCK', kind: 'spi', width: 1, initial: 0 },
      { id: 2, name: 'SPI0_SDO', kind: 'spi', width: 1, initial: 0 },
      { id: 3, name: 'SPI0_CS', kind: 'spi', width: 1, initial: 1 },
      { id: 4, name: 'I2C0_SCL', kind: 'i2c', width: 1, initial: 1 },
      { id: 5, name: 'I2C0_SDA', kind: 'i2c', width: 1, initial: 1 },
    ],
    transitions,
  };
}
