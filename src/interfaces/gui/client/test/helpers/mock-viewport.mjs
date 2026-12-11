import {
  CHECKPOINT_FLAG_CACHED,
  CHECKPOINT_FLAG_PREFETCHED,
  HistoryGap,
  HistoryPhase,
  REWIND_VIEWPORT_HEADER_BYTES,
  REWIND_VIEWPORT_VERSION,
  ReverseWindowState,
  VIEWPORT_FLAG_HAS_HISTORY,
  VIEWPORT_FLAG_HAS_WINDOW,
  ViewportTagKind,
  WINDOW_BOUND_AT,
  WINDOW_BOUND_END,
  WINDOW_BOUND_START,
  WarmSpanKind,
} from "../../dist/index.js";

function writePos(view, offset, branch, r, phase, o, gap) {
  view.setUint32(offset, branch, true);
  view.setBigUint64(offset + 4, r, true);
  view.setUint8(offset + 12, phase);
  view.setUint32(offset + 13, o, true);
  view.setUint8(offset + 17, gap);
}

export function buildRewindViewportPayload() {
  const tagName = new TextEncoder().encode("main_entered");
  const bodyLen = REWIND_VIEWPORT_HEADER_BYTES + 13 + 24 + (2 + tagName.length + 18) + 16 + 16;
  const packet = new Uint8Array(4 + bodyLen);
  new DataView(packet.buffer).setUint32(0, bodyLen, true);
  const body = packet.subarray(4);
  const v = new DataView(body.buffer, body.byteOffset, body.byteLength);

  v.setUint8(0, REWIND_VIEWPORT_VERSION);
  v.setUint8(1, VIEWPORT_FLAG_HAS_HISTORY | VIEWPORT_FLAG_HAS_WINDOW);
  writePos(v, 2, 0, 128n, HistoryPhase.Cpu0, 12, HistoryGap.Retired);
  v.setUint32(20, 0, true); // viewportBranch
  v.setBigUint64(24, 64n, true); // viewportStartR
  v.setBigUint64(32, 256n, true); // viewportEndR
  v.setBigUint64(40, 512n, true); // totalEndR

  // Window status at offset 48 (88 bytes)
  v.setUint8(48, ReverseWindowState.Ready);
  v.setUint8(49, WINDOW_BOUND_START | WINDOW_BOUND_END | WINDOW_BOUND_AT);
  v.setBigUint64(50, 48n, true); // slots
  v.setBigUint64(58, 32n, true); // cursor
  v.setBigUint64(66, 8192n, true); // usedBytes
  v.setBigUint64(74, 65536n, true); // budgetBytes
  writePos(v, 82, 0, 100n, HistoryPhase.Cpu0, 0, HistoryGap.Retired);
  writePos(v, 100, 0, 148n, HistoryPhase.Cpu0, 0, HistoryGap.Retired);
  writePos(v, 118, 0, 128n, HistoryPhase.Cpu0, 12, HistoryGap.Retired);

  // Counts at offset 136 (12 bytes)
  v.setUint16(136, 1, true); // checkpoints
  v.setUint16(138, 1, true); // warmSpans
  v.setUint16(140, 1, true); // tags
  v.setUint16(142, 1, true); // isrTicks
  v.setUint16(144, 1, true); // hilTicks
  v.setUint16(146, 0, true); // reserved

  let at = REWIND_VIEWPORT_HEADER_BYTES;
  // 1 checkpoint (13B)
  v.setUint32(at, 4, true);
  v.setBigUint64(at + 4, 128n, true);
  body[at + 12] = CHECKPOINT_FLAG_CACHED | CHECKPOINT_FLAG_PREFETCHED;
  at += 13;

  // 1 warm span (24B)
  body[at] = WarmSpanKind.ScrubDelta;
  body[at + 1] = 0;
  v.setUint16(at + 2, 12, true);
  v.setUint32(at + 4, 4, true);
  v.setBigUint64(at + 8, 96n, true);
  v.setBigUint64(at + 16, 160n, true);
  at += 24;

  // 1 semantic tag (2 + name + 18)
  body[at] = ViewportTagKind.AutoTag;
  body[at + 1] = tagName.length;
  body.set(tagName, at + 2);
  writePos(v, at + 2 + tagName.length, 0, 68n, HistoryPhase.Cpu0, 2, HistoryGap.Retired);
  at += 2 + tagName.length + 18;

  // 1 ISR tick (16B)
  v.setBigUint64(at, 120n, true);
  v.setUint32(at + 8, 5, true);
  v.setUint16(at + 12, 15, true);
  body[at + 14] = 0;
  body[at + 15] = 0;
  at += 16;

  // 1 HIL tick (16B)
  v.setBigUint64(at, 132n, true);
  v.setUint32(at + 8, 2, true);
  v.setUint16(at + 12, 7, true);
  body[at + 14] = 0;
  body[at + 15] = 0;
  return packet;
}
