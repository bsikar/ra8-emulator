import { Injectable, OnDestroy, computed, inject, signal } from '@angular/core';
import { Subject } from 'rxjs';
import {
  Core,
  DEFAULT_WASM_URL,
  RA8RpcClient,
  WASM_LOCAL_RPC_URL,
  type WasmAudioChunk,
  type WasmFramebufferUpdate,
  type WasmTransportMode,
  WasmWorkerTransport,
} from 'ra8-rpc-client';
import { RpcConnectionStore } from '../rpc/rpc-connection.store';
import { WASM_WORKER_FACTORY } from './wasm-worker-factory';

export interface WasmConnectOptions {
  wasmUrl?: string;
  wasmBytes?: Uint8Array;
  forceFallback?: boolean;
  machine?: string;
  boardProfile?: string;
}

export function resolveWasmFallbackFromSearch(search: string): boolean {
  const params = new URLSearchParams(search);
  return params.get('wasmFallback') === '1' || params.get('wasmFallback') === 'true';
}

export function resolveWasmAutoConnectFromSearch(search: string): boolean {
  const params = new URLSearchParams(search);
  const mode = params.get('mode')?.trim().toLowerCase();
  return mode === 'wasm' || params.get('wasm') === '1';
}

/**
 * Coordinates the local zero-backend WASM Web Worker lifecycle alongside
 * WebSocket sessions in `RpcConnectionStore`.
 */
@Injectable({ providedIn: 'root' })
export class WasmSessionService implements OnDestroy {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly workerFactory = inject(WASM_WORKER_FACTORY);

  private transport: WasmWorkerTransport | null = null;
  private elf0Bytes: Uint8Array | null = null;
  private elf1Bytes: Uint8Array | null = null;

  public readonly transportMode = signal<WasmTransportMode | null>(null);
  public readonly abiVersion = signal<number>(0);
  public readonly booting = signal<boolean>(false);
  public readonly lastError = signal<string | null>(null);
  public readonly wasmFrame$ = new Subject<WasmFramebufferUpdate>();
  public readonly wasmAudio$ = new Subject<WasmAudioChunk>();

  public readonly active = computed(
    () => this.rpc.isConnected() && this.rpc.transportKind() === 'wasm'
  );
  public readonly modeBadge = computed<string>(() => {
    const mode = this.transportMode();
    if (!this.active() || !mode) return '';
    return mode === 'sab' ? 'WASM · SAB' : 'WASM · MSG';
  });

  public get activeTransport(): WasmWorkerTransport | null {
    return this.active() ? this.transport : null;
  }

  public get cpu0ElfBytes(): Uint8Array | null {
    return this.elf0Bytes;
  }

  public get cpu1ElfBytes(): Uint8Array | null {
    return this.elf1Bytes;
  }

  public recordElfBytes(core: Core, bytes: Uint8Array): void {
    const copy = new Uint8Array(bytes.byteLength);
    copy.set(bytes);
    if (core === Core.Cpu0) this.elf0Bytes = copy;
    else this.elf1Bytes = copy;
  }

  public clearElfBytes(): void {
    this.elf0Bytes = null;
    this.elf1Bytes = null;
  }

  /** Boot `ra8_emulator.wasm` inside a browser Web Worker and attach to `RpcConnectionStore`. */
  public async connectWasm(options: WasmConnectOptions = {}): Promise<boolean> {
    if (this.booting()) return false;
    this.booting.set(true);
    this.lastError.set(null);

    const search = typeof window !== 'undefined' ? window.location.search : '';
    const forceFallback = options.forceFallback ?? resolveWasmFallbackFromSearch(search);

    let transport: WasmWorkerTransport;
    try {
      transport = new WasmWorkerTransport({
        wasmUrl: options.wasmUrl ?? DEFAULT_WASM_URL,
        wasmBytes: options.wasmBytes,
        forceFallback,
        createWorker: this.workerFactory,
        onFramebuffer: (frame) => this.wasmFrame$.next(frame),
        onAudioChunk: (chunk) => this.wasmAudio$.next(chunk),
      });
    } catch (err) {
      const msg = err instanceof Error ? err.message : String(err);
      this.lastError.set(msg);
      this.booting.set(false);
      this.rpc.reportError('WASM worker startup failed', err);
      return false;
    }

    this.transport = transport;
    const client = new RA8RpcClient({
      timeoutMs: 20_000,
      socketFactory: () => transport,
    });

    const connected = await this.rpc.connectCustomClient(WASM_LOCAL_RPC_URL, client, {
      transportKind: 'wasm',
      profileName: transport.mode === 'sab' ? 'Browser WASM (SAB)' : 'Browser WASM (postMessage)',
    });

    this.booting.set(false);
    if (!connected) {
      this.transport = null;
      this.transportMode.set(null);
      this.abiVersion.set(0);
      this.lastError.set(this.rpc.errorMessage());
      return false;
    }

    this.transportMode.set(transport.mode);
    this.abiVersion.set(transport.wasmAbiVersion);
    if (options.machine || options.boardProfile) {
      try {
        await client.configureSession(options.machine ?? 'ek-ra8d2', options.boardProfile ?? '');
      } catch (err) {
        this.rpc.noteOptionalError(err, 'WASM session configure');
      }
    }
    this.rpc.pushToast(
      `Browser WASM ready (${transport.mode === 'sab' ? 'SharedArrayBuffer' : 'postMessage fallback'})`
    );
    return true;
  }

  public refreshFramebuffer(): void {
    this.activeTransport?.refreshFramebuffer();
  }

  public ngOnDestroy(): void {
    this.transport?.close();
    this.transport = null;
  }
}
