import {
  CHECKPOINT_FLAG_CACHED,
  CHECKPOINT_FLAG_PREFETCHED,
  Core,
  HistoryGap,
  HistoryPhase,
  LineOrder,
  Method,
  RA8RpcClient,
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
  decodeDiff,
  decodeNavQueryResult,
  decodeRewindViewportResult,
  encodeBookmarkSetArgs,
  encodeRewindViewportQueryArgs,
  encodeSeek,
} from 'ra8-rpc-client';
import { normalizeSeekTarget } from '../../../src/app/core/stores/rewind-helpers';

function writePos(view: DataView, offset: number, branch: number, r: bigint, phase: number, o: number, gap: number) {
  view.setUint32(offset, branch, true);
  view.setBigUint64(offset + 4, r, true);
  view.setUint8(offset + 12, phase);
  view.setUint32(offset + 13, o, true);
  view.setUint8(offset + 17, gap);
}

function buildViewportReply(): Uint8Array {
  const tag = new TextEncoder().encode('boot_done');
  const bodyLen = REWIND_VIEWPORT_HEADER_BYTES + 13 + 24 + (2 + tag.length + 18) + 16 + 16;
  const buf = new Uint8Array(4 + bodyLen);
  new DataView(buf.buffer).setUint32(0, bodyLen, true);
  const body = buf.subarray(4);
  const v = new DataView(body.buffer, body.byteOffset, body.byteLength);
  v.setUint8(0, REWIND_VIEWPORT_VERSION);
  v.setUint8(1, VIEWPORT_FLAG_HAS_HISTORY | VIEWPORT_FLAG_HAS_WINDOW);
  writePos(v, 2, 0, 96n, HistoryPhase.Cpu0, 4, HistoryGap.Retired);
  v.setUint32(20, 0, true);
  v.setBigUint64(24, 32n, true);
  v.setBigUint64(32, 160n, true);
  v.setBigUint64(40, 200n, true);
  v.setUint8(48, ReverseWindowState.Ready);
  v.setUint8(49, WINDOW_BOUND_START | WINDOW_BOUND_END | WINDOW_BOUND_AT);
  v.setBigUint64(50, 24n, true);
  v.setBigUint64(58, 12n, true);
  v.setBigUint64(66, 4096n, true);
  v.setBigUint64(74, 32768n, true);
  writePos(v, 82, 0, 80n, HistoryPhase.Cpu0, 0, HistoryGap.Retired);
  writePos(v, 100, 0, 104n, HistoryPhase.Cpu0, 0, HistoryGap.Retired);
  writePos(v, 118, 0, 96n, HistoryPhase.Cpu0, 4, HistoryGap.Retired);
  v.setUint16(136, 1, true);
  v.setUint16(138, 1, true);
  v.setUint16(140, 1, true);
  v.setUint16(142, 1, true);
  v.setUint16(144, 1, true);
  let at = REWIND_VIEWPORT_HEADER_BYTES;
  v.setUint32(at, 2, true);
  v.setBigUint64(at + 4, 96n, true);
  body[at + 12] = CHECKPOINT_FLAG_CACHED | CHECKPOINT_FLAG_PREFETCHED;
  at += 13;
  body[at] = WarmSpanKind.ScrubDelta;
  v.setUint16(at + 2, 8, true);
  v.setUint32(at + 4, 2, true);
  v.setBigUint64(at + 8, 64n, true);
  v.setBigUint64(at + 16, 128n, true);
  at += 24;
  body[at] = ViewportTagKind.AutoTag;
  body[at + 1] = tag.length;
  body.set(tag, at + 2);
  writePos(v, at + 2 + tag.length, 0, 40n, HistoryPhase.Cpu0, 0, HistoryGap.Retired);
  at += 2 + tag.length + 18;
  v.setBigUint64(at, 88n, true);
  v.setUint32(at + 8, 3, true);
  v.setUint16(at + 12, 3, true);
  body[at + 14] = 0;
  body[at + 15] = 1;
  at += 16;
  v.setBigUint64(at, 92n, true);
  v.setUint32(at + 8, 1, true);
  v.setUint16(at + 12, 2, true);
  body[at + 14] = 1;
  return buf;
}

describe('Rewind viewport, bookmark, diff 45B, setMarker 43B, and @r seek codecs', () => {
  it('normalizes @r round targets and encodes seekTo(@r) requests', async () => {
    expect(normalizeSeekTarget('@r128')).toBe('@r128');
    expect(normalizeSeekTarget('@R64')).toBe('@r64');
    expect(normalizeSeekTarget('@42')).toBe('@r42');
    expect(normalizeSeekTarget('@250us')).toBe('250us');
    expect(normalizeSeekTarget('128')).toBe('iter 128');

    const sent: Array<{ method: number; args: Uint8Array }> = [];
    const client = new RA8RpcClient();
    client.call = async (method: number, args: Uint8Array) => {
      sent.push({ method, args });
      return new Uint8Array([1]);
    };
    expect(await client.seekTo(128n)).toBe(true);
    expect(await client.seekTo('@r64')).toBe(true);
    expect(sent[0]?.method).toBe(Method.Seek);
    expect(Array.from(sent[0]!.args)).toEqual(Array.from(encodeSeek('@r128')));
    expect(Array.from(sent[1]!.args)).toEqual(Array.from(encodeSeek('@r64')));
  });

  it('decodes exact 45-byte DiffWire header and 43-byte NavQueryResult for setMarker/bookmarkSet', async () => {
    const body = new Uint8Array(45);
    const v = new DataView(body.buffer);
    v.setUint16(6, 9, true);
    writePos(v, 8, 0, 10n, HistoryPhase.Cpu0, 1, HistoryGap.Retired);
    writePos(v, 26, 0, 20n, HistoryPhase.Cpu1, 2, HistoryGap.Polled);
    v.setUint8(44, LineOrder.Lt);
    const framed = new Uint8Array(4 + body.length);
    new DataView(framed.buffer).setUint32(0, body.length, true);
    framed.set(body, 4);

    const diff = decodeDiff(framed);
    expect(diff.frames).toBe(9);
    expect(diff.a.r).toBe(10n);
    expect(diff.b.phase).toBe(HistoryPhase.Cpu1);
    expect(diff.order).toBe(LineOrder.Lt);

    const truncated = new Uint8Array(4 + 32);
    new DataView(truncated.buffer).setUint32(0, 32, true);
    expect(() => decodeDiff(truncated)).toThrow(/45 bytes/);

    const nav = new Uint8Array(43);
    const nv = new DataView(nav.buffer);
    nv.setUint8(0, 1);
    nv.setUint32(1, 0, true);
    nv.setBigUint64(5, 77n, true);
    nv.setBigUint64(35, 123456n, true);
    expect(decodeNavQueryResult(nav).r).toBe(77n);

    const bmArgs = encodeBookmarkSetArgs({
      name: 'first_frame',
      position: { branch: 0, r: 77n, phase: HistoryPhase.Board, o: 0, gap: HistoryGap.Retired },
    });
    expect(bmArgs.length).toBe(4 + 11 + 19);

    const client = new RA8RpcClient();
    let seenMethod = 0;
    client.call = async (method: number) => {
      seenMethod = method;
      return nav;
    };
    const res = await client.bookmarkSet({ name: 'first_frame' });
    expect(seenMethod).toBe(Method.BookmarkSet);
    expect(res.found).toBe(true);
    expect(res.r).toBe(77n);
  });

  it('encodes and decodes rewindViewportQuery in a single <=64KiB frame', async () => {
    const req = encodeRewindViewportQueryArgs({ startR: 32n, endR: 160n, maxTicks: 64 });
    expect(req.length).toBe(23);

    const reply = buildViewportReply();
    expect(reply.length).toBeLessThanOrEqual(65536);
    const vp = decodeRewindViewportResult(reply);
    expect(vp.hasHistory).toBe(true);
    expect(vp.hasWindow).toBe(true);
    expect(vp.cursor.r).toBe(96n);
    expect(vp.window.state).toBe(ReverseWindowState.Ready);
    expect(vp.window.start?.r).toBe(80n);
    expect(vp.checkpoints[0]?.cached).toBe(true);
    expect(vp.warmSpans[0]?.kind).toBe(WarmSpanKind.ScrubDelta);
    expect(vp.tags[0]?.name).toBe('boot_done');
    expect(vp.isrTicks[0]?.hasFault).toBe(true);
    expect(vp.hilTicks[0]?.source).toBe(1);

    const client = new RA8RpcClient();
    let called = 0;
    client.call = async (method: number) => {
      called = method;
      return reply;
    };
    const rpcVp = await client.rewindViewportQuery({ startR: 32n, endR: 160n });
    expect(called).toBe(Method.RewindViewportQuery);
    expect(rpcVp.checkpoints[0]?.id).toBe(2);
    expect(rpcVp.cursor.branch).toBe(Core.Cpu0);
  });
});
