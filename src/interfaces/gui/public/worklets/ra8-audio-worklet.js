/* global AudioWorkletProcessor, registerProcessor */

const AUDIO_MAGIC = 0x52413841;
const HEADER_BYTES = 32;
const HEADER_WORDS = 8;
const MSG_RING_CAPACITY = 32768;
const MSG_RING_MASK = MSG_RING_CAPACITY - 1;

class Ra8PcmPlayerProcessor extends AudioWorkletProcessor {
  constructor() {
    super();
    this.sabHdr = null;
    this.sabRing = null;
    this.sabCap = 0;
    this.sabMask = 0;
    this.channels = 2;

    this.msgRing = new Int16Array(MSG_RING_CAPACITY);
    this.msgWrite = 0;
    this.msgRead = 0;

    this.gain = 0.8;
    this.muted = false;
    this.underruns = 0;
    this.quanta = 0;

    this.port.onmessage = (ev) => this.handleMessage(ev.data);
  }

  handleMessage(msg) {
    if (!msg || typeof msg !== 'object') return;
    if (msg.type === 'init-sab' && msg.buffer instanceof SharedArrayBuffer) {
      const hdr = new Int32Array(msg.buffer, 0, HEADER_WORDS);
      if ((Atomics.load(hdr, 0) >>> 0) === AUDIO_MAGIC) {
        const cap = Atomics.load(hdr, 3) >>> 0;
        if (cap > 0 && (cap & (cap - 1)) === 0) {
          this.sabHdr = hdr;
          this.sabCap = cap;
          this.sabMask = cap - 1;
          this.sabRing = new Int16Array(msg.buffer, HEADER_BYTES, cap);
          this.channels = Math.max(1, Atomics.load(hdr, 2) >>> 0);
        }
      }
      return;
    }
    if (msg.type === 'pcm' && msg.samples instanceof ArrayBuffer) {
      const samples = new Int16Array(msg.samples);
      if (typeof msg.channels === 'number' && msg.channels >= 1) {
        this.channels = msg.channels;
      }
      this.pushMsgSamples(samples);
      return;
    }
    if (msg.type === 'gain' && typeof msg.value === 'number') {
      this.gain = Math.max(0, Math.min(1, msg.value));
      return;
    }
    if (msg.type === 'mute') {
      this.muted = Boolean(msg.muted);
      return;
    }
    if (msg.type === 'reset') {
      this.msgWrite = 0;
      this.msgRead = 0;
      this.underruns = 0;
    }
  }

  pushMsgSamples(samples) {
    const used = (this.msgWrite - this.msgRead) >>> 0;
    const free = used >= MSG_RING_CAPACITY ? 0 : MSG_RING_CAPACITY - used;
    const count = Math.min(free, samples.length);
    for (let i = 0; i < count; i++) {
      this.msgRing[(this.msgWrite + i) & MSG_RING_MASK] = samples[i] ?? 0;
    }
    this.msgWrite = (this.msgWrite + count) >>> 0;
  }

  availableSamples() {
    if (this.sabHdr) {
      const w = Atomics.load(this.sabHdr, 4) >>> 0;
      const r = Atomics.load(this.sabHdr, 5) >>> 0;
      return Math.min((w - r) >>> 0, this.sabCap);
    }
    return Math.min((this.msgWrite - this.msgRead) >>> 0, MSG_RING_CAPACITY);
  }

  readNextSample() {
    if (this.sabHdr && this.sabRing) {
      const w = Atomics.load(this.sabHdr, 4) >>> 0;
      const r = Atomics.load(this.sabHdr, 5) >>> 0;
      if (w === r) return null;
      const sample = this.sabRing[r & this.sabMask] ?? 0;
      Atomics.store(this.sabHdr, 5, (r + 1) | 0);
      return sample;
    }
    if (this.msgWrite === this.msgRead) return null;
    const sample = this.msgRing[this.msgRead & MSG_RING_MASK] ?? 0;
    this.msgRead = (this.msgRead + 1) >>> 0;
    return sample;
  }

  process(_inputs, outputs) {
    const out = outputs[0];
    if (!out || out.length === 0) return true;
    const left = out[0];
    const right = out[1] ?? left;
    const frames = left.length;
    const scale = this.muted ? 0 : this.gain / 32768.0;
    const stereo = this.channels >= 2;
    let hadUnderrun = false;

    for (let i = 0; i < frames; i++) {
      const sL = this.readNextSample();
      if (sL === null) {
        left[i] = 0;
        if (right !== left) right[i] = 0;
        hadUnderrun = true;
        continue;
      }
      const sR = stereo ? this.readNextSample() : sL;
      left[i] = sL * scale;
      if (right !== left) right[i] = (sR ?? sL) * scale;
    }

    if (hadUnderrun) this.underruns += 1;
    this.quanta += 1;
    if ((this.quanta & 15) === 0) {
      this.port.postMessage({
        type: 'stats',
        bufferedSamples: this.availableSamples(),
        underruns: this.underruns,
      });
    }
    return true;
  }
}

registerProcessor('ra8-pcm-player', Ra8PcmPlayerProcessor);
