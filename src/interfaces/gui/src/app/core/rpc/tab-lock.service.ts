import { Injectable, OnDestroy } from '@angular/core';

export const TAB_LOCK_CONFLICT_MESSAGE =
  'This host is already open in another tab of this browser. Close that tab or use Take Control.';
export const TAB_LOCK_CHANNEL_NAME = 'ra8-ws-tab-lock.v1';
const DEFAULT_LOCK_TIMEOUT_MS = 450;

export interface WebLockHandle {
  readonly name: string;
  readonly mode?: string;
}

export interface WebLockRequestOptions {
  mode?: 'exclusive' | 'shared';
  ifAvailable?: boolean;
  steal?: boolean;
}

export interface WebLockManagerLike {
  request: <T>(
    name: string,
    options: WebLockRequestOptions,
    callback: (lock: WebLockHandle | null) => Promise<T> | T
  ) => Promise<T>;
}

export interface TabLockAcquireOptions {
  steal?: boolean;
  onLost?: (lockName: string) => void;
  timeoutMs?: number;
}

export interface TabLockAcquireResult {
  acquired: boolean;
  lockName: string;
}

interface HeldLockRecord {
  lockName: string;
  token: number;
  release: () => void;
  onLost?: (lockName: string) => void;
}

interface StealBroadcastMessage {
  type: 'steal';
  lockName: string;
  ownerId: string;
}

function createTabId(): string {
  if (typeof crypto !== 'undefined' && typeof crypto.randomUUID === 'function') {
    return crypto.randomUUID();
  }
  return `tab-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 8)}`;
}

function isStealMessage(value: unknown): value is StealBroadcastMessage {
  if (!value || typeof value !== 'object') return false;
  const rec = value as Record<string, unknown>;
  return (
    rec['type'] === 'steal' &&
    typeof rec['lockName'] === 'string' &&
    typeof rec['ownerId'] === 'string'
  );
}

/** Coordinates single-client WebSocket connections across browser tabs using Web Locks + BroadcastChannel. */
@Injectable({ providedIn: 'root' })
export class TabLockService implements OnDestroy {
  private readonly tabId = createTabId();
  private held: HeldLockRecord | null = null;
  private nextToken = 1;
  private channel: BroadcastChannel | null = null;

  public get activeLockName(): string | null {
    return this.held?.lockName ?? null;
  }

  public holds(url: string): boolean {
    return this.held?.lockName === `ra8-ws:${url.trim()}`;
  }

  public async acquire(url: string, opts: TabLockAcquireOptions = {}): Promise<TabLockAcquireResult> {
    const lockName = `ra8-ws:${url.trim()}`;
    if (this.held && this.held.lockName === lockName && !opts.steal) {
      this.held.onLost = opts.onLost;
      return { acquired: true, lockName };
    }
    this.release();

    const locks = this.getLockManager();
    if (!locks || typeof locks.request !== 'function') {
      return { acquired: true, lockName };
    }

    this.ensureChannel();
    if (opts.steal) {
      this.broadcastSteal(lockName);
    }

    const token = this.nextToken++;
    const timeoutMs = opts.timeoutMs ?? DEFAULT_LOCK_TIMEOUT_MS;
    const reqOpts: WebLockRequestOptions = opts.steal
      ? { mode: 'exclusive', steal: true }
      : { mode: 'exclusive', ifAvailable: true };

    return new Promise<TabLockAcquireResult>((resolve) => {
      let settled = false;
      const timer = setTimeout(() => {
        if (settled) return;
        settled = true;
        resolve({ acquired: false, lockName });
      }, timeoutMs);

      const finish = (acquired: boolean): void => {
        if (settled) return;
        settled = true;
        clearTimeout(timer);
        resolve({ acquired, lockName });
      };

      const requestPromise = locks.request(lockName, reqOpts, (lock) => {
        if (!lock || settled) {
          finish(false);
          return Promise.resolve();
        }
        return new Promise<void>((releaseLock) => {
          let released = false;
          const releaseFn = (): void => {
            if (released) return;
            released = true;
            releaseLock();
          };
          this.held = { lockName, token, release: releaseFn, onLost: opts.onLost };
          finish(true);
        });
      });

      void requestPromise.catch((err) => {
        void err;
        if (this.held?.token === token) this.held = null;
        finish(false);
      });
    });
  }

  public release(): void {
    const current = this.held;
    if (!current) return;
    this.held = null;
    current.release();
  }

  public ngOnDestroy(): void {
    this.release();
    if (this.channel) {
      try {
        this.channel.close();
      } catch (err) {
        void err;
      }
      this.channel = null;
    }
  }

  private getLockManager(): WebLockManagerLike | null {
    if (typeof navigator === 'undefined') return null;
    const candidate = (navigator as unknown as { locks?: WebLockManagerLike }).locks;
    return candidate && typeof candidate.request === 'function' ? candidate : null;
  }

  private ensureChannel(): void {
    if (this.channel || typeof BroadcastChannel === 'undefined') return;
    try {
      const ch = new BroadcastChannel(TAB_LOCK_CHANNEL_NAME);
      ch.onmessage = (event: MessageEvent<unknown>) => this.handleBroadcastMessage(event.data);
      this.channel = ch;
    } catch (err) {
      void err;
    }
  }

  private broadcastSteal(lockName: string): void {
    if (!this.channel) return;
    try {
      const msg: StealBroadcastMessage = { type: 'steal', lockName, ownerId: this.tabId };
      this.channel.postMessage(msg);
    } catch (err) {
      void err;
    }
  }

  private handleBroadcastMessage(data: unknown): void {
    if (!isStealMessage(data)) return;
    if (data.ownerId === this.tabId) return;
    const current = this.held;
    if (!current || current.lockName !== data.lockName) return;
    this.held = null;
    current.release();
    current.onLost?.(data.lockName);
  }
}
