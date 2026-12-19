import { Injectable, InjectionToken, OnDestroy, computed, inject, signal } from '@angular/core';
import { Subscription } from 'rxjs';
import { pcmLe16ToInt16 } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../rpc/rpc-connection.store';
import { WasmSessionService } from '../wasm/wasm-session.service';

export type AudioSourceMode = 'idle' | 'wasm-sab' | 'wasm-msg' | 'rpc-poll';

export interface AudioWorkletPortLike {
  onmessage: ((ev: { data: unknown }) => void) | null;
  postMessage(message: unknown, transfer?: Transferable[]): void;
}

export interface AudioWorkletNodeLike {
  readonly port: AudioWorkletPortLike;
  connect(destination: unknown): void;
  disconnect(): void;
}

export interface AudioContextLike {
  readonly sampleRate: number;
  readonly state: string;
  readonly destination: unknown;
  readonly audioWorklet?: { addModule(url: string): Promise<void> };
  resume(): Promise<void>;
  close(): Promise<void>;
  createWorkletNode(name: string): AudioWorkletNodeLike;
}

export type AudioContextFactoryFn = (sampleRate: number) => AudioContextLike;

function createBrowserAudioContext(sampleRate: number): AudioContextLike {
  const Ctor = (globalThis as { AudioContext?: new (opts?: AudioContextOptions) => AudioContext }).AudioContext;
  if (!Ctor) throw new Error('WebAudio AudioContext is unavailable in this browser');
  const ctx = new Ctor({ sampleRate });
  return {
    get sampleRate() { return ctx.sampleRate; },
    get state() { return ctx.state; },
    get destination() { return ctx.destination; },
    audioWorklet: ctx.audioWorklet,
    resume: () => ctx.resume(),
    close: () => ctx.close(),
    createWorkletNode(name: string): AudioWorkletNodeLike {
      return new AudioWorkletNode(ctx, name, {
        numberOfInputs: 0,
        numberOfOutputs: 1,
        outputChannelCount: [2],
      }) as unknown as AudioWorkletNodeLike;
    },
  };
}

export const AUDIO_CONTEXT_FACTORY = new InjectionToken<AudioContextFactoryFn>('AUDIO_CONTEXT_FACTORY', {
  providedIn: 'root',
  factory: () => createBrowserAudioContext,
});

export const AUDIO_WORKLET_MODULE_URL = 'worklets/ra8-audio-worklet.js';
export const AUDIO_WORKLET_PROCESSOR_NAME = 'ra8-pcm-player';

/**
 * WebAudio AudioWorklet streaming player consuming either the zero-copy WASM
 * SharedArrayBuffer audio ring, WASM postMessage PCM chunks, or RPC `lab_audio_poll` (0x01AE).
 */
@Injectable({ providedIn: 'root' })
export class WebAudioService implements OnDestroy {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly wasm = inject(WasmSessionService);
  private readonly ctxFactory = inject(AUDIO_CONTEXT_FACTORY);

  private ctx: AudioContextLike | null = null;
  private node: AudioWorkletNodeLike | null = null;
  private audioSub: Subscription | null = null;
  private pollTimer: ReturnType<typeof setInterval> | null = null;
  private pollInFlight = false;
  private nextSeq = 0n;

  public readonly enabled = signal<boolean>(false);
  public readonly muted = signal<boolean>(false);
  public readonly volume = signal<number>(0.8);
  public readonly sourceMode = signal<AudioSourceMode>('idle');
  public readonly sampleRate = signal<number>(48000);
  public readonly bufferedSamples = signal<number>(0);
  public readonly droppedSamples = signal<number>(0);
  public readonly underruns = signal<number>(0);
  public readonly error = signal<string | null>(null);

  public readonly sourceBadge = computed<string>(() => {
    switch (this.sourceMode()) {
      case 'wasm-sab': return 'WASM SAB';
      case 'wasm-msg': return 'WASM MSG';
      case 'rpc-poll': return 'RPC 0x01AE';
      default: return 'OFF';
    }
  });

  public async toggle(): Promise<boolean> {
    if (this.enabled()) {
      await this.stop();
      return false;
    }
    return this.start();
  }

  public async start(): Promise<boolean> {
    if (this.enabled()) return true;
    this.error.set(null);
    try {
      const ctx = this.ctxFactory(this.sampleRate());
      if (!ctx.audioWorklet) {
        throw new Error('AudioWorklet API unavailable (requires secure context)');
      }
      await ctx.audioWorklet.addModule(AUDIO_WORKLET_MODULE_URL);
      const node = ctx.createWorkletNode(AUDIO_WORKLET_PROCESSOR_NAME);
      node.connect(ctx.destination);
      node.port.onmessage = (ev) => this.handleWorkletMessage(ev.data);
      node.port.postMessage({ type: 'gain', value: this.volume() });
      node.port.postMessage({ type: 'mute', muted: this.muted() });
      if (ctx.state === 'suspended') {
        await ctx.resume();
      }
      this.ctx = ctx;
      this.node = node;
      this.enabled.set(true);
      this.attachSource(node);
      return true;
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      this.error.set(msg);
      await this.stop();
      return false;
    }
  }

  public async stop(): Promise<void> {
    this.detachSource();
    this.enabled.set(false);
    this.sourceMode.set('idle');
    const node = this.node;
    this.node = null;
    if (node) {
      node.port.onmessage = null;
      try { node.disconnect(); } catch (err) { void err; }
    }
    const ctx = this.ctx;
    this.ctx = null;
    if (ctx) {
      try { await ctx.close(); } catch (err) { void err; }
    }
  }

  public setVolume(next: number): void {
    const clamped = Math.max(0, Math.min(1, Number.isFinite(next) ? next : 0.8));
    this.volume.set(clamped);
    this.node?.port.postMessage({ type: 'gain', value: clamped });
  }

  public setMuted(muted: boolean): void {
    this.muted.set(muted);
    this.node?.port.postMessage({ type: 'mute', muted });
  }

  public ngOnDestroy(): void {
    void this.stop();
  }

  private attachSource(node: AudioWorkletNodeLike): void {
    this.detachSource();
    const wasmTransport = this.wasm.activeTransport;
    if (wasmTransport) {
      if (wasmTransport.audioSab) {
        this.sourceMode.set('wasm-sab');
        node.port.postMessage({ type: 'init-sab', buffer: wasmTransport.audioSab });
        return;
      }
      this.sourceMode.set('wasm-msg');
      this.audioSub = this.wasm.wasmAudio$.subscribe((chunk) => {
        this.sampleRate.set(chunk.sampleRate);
        this.droppedSamples.set(chunk.droppedSamples);
        const copy = new Int16Array(chunk.samples.length);
        copy.set(chunk.samples);
        node.port.postMessage(
          { type: 'pcm', sampleRate: chunk.sampleRate, channels: chunk.channels, samples: copy.buffer },
          [copy.buffer]
        );
      });
      return;
    }

    if (this.rpc.isConnected()) {
      this.sourceMode.set('rpc-poll');
      this.nextSeq = 0n;
      this.pollTimer = setInterval(() => void this.pollRpcAudio(node), 32);
      void this.pollRpcAudio(node);
    }
  }

  private detachSource(): void {
    this.audioSub?.unsubscribe();
    this.audioSub = null;
    if (this.pollTimer) {
      clearInterval(this.pollTimer);
      this.pollTimer = null;
    }
    this.pollInFlight = false;
  }

  private async pollRpcAudio(node: AudioWorkletNodeLike): Promise<void> {
    const client = this.rpc.activeClient;
    if (!client || !this.enabled() || this.pollInFlight) return;
    this.pollInFlight = true;
    try {
      const reply = await client.labAudioPoll({ sinceSeq: this.nextSeq, maxSamples: 4096 });
      this.nextSeq = reply.nextSeq;
      if (reply.sampleRate > 0) this.sampleRate.set(reply.sampleRate);
      this.droppedSamples.set(Number(reply.droppedSamples));
      if (reply.pcmLe16.byteLength >= 2) {
        const samples = pcmLe16ToInt16(reply.pcmLe16);
        node.port.postMessage(
          { type: 'pcm', sampleRate: reply.sampleRate, channels: reply.channels, samples: samples.buffer },
          [samples.buffer]
        );
      }
    } catch (err) {
      this.rpc.noteOptionalError(err, 'Audio poll');
    } finally {
      this.pollInFlight = false;
    }
  }

  private handleWorkletMessage(raw: unknown): void {
    if (!raw || typeof raw !== 'object') return;
    const msg = raw as Record<string, unknown>;
    if (msg['type'] === 'stats') {
      if (typeof msg['bufferedSamples'] === 'number') this.bufferedSamples.set(msg['bufferedSamples']);
      if (typeof msg['underruns'] === 'number') this.underruns.set(msg['underruns']);
    }
  }
}
