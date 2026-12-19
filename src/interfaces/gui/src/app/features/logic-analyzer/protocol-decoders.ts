import type { LogicChannelInfo, ParsedLogicSnapshot } from 'ra8-rpc-client';
export { createSampleLogicSnapshot } from './logic-sample-capture';

export type DecoderProtocol = 'uart' | 'spi' | 'i2c';

export interface DecodedSpan {
  protocol: DecoderProtocol;
  channelId: number;
  startNs: number;
  endNs: number;
  label: string;
  detail: string;
  value?: number;
  ok: boolean;
}

export interface ChannelSignalTrack {
  channel: LogicChannelInfo;
  events: Array<{ tsNs: number; value: number }>;
}

/** Group sorted transitions by channel ID into per-channel tracks. */
export function buildChannelTracks(snapshot: ParsedLogicSnapshot): Map<number, ChannelSignalTrack> {
  const tracks = new Map<number, ChannelSignalTrack>();
  for (const ch of snapshot.channels) {
    tracks.set(ch.id, { channel: ch, events: [] });
  }
  const sorted = [...snapshot.transitions].sort((a, b) => a.tsNs - b.tsNs);
  for (const tr of sorted) {
    const track = tracks.get(tr.channelId);
    if (track) track.events.push({ tsNs: tr.tsNs, value: tr.value });
  }
  return tracks;
}

/** Sample a channel's digital value at timestamp `tNs` via binary search. */
export function sampleTrackAt(track: ChannelSignalTrack, tNs: number): number {
  let val = track.channel.initial;
  const ev = track.events;
  let lo = 0;
  let hi = ev.length - 1;
  while (lo <= hi) {
    const mid = (lo + hi) >>> 1;
    const item = ev[mid]!;
    if (item.tsNs <= tNs) {
      val = item.value;
      lo = mid + 1;
    } else {
      hi = mid - 1;
    }
  }
  return val;
}

function formatPrintableByte(byte: number): string {
  const hex = `0x${byte.toString(16).toUpperCase().padStart(2, '0')}`;
  if (byte >= 0x20 && byte <= 0x7e) return `${hex} '${String.fromCharCode(byte)}'`;
  return hex;
}

/** Decode 8N1 UART frames from a single digital channel track. */
export function decodeUartTrack(track: ChannelSignalTrack, baudRate = 115200): DecodedSpan[] {
  const bitNs = 1_000_000_000 / Math.max(300, baudRate);
  const spans: DecodedSpan[] = [];
  let prev = track.channel.initial & 1;
  let nextAllowedNs = -1;

  for (const ev of track.events) {
    const cur = ev.value & 1;
    const isFalling = prev === 1 && cur === 0;
    prev = cur;
    if (!isFalling || ev.tsNs < nextAllowedNs) continue;

    const startNs = ev.tsNs;
    let byte = 0;
    for (let bit = 0; bit < 8; bit++) {
      if ((sampleTrackAt(track, startNs + (1.5 + bit) * bitNs) & 1) !== 0) byte |= 1 << bit;
    }
    const stopVal = sampleTrackAt(track, startNs + 9.5 * bitNs) & 1;
    spans.push({
      protocol: 'uart',
      channelId: track.channel.id,
      startNs,
      endNs: Math.round(startNs + 10 * bitNs),
      value: byte,
      label: formatPrintableByte(byte),
      detail: stopVal === 1 ? `UART 8N1 ${baudRate}bps` : 'UART framing error',
      ok: stopVal === 1,
    });
    nextAllowedNs = startNs + 9.2 * bitNs;
  }
  return spans;
}

export interface SpiDecodeConfig {
  sck: ChannelSignalTrack;
  sdo?: ChannelSignalTrack;
  sdi?: ChannelSignalTrack;
  cs?: ChannelSignalTrack;
  cpol?: 0 | 1;
  cpha?: 0 | 1;
}

/** Decode 8-bit SPI transfers clocked on SCK edges (using SDO/SDI controller/peripheral naming). */
export function decodeSpiTracks(cfg: SpiDecodeConfig): DecodedSpan[] {
  const cpol = cfg.cpol ?? 0;
  const cpha = cfg.cpha ?? 0;
  const sampleRising = (cpol === 0 && cpha === 0) || (cpol === 1 && cpha === 1);
  const targetChannelId = cfg.sdo?.channel.id ?? cfg.sdi?.channel.id ?? cfg.sck.channel.id;
  const spans: DecodedSpan[] = [];
  let prevClk = cfg.sck.channel.initial & 1;
  let bitCount = 0;
  let txByte = 0;
  let rxByte = 0;
  let frameStartNs = 0;

  for (const ev of cfg.sck.events) {
    const curClk = ev.value & 1;
    const rising = prevClk === 0 && curClk === 1;
    const falling = prevClk === 1 && curClk === 0;
    prevClk = curClk;

    if (cfg.cs && (sampleTrackAt(cfg.cs, ev.tsNs) & 1) !== 0) {
      bitCount = 0;
      txByte = 0;
      rxByte = 0;
      continue;
    }
    if ((sampleRising && !rising) || (!sampleRising && !falling)) continue;
    if (bitCount === 0) frameStartNs = ev.tsNs;
    txByte = ((txByte << 1) | (cfg.sdo ? sampleTrackAt(cfg.sdo, ev.tsNs) & 1 : 0)) & 0xff;
    rxByte = ((rxByte << 1) | (cfg.sdi ? sampleTrackAt(cfg.sdi, ev.tsNs) & 1 : 0)) & 0xff;
    bitCount += 1;

    if (bitCount === 8) {
      const txHex = `0x${txByte.toString(16).toUpperCase().padStart(2, '0')}`;
      const rxHex = `0x${rxByte.toString(16).toUpperCase().padStart(2, '0')}`;
      const label = cfg.sdo && cfg.sdi ? `TX:${txHex} RX:${rxHex}` : cfg.sdo ? `TX:${txHex}` : `RX:${rxHex}`;
      spans.push({
        protocol: 'spi',
        channelId: targetChannelId,
        startNs: frameStartNs,
        endNs: Math.max(ev.tsNs + 1, frameStartNs + 1),
        value: txByte,
        label,
        detail: `SPI mode ${cpol * 2 + cpha}`,
        ok: true,
      });
      bitCount = 0;
      txByte = 0;
      rxByte = 0;
    }
  }
  return spans;
}

function buildI2cByteSpan(
  channelId: number,
  byteStartNs: number,
  endNs: number,
  shiftByte: number,
  ack: boolean,
  isAddr: boolean
): DecodedSpan {
  const ackLabel = ack ? 'ACK' : 'NACK';
  if (isAddr) {
    const addr7 = shiftByte >>> 1;
    const rw = (shiftByte & 1) === 1 ? 'R' : 'W';
    return {
      protocol: 'i2c',
      channelId,
      startNs: byteStartNs,
      endNs: Math.max(endNs + 1, byteStartNs + 1),
      value: addr7,
      label: `0x${addr7.toString(16).toUpperCase().padStart(2, '0')}:${rw} ${ackLabel}`,
      detail: `I2C Address 0x${addr7.toString(16)} (${rw}) ${ackLabel}`,
      ok: ack,
    };
  }
  return {
    protocol: 'i2c',
    channelId,
    startNs: byteStartNs,
    endNs: Math.max(endNs + 1, byteStartNs + 1),
    value: shiftByte,
    label: `0x${shiftByte.toString(16).toUpperCase().padStart(2, '0')} ${ackLabel}`,
    detail: `I2C Data 0x${shiftByte.toString(16)} ${ackLabel}`,
    ok: ack,
  };
}

/** Decode I2C START, 7-bit address + R/W, data bytes, ACK/NACK, and STOP spans. */
export function decodeI2cTracks(scl: ChannelSignalTrack, sda: ChannelSignalTrack): DecodedSpan[] {
  const merged = [
    ...scl.events.map((e) => ({ tsNs: e.tsNs, bus: 'scl' as const, val: e.value & 1 })),
    ...sda.events.map((e) => ({ tsNs: e.tsNs, bus: 'sda' as const, val: e.value & 1 })),
  ].sort((a, b) => a.tsNs - b.tsNs);

  const spans: DecodedSpan[] = [];
  let sclVal = scl.channel.initial & 1;
  let sdaVal = sda.channel.initial & 1;
  let active = false;
  let expectAddr = false;
  let bitCount = 0;
  let shiftByte = 0;
  let byteStartNs = 0;

  for (const ev of merged) {
    const prevScl = sclVal;
    const prevSda = sdaVal;
    if (ev.bus === 'scl') sclVal = ev.val;
    else sdaVal = ev.val;

    if (ev.bus === 'sda' && sclVal === 1 && prevSda === 1 && sdaVal === 0) {
      active = true;
      expectAddr = true;
      bitCount = 0;
      shiftByte = 0;
      spans.push({
        protocol: 'i2c', channelId: sda.channel.id,
        startNs: ev.tsNs, endNs: ev.tsNs + 50, label: 'START', detail: 'I2C START', ok: true,
      });
      continue;
    }
    if (ev.bus === 'sda' && sclVal === 1 && prevSda === 0 && sdaVal === 1 && active) {
      active = false;
      bitCount = 0;
      spans.push({
        protocol: 'i2c', channelId: sda.channel.id,
        startNs: ev.tsNs, endNs: ev.tsNs + 50, label: 'STOP', detail: 'I2C STOP', ok: true,
      });
      continue;
    }
    if (!active || ev.bus !== 'scl' || prevScl !== 0 || sclVal !== 1) continue;
    if (bitCount === 0) byteStartNs = ev.tsNs;
    if (bitCount < 8) {
      shiftByte = ((shiftByte << 1) | sdaVal) & 0xff;
      bitCount += 1;
    } else {
      spans.push(buildI2cByteSpan(sda.channel.id, byteStartNs, ev.tsNs, shiftByte, sdaVal === 0, expectAddr));
      expectAddr = false;
      bitCount = 0;
      shiftByte = 0;
    }
  }
  return spans;
}

/** Auto-detect and run UART, SPI, and I2C protocol decoders across a logic snapshot. */
export function decodeSnapshotProtocols(snapshot: ParsedLogicSnapshot, uartBaudRate = 115200): DecodedSpan[] {
  const tracks = buildChannelTracks(snapshot);
  const all = Array.from(tracks.values());
  const decoded: DecodedSpan[] = [];

  for (const tr of all) {
    if (tr.channel.kind === 'uart' || /(uart|tx|rx)/i.test(tr.channel.name)) {
      decoded.push(...decodeUartTrack(tr, uartBaudRate));
    }
  }
  const spiCh = all.filter((t) => t.channel.kind === 'spi' || /spi/i.test(t.channel.name));
  const sck = spiCh.find((t) => /(sck|clk)/i.test(t.channel.name));
  if (sck) {
    const sdo = spiCh.find((t) => /(sdo|copi|pico|dout|tx)/i.test(t.channel.name) && t !== sck);
    const sdi = spiCh.find((t) => /(sdi|cipo|poci|din|rx)/i.test(t.channel.name) && t !== sck && t !== sdo);
    const cs = spiCh.find((t) => /(cs|ss|nss|sel)/i.test(t.channel.name));
    decoded.push(...decodeSpiTracks({ sck, sdo, sdi, cs }));
  }
  const scl = all.find((t) => /scl/i.test(t.channel.name));
  const sda = all.find((t) => /sda/i.test(t.channel.name));
  if (scl && sda) decoded.push(...decodeI2cTracks(scl, sda));
  return decoded;
}
