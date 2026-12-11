import { describe, expect, it } from 'vitest';
import {
  Method,
  TARGET_FLASH_MAX_CHUNK,
  Topic,
  TypedEventEmitter,
  decodeTargetProgress,
  dispatchTopicEvent,
  encodeProfileToggle,
  encodeTargetFlashBegin,
  encodeTargetFlashChunk,
  encodeTargetFlashCommit,
  encodeTargetFlashReceipt,
  encodeText,
} from 'ra8-rpc-client';

describe('target flash, progress, and profile toggle wire codecs', () => {
  it('encodes target flash begin, chunk, commit, and receipt frames', () => {
    expect(Method.TargetFlashBegin).toBe(0x0194);
    expect(Method.TargetFlashChunk).toBe(0x0195);
    expect(Method.TargetFlashCommit).toBe(0x0196);
    expect(Method.TargetFlashReceipt).toBe(0x0197);
    expect(Method.StepBack).toBe(0x01a2);
    expect(Method.SetProfileFolded).toBe(0x01aa);
    expect(Topic.TargetProgress).toBe(0x0183);

    const begin = encodeTargetFlashBegin({ totalLen: 4096, checksum: 0xdeadbeef });
    expect(begin.length).toBe(12);
    const beginView = new DataView(begin.buffer);
    expect(beginView.getBigUint64(0, true)).toBe(4096n);
    expect(beginView.getUint32(8, true)).toBe(0xdeadbeef);

    const chunk = encodeTargetFlashChunk({ offset: 512, bytes: new Uint8Array([1, 2, 3, 4]) });
    const chunkView = new DataView(chunk.buffer);
    expect(chunkView.getBigUint64(0, true)).toBe(512n);
    expect(chunkView.getUint32(8, true)).toBe(4);
    expect(Array.from(chunk.slice(12))).toEqual([1, 2, 3, 4]);

    expect(() =>
      encodeTargetFlashChunk({ offset: 0, bytes: new Uint8Array(TARGET_FLASH_MAX_CHUNK + 1) })
    ).toThrow(/exceeds/);

    const sel = {
      hostId: 'h1',
      probeId: 'p1',
      boardId: 'b1',
      generation: 7n,
      disambiguation: 'usb-0',
    };
    const commit = encodeTargetFlashCommit({ ...sel, reset: true, uart: false });
    expect(commit[commit.length - 2]).toBe(1);
    expect(commit[commit.length - 1]).toBe(0);

    const receipt = encodeTargetFlashReceipt({
      ...sel,
      receipt: 'build/app.elf',
      reset: false,
      uart: true,
    });
    expect(receipt[receipt.length - 2]).toBe(0);
    expect(receipt[receipt.length - 1]).toBe(1);
  });

  it('decodes target_progress topic events and dispatches them', () => {
    const stage = encodeText('flashing', 64, 'stage');
    const json = encodeText('{"pct":50}', 4096, 'json');
    const payload = new Uint8Array(8 + stage.length + json.length);
    new DataView(payload.buffer).setBigUint64(0, 9n, true);
    payload.set(stage, 8);
    payload.set(json, 8 + stage.length);

    const decoded = decodeTargetProgress(payload);
    expect(decoded).toEqual({ sequence: 9n, stage: 'flashing', json: '{"pct":50}' });

    const emitter = new TypedEventEmitter();
    const seen: unknown[] = [];
    emitter.on('target_progress', (ev) => seen.push(ev));
    dispatchTopicEvent(emitter, Topic.TargetProgress, payload);
    expect(seen).toEqual([decoded]);
  });

  it('encodes runtime set_profile_folded request', () => {
    const on = encodeProfileToggle(true, 500);
    expect(on.length).toBe(5);
    expect(on[0]).toBe(1);
    expect(new DataView(on.buffer).getUint32(1, true)).toBe(500);

    const off = encodeProfileToggle(false, 0);
    expect(off[0]).toBe(0);
    expect(new DataView(off.buffer).getUint32(1, true)).toBe(0);
  });
});
