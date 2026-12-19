import assert from "node:assert/strict";
import {
  DEFAULT_CLIENT_CAPS,
  Kind,
  LogicSnapshotFormat,
  RA8RpcClient,
  WasmWorkerTransport,
  createSharedAudioRing,
  createSharedFramebuffer,
  decodeAudioPollReply,
  decodeLogicSnapshotReply,
  decodeRa8Bundle,
  decodeRequest,
  encodeAudioPollArgs,
  encodeBundlePermalinkHash,
  encodeFrame,
  encodeHello,
  encodeLogicSnapshotArgs,
  encodeRa8Bundle,
  encodeResponse,
  encodeSlice,
  encodeUrlPermalinkHash,
  encodeUtf8,
  parseBundlePermalinkHash,
  parseLogicSnapshotJson,
  pcmLe16ToInt16,
  readSharedAudioSamples,
  readSharedFramebuffer,
  sharedAudioAvailable,
  splitFrames,
  writeSharedAudioSamples,
  writeSharedFramebuffer,
} from "../../dist/index.js";

function handleMockRpcFrame(worker, data) {
  const { frames } = splitFrames(new Uint8Array(data));
  for (const frame of frames) {
    if (frame.kind === Kind.Hello) {
      const reply = encodeFrame(Kind.Hello, encodeHello(DEFAULT_CLIENT_CAPS));
      queueMicrotask(() => worker.onmessage?.({ data: { type: "rpc-bytes", data: reply.buffer } }));
    } else if (frame.kind === Kind.Request) {
      const req = decodeRequest(frame.payload);
      const resp = encodeFrame(Kind.Response, encodeResponse(req.id, true, new Uint8Array([1])));
      queueMicrotask(() => worker.onmessage?.({ data: { type: "rpc-bytes", data: resp.buffer } }));
    }
  }
}

function createMockWasmWorker() {
  let mode = "postMessage";
  let fbSab = null;
  let audioSab = null;
  const worker = {
    onmessage: null,
    onerror: null,
    terminated: false,
    postMessage(msg) {
      if (msg.type === "init") {
        mode = msg.mode;
        fbSab = msg.fbSab ?? null;
        audioSab = msg.audioSab ?? null;
        queueMicrotask(() => worker.onmessage?.({ data: { type: "ready", abiVersion: 1, mode } }));
        return;
      }
      if (msg.type === "rpc-frame") handleMockRpcFrame(worker, msg.data);
      if (msg.type === "refresh-fb") {
        const rgba = new Uint8Array([10, 20, 30, 255, 40, 50, 60, 255, 70, 80, 90, 255, 100, 110, 120, 255]);
        if (fbSab) {
          writeSharedFramebuffer(fbSab, 2, 2, rgba, 1);
          worker.onmessage?.({ data: { type: "fb-sab-notify", generation: 1, width: 2, height: 2 } });
        } else {
          worker.onmessage?.({
            data: {
              type: "fb-frame", width: 2, height: 2, generation: 1,
              dirtyX: 0, dirtyY: 0, dirtyW: 2, dirtyH: 2, rgba: rgba.buffer,
            },
          });
        }
      }
      if (msg.type === "tick" && audioSab) {
        writeSharedAudioSamples(audioSab, new Int16Array([1000, -1000]));
      }
    },
    terminate() {
      worker.terminated = true;
    },
  };
  return worker;
}

function testLabCodecs() {
  const logicArgs = encodeLogicSnapshotArgs({
    sinceNs: 1000n, untilNs: 5000n, maxEvents: 256, format: LogicSnapshotFormat.Json,
  });
  assert.equal(logicArgs.length, 21);
  const jsonText = JSON.stringify({
    schema_version: 1,
    now_ns: 4500,
    total_events: 2,
    channels: [{ id: 0, name: "UART_TX", kind: "uart", width: 1, initial: 1 }],
    transitions: [[1000, 0, 0], [2000, 0, 1]],
    truncated: false,
  });
  const jsonSlice = encodeSlice(encodeUtf8(jsonText));
  const replyBuf = new Uint8Array(22 + jsonSlice.length);
  const dv = new DataView(replyBuf.buffer);
  dv.setUint8(0, LogicSnapshotFormat.Json);
  dv.setBigUint64(1, 4500n, true);
  dv.setBigUint64(9, 2n, true);
  dv.setUint32(17, 2, true);
  dv.setUint8(21, 0);
  replyBuf.set(jsonSlice, 22);
  const decoded = decodeLogicSnapshotReply(replyBuf);
  assert.equal(decoded.nowNs, 4500n);
  const parsed = parseLogicSnapshotJson(decoded.data);
  assert.equal(parsed.channels[0].name, "UART_TX");
  assert.equal(parsed.transitions.length, 2);

  assert.equal(encodeAudioPollArgs({ sinceSeq: 42n, maxSamples: 512 }).length, 12);
  const pcmSlice = encodeSlice(new Uint8Array([0x00, 0x01, 0xff, 0xfe]));
  const audioReply = new Uint8Array(22 + pcmSlice.length);
  const adv = new DataView(audioReply.buffer);
  adv.setUint32(0, 48000, true);
  adv.setUint8(4, 2);
  adv.setUint8(5, 16);
  adv.setBigUint64(6, 44n, true);
  adv.setBigUint64(14, 0n, true);
  audioReply.set(pcmSlice, 22);
  const aDec = decodeAudioPollReply(audioReply);
  assert.equal(aDec.sampleRate, 48000);
  assert.deepEqual([...pcmLe16ToInt16(aDec.pcmLe16)], [256, -257]);
}

function testSabHelpers() {
  const fbSab = createSharedFramebuffer(64);
  assert.equal(writeSharedFramebuffer(fbSab, 2, 2, new Uint8Array(16).fill(0xaa), 3), true);
  const snap = readSharedFramebuffer(fbSab, 0);
  assert.ok(snap);
  assert.equal(snap.generation, 3);
  assert.equal(snap.rgba[0], 0xaa);
  assert.equal(readSharedFramebuffer(fbSab, 3), null);

  const audioSab = createSharedAudioRing(48000, 2, 16);
  assert.equal(writeSharedAudioSamples(audioSab, new Int16Array([10, -20, 30, -40])), 4);
  assert.equal(sharedAudioAvailable(audioSab), 4);
  const out = new Int16Array(4);
  assert.equal(readSharedAudioSamples(audioSab, out), 4);
  assert.deepEqual([...out], [10, -20, 30, -40]);
}

async function testWasmTransport() {
  for (const forceFallback of [false, true]) {
    let receivedFrame = null;
    const transport = new WasmWorkerTransport({
      forceFallback,
      createWorker: createMockWasmWorker,
      onFramebuffer: (frame) => { receivedFrame = frame; },
    });
    assert.equal(transport.mode, forceFallback ? "postMessage" : "sab");
    const client = new RA8RpcClient({ socketFactory: () => transport });
    const hello = await client.connect("wasm://local");
    assert.equal(hello.caps, DEFAULT_CLIENT_CAPS);
    assert.equal(await client.pause(0), true);
    transport.refreshFramebuffer();
    assert.ok(receivedFrame);
    assert.equal(receivedFrame.width, 2);
    client.disconnect();
  }
}

async function testRa8Bundle() {
  const elfBytes = new Uint8Array([0x7f, 0x45, 0x4c, 0x46, 1, 1, 1, 0]);
  const packed = await encodeRa8Bundle({
    version: 1,
    name: "blink-demo",
    machine: "ek-ra8d2",
    elf0: { name: "blink.elf", bytes: elfBytes },
    breakpoints: [0x02000100],
    autoRun: true,
    createdIso: "2026-12-19T00:00:00.000Z",
  });
  const decoded = await decodeRa8Bundle(packed);
  assert.equal(decoded.name, "blink-demo");
  assert.deepEqual([...(decoded.elf0?.bytes ?? [])], [...elfBytes]);
  const parsed = parseBundlePermalinkHash(encodeBundlePermalinkHash(packed));
  assert.equal(parsed?.kind, "inline");
  assert.deepEqual([...(parsed?.kind === "inline" ? parsed.bundleBytes : [])], [...packed]);
  assert.deepEqual(
    parseBundlePermalinkHash(encodeUrlPermalinkHash("https://example.com/demo.ra8bundle")),
    { kind: "url", url: "https://example.com/demo.ra8bundle" }
  );
}

export async function run(suite) {
  suite.section("Virtual Lab Wire Codecs, WASM Transport & .ra8bundle");
  suite.test("lab_logic_snapshot (0x01AD) and lab_audio_poll (0x01AE) codecs roundtrip", testLabCodecs);
  suite.test("SharedArrayBuffer framebuffer and audio ring helpers preserve data", testSabHelpers);
  await suite.test("WasmWorkerTransport connects RA8RpcClient in both SAB and postMessage modes", testWasmTransport);
  await suite.test(".ra8bundle archive and permalink hash roundtrip cleanly", testRa8Bundle);
}
