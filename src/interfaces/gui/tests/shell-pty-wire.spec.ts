import { describe, expect, it } from 'vitest';
import {
  CAP_SHELL,
  Method,
  SHELL_MAX_WRITE,
  Topic,
  TypedEventEmitter,
  decodeShellData,
  decodeShellExit,
  decodeShellId,
  dispatchTopicEvent,
  encodeShellId,
  encodeShellOpen,
  encodeShellResize,
  encodeShellWrite,
  encodeSlice,
} from 'ra8-rpc-client';

describe('shell PTY wire codecs', () => {
  it('encodes open, write, resize, and close frames', () => {
    expect(CAP_SHELL).toBe(1 << 24);
    expect(Method.ShellOpen).toBe(0x01b0);
    expect(Method.ShellWrite).toBe(0x01b1);
    expect(Method.ShellResize).toBe(0x01b2);
    expect(Method.ShellClose).toBe(0x01b3);
    expect(Topic.ShellData).toBe(0x0184);
    expect(Topic.ShellExit).toBe(0x0185);

    const opened = encodeShellOpen({ cols: 100, rows: 32, cwd: 'firmware' });
    const openView = new DataView(opened.buffer);
    expect(openView.getUint16(0, true)).toBe(100);
    expect(openView.getUint16(2, true)).toBe(32);
    expect(openView.getUint32(4, true)).toBe(8);

    const idBytes = encodeShellId(7);
    expect(decodeShellId(idBytes)).toBe(7);

    const wr = encodeShellWrite({ id: 7, bytes: new TextEncoder().encode('ls\n') });
    expect(new DataView(wr.buffer).getUint32(0, true)).toBe(7);
    expect(new DataView(wr.buffer).getUint32(4, true)).toBe(3);

    expect(() =>
      encodeShellWrite({ id: 7, bytes: new Uint8Array(SHELL_MAX_WRITE + 1) })
    ).toThrow(/exceeds/);

    const rsz = encodeShellResize({ id: 7, cols: 120, rows: 40 });
    const rszView = new DataView(rsz.buffer);
    expect(rszView.getUint32(0, true)).toBe(7);
    expect(rszView.getUint16(4, true)).toBe(120);
    expect(rszView.getUint16(6, true)).toBe(40);
  });

  it('decodes shell_data and shell_exit topic events', () => {
    const rawText = new TextEncoder().encode('PTY_OK\r\n');
    const slice = encodeSlice(rawText);
    const dataFrame = new Uint8Array(4 + slice.length);
    new DataView(dataFrame.buffer).setUint32(0, 3, true);
    dataFrame.set(slice, 4);
    const decodedData = decodeShellData(dataFrame);
    expect(decodedData.id).toBe(3);
    expect(new TextDecoder().decode(decodedData.bytes)).toBe('PTY_OK\r\n');

    const exitFrame = new Uint8Array(8);
    const exitView = new DataView(exitFrame.buffer);
    exitView.setUint32(0, 3, true);
    exitView.setInt32(4, 130, true);
    const decodedExit = decodeShellExit(exitFrame);
    expect(decodedExit).toEqual({ id: 3, exitCode: 130 });

    const emitter = new TypedEventEmitter();
    const seen: unknown[] = [];
    emitter.on('shell_data', (e) => seen.push(e));
    emitter.on('shell_exit', (e) => seen.push(e));
    dispatchTopicEvent(emitter, Topic.ShellData, dataFrame);
    dispatchTopicEvent(emitter, Topic.ShellExit, exitFrame);
    expect(seen.length).toBe(2);
  });
});
