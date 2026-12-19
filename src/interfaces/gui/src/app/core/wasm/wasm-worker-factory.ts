import { InjectionToken } from '@angular/core';
import type { WasmWorkerLike } from 'ra8-rpc-client';

export type WasmWorkerFactoryFn = () => WasmWorkerLike;

/** Creates the real browser module Web Worker running `ra8_emulator.wasm`. */
export function createBrowserWasmWorker(): WasmWorkerLike {
  if (typeof Worker === 'undefined') {
    throw new Error('Web Workers are not supported in this runtime');
  }
  return new Worker(new URL('./ra8-emulator.worker', import.meta.url), {
    type: 'module',
    name: 'ra8-emulator-wasm',
  }) as unknown as WasmWorkerLike;
}

export const WASM_WORKER_FACTORY = new InjectionToken<WasmWorkerFactoryFn>('WASM_WORKER_FACTORY', {
  providedIn: 'root',
  factory: () => createBrowserWasmWorker,
});
