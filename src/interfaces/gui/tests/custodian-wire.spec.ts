import { describe, expect, it } from 'vitest';
import {
  CAP_CUSTODIAN,
  CAP_ROLE_OBSERVER,
  decodeCustodianEvent,
  decodeCustodianJsonText,
  dispatchTopicEvent,
  encodeCustodianCancelWait,
  encodeCustodianExtend,
  encodeCustodianOverview,
  encodeCustodianRelease,
  encodeCustodianTake,
  encodeText,
  ErrorCode,
  Method,
  Topic,
  TypedEventEmitter,
} from '../client/src/index';

describe('custodian wire codecs and observer constants', () => {
  it('exposes custodian capability, observer capability, opcodes, topic, and read-only error code', () => {
    expect(CAP_CUSTODIAN).toBe(1 << 25);
    expect(CAP_ROLE_OBSERVER).toBe(1 << 26);
    expect(ErrorCode.ReadOnly).toBe(0x0105);
    expect(Method.CustodianOverview).toBe(0x01c0);
    expect(Method.CustodianTake).toBe(0x01c1);
    expect(Method.CustodianExtend).toBe(0x01c2);
    expect(Method.CustodianRelease).toBe(0x01c3);
    expect(Method.CustodianCancelWait).toBe(0x01c4);
    expect(Topic.CustodianEvent).toBe(0x0186);
  });

  it('encodes overview, release, and extend args', () => {
    const ov = encodeCustodianOverview('ra8p1-bench-0');
    expect(decodeCustodianJsonText(ov)).toBe('ra8p1-bench-0');

    const rel = encodeCustodianRelease('ra8p1-bench-0');
    expect(decodeCustodianJsonText(rel)).toBe('ra8p1-bench-0');

    const ext = encodeCustodianExtend({ boardId: 'b0', durationSeconds: 900 });
    const extView = new DataView(ext.buffer, ext.byteOffset, ext.byteLength);
    expect(extView.getUint32(0, true)).toBe(2);
    expect(extView.getInt32(6, true)).toBe(900);
  });

  it('encodes take and cancel-wait args in little-endian wire order', () => {
    const take = encodeCustodianTake({
      boardId: 'b1',
      durationSeconds: 1200,
      why: 'debug',
      haltPreservedHuman: true,
    });
    const takeView = new DataView(take.buffer, take.byteOffset, take.byteLength);
    expect(takeView.getUint32(0, true)).toBe(2);
    expect(takeView.getInt32(6, true)).toBe(1200);
    expect(takeView.getUint32(10, true)).toBe(5);
    expect(take[take.length - 1]).toBe(1);

    const cancel = encodeCustodianCancelWait({
      boardId: 'b1',
      waiterId: 'w9',
      expectedVersion: 42n,
    });
    const cancelView = new DataView(cancel.buffer, cancel.byteOffset, cancel.byteLength);
    expect(cancelView.getBigUint64(cancel.length - 8, true)).toBe(42n);
  });

  it('decodes and dispatches custodian events on Topic.CustodianEvent', () => {
    const board = encodeText('ra8p1-bench-0');
    const json = encodeText('{"lease_id":"L1"}');
    const frame = new Uint8Array(1 + board.length + json.length);
    frame[0] = 2;
    frame.set(board, 1);
    frame.set(json, 1 + board.length);

    const decoded = decodeCustodianEvent(frame);
    expect(decoded).toEqual({ kind: 2, boardId: 'ra8p1-bench-0', json: '{"lease_id":"L1"}' });

    const emitter = new TypedEventEmitter();
    const seen: string[] = [];
    emitter.on('custodian_event', (evt) => seen.push(`${evt.kind}:${evt.boardId}:${evt.json}`));
    dispatchTopicEvent(emitter, Topic.CustodianEvent, frame);
    expect(seen).toEqual(['2:ra8p1-bench-0:{"lease_id":"L1"}']);
  });
});
