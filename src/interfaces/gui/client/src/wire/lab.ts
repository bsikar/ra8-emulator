/**
 * Virtual Lab wire codecs: logic analyzer snapshot (0x01AD) and audio PCM poll (0x01AE).
 */

import { decodeUtf8, readSlice } from "../transport/envelope.js";

export enum LogicSnapshotFormat {
  Json = 0,
  Vcd = 1,
}

export interface LogicSnapshotArgs {
  sinceNs?: bigint | number;
  untilNs?: bigint | number;
  maxEvents?: number;
  format?: LogicSnapshotFormat;
}

export interface LogicSnapshotReply {
  format: LogicSnapshotFormat;
  nowNs: bigint;
  totalEvents: bigint;
  returnedEvents: number;
  truncated: boolean;
  data: Uint8Array;
}

export type LogicChannelKind = "gpio" | "spi" | "i2c" | "uart" | "pwm" | "glcdc";

export interface LogicChannelInfo {
  id: number;
  name: string;
  kind: LogicChannelKind;
  width: number;
  initial: number;
}

export interface LogicTransition {
  tsNs: number;
  channelId: number;
  value: number;
}

export interface ParsedLogicSnapshot {
  schemaVersion: number;
  nowNs: number;
  totalEvents: number;
  channels: LogicChannelInfo[];
  transitions: LogicTransition[];
  truncated: boolean;
}

export interface AudioPollArgs {
  sinceSeq?: bigint | number;
  maxSamples?: number;
}

export interface AudioPollReply {
  sampleRate: number;
  channels: number;
  bitsPerSample: number;
  nextSeq: bigint;
  droppedSamples: bigint;
  pcmLe16: Uint8Array;
}

const VALID_KINDS = new Set<string>(["gpio", "spi", "i2c", "uart", "pwm", "glcdc"]);

/** Encode LogicSnapshotArgs (21 bytes LE) for lab_logic_snapshot (0x01AD). */
export function encodeLogicSnapshotArgs(args: LogicSnapshotArgs = {}): Uint8Array {
  const buf = new Uint8Array(21);
  const view = new DataView(buf.buffer);
  view.setBigUint64(0, BigInt(args.sinceNs ?? 0n), true);
  view.setBigUint64(8, BigInt(args.untilNs ?? 0n), true);
  view.setUint32(16, (args.maxEvents ?? 0) >>> 0, true);
  view.setUint8(20, (args.format ?? LogicSnapshotFormat.Json) & 0xff);
  return buf;
}

/** Decode LogicSnapshotReply for lab_logic_snapshot (0x01AD). */
export function decodeLogicSnapshotReply(data: Uint8Array): LogicSnapshotReply {
  if (data.length < 26) {
    throw new Error("Truncated LogicSnapshotReply");
  }
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const formatRaw = view.getUint8(0);
  if (formatRaw !== LogicSnapshotFormat.Json && formatRaw !== LogicSnapshotFormat.Vcd) {
    throw new Error(`Unsupported LogicSnapshotReply format: ${formatRaw}`);
  }
  const nowNs = view.getBigUint64(1, true);
  const totalEvents = view.getBigUint64(9, true);
  const returnedEvents = view.getUint32(17, true);
  const truncated = view.getUint8(21) !== 0;
  const offset = { val: 22 };
  const payload = readSlice(data, offset);
  return {
    format: formatRaw as LogicSnapshotFormat,
    nowNs,
    totalEvents,
    returnedEvents,
    truncated,
    data: new Uint8Array(payload),
  };
}

/** Parse JSON payload produced by lab_logic_snapshot(format=Json). */
export function parseLogicSnapshotJson(bytes: Uint8Array): ParsedLogicSnapshot {
  const raw = JSON.parse(decodeUtf8(bytes)) as Record<string, unknown>;
  const schemaVersion = typeof raw["schema_version"] === "number" ? raw["schema_version"] : 1;
  const nowNs = typeof raw["now_ns"] === "number" ? raw["now_ns"] : 0;
  const totalEvents = typeof raw["total_events"] === "number" ? raw["total_events"] : 0;
  const truncated = Boolean(raw["truncated"]);
  const rawChannels = Array.isArray(raw["channels"]) ? raw["channels"] : [];
  const channels: LogicChannelInfo[] = [];
  for (const item of rawChannels) {
    if (!item || typeof item !== "object") continue;
    const rec = item as Record<string, unknown>;
    const rawKind = typeof rec["kind"] === "string" ? rec["kind"] : "gpio";
    const kind: LogicChannelKind = VALID_KINDS.has(rawKind) ? (rawKind as LogicChannelKind) : "gpio";
    channels.push({
      id: typeof rec["id"] === "number" ? rec["id"] : channels.length,
      name: typeof rec["name"] === "string" ? rec["name"] : `CH${channels.length}`,
      kind,
      width: typeof rec["width"] === "number" ? rec["width"] : 1,
      initial: typeof rec["initial"] === "number" ? rec["initial"] >>> 0 : 0,
    });
  }
  const rawTrans = Array.isArray(raw["transitions"]) ? raw["transitions"] : [];
  const transitions: LogicTransition[] = [];
  for (const row of rawTrans) {
    if (!Array.isArray(row) || row.length < 3) continue;
    const tsNs = Number(row[0] ?? 0);
    const channelId = Number(row[1] ?? 0);
    const value = Number(row[2] ?? 0) >>> 0;
    if (Number.isFinite(tsNs) && Number.isFinite(channelId)) {
      transitions.push({ tsNs, channelId, value });
    }
  }
  return { schemaVersion, nowNs, totalEvents, channels, transitions, truncated };
}

/** Encode AudioPollArgs (12 bytes LE) for lab_audio_poll (0x01AE). */
export function encodeAudioPollArgs(args: AudioPollArgs = {}): Uint8Array {
  const buf = new Uint8Array(12);
  const view = new DataView(buf.buffer);
  view.setBigUint64(0, BigInt(args.sinceSeq ?? 0n), true);
  view.setUint32(8, (args.maxSamples ?? 0) >>> 0, true);
  return buf;
}

/** Decode AudioPollReply for lab_audio_poll (0x01AE). */
export function decodeAudioPollReply(data: Uint8Array): AudioPollReply {
  if (data.length < 26) {
    throw new Error("Truncated AudioPollReply");
  }
  const view = new DataView(data.buffer, data.byteOffset, data.byteLength);
  const sampleRate = view.getUint32(0, true);
  const channels = view.getUint8(4);
  const bitsPerSample = view.getUint8(5);
  const nextSeq = view.getBigUint64(6, true);
  const droppedSamples = view.getBigUint64(14, true);
  const offset = { val: 22 };
  const pcm = readSlice(data, offset);
  return {
    sampleRate,
    channels,
    bitsPerSample,
    nextSeq,
    droppedSamples,
    pcmLe16: new Uint8Array(pcm),
  };
}

/** Convert little-endian s16 PCM bytes to an Int16Array safely regardless of alignment. */
export function pcmLe16ToInt16(bytes: Uint8Array): Int16Array {
  const count = Math.floor(bytes.byteLength / 2);
  const out = new Int16Array(count);
  const view = new DataView(bytes.buffer, bytes.byteOffset, count * 2);
  for (let i = 0; i < count; i++) {
    out[i] = view.getInt16(i * 2, true);
  }
  return out;
}
