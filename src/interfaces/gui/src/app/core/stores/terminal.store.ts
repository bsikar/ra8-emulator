import { Injectable, OnDestroy, computed, inject, signal } from '@angular/core';
import { Subscription } from 'rxjs';
import { CAP_SHELL, type ShellDataEvent, type ShellExitEvent } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../rpc/rpc-connection.store';

export interface TerminalTab {
  id: number;
  title: string;
  cols: number;
  rows: number;
  exited: boolean;
  exitCode: number | null;
}

const MAX_BUFFER_CHARS = 65_536;

@Injectable({ providedIn: 'root' })
export class TerminalStore implements OnDestroy {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly subs = new Subscription();
  private readonly decoder = new TextDecoder();
  private readonly encoder = new TextEncoder();
  private readonly buffers = new Map<number, string>();
  private readonly sinks = new Map<number, (chunk: string) => void>();
  private tabCounter = 1;

  public readonly tabs = signal<TerminalTab[]>([]);
  public readonly activeTabId = signal<number | null>(null);
  public readonly opening = signal<boolean>(false);
  public readonly lastError = signal<string | null>(null);

  public readonly hasShellCap = computed(
    () => this.rpc.isConnected() && this.rpc.hasCapability(CAP_SHELL) && !this.rpc.observeOnly()
  );

  public readonly activeTab = computed<TerminalTab | null>(() => {
    const id = this.activeTabId();
    if (id === null) return null;
    return this.tabs().find((t) => t.id === id) ?? null;
  });

  constructor() {
    this.subs.add(this.rpc.shellData$.subscribe((ev) => this.handleData(ev)));
    this.subs.add(this.rpc.shellExit$.subscribe((ev) => this.handleExit(ev)));
    this.subs.add(this.rpc.disconnected$.subscribe(() => this.resetAll()));
  }

  public ngOnDestroy(): void {
    this.subs.unsubscribe();
    this.sinks.clear();
    this.buffers.clear();
  }

  public getBufferedText(id: number): string {
    return this.buffers.get(id) ?? '';
  }

  public registerSink(id: number, fn: (chunk: string) => void): () => void {
    this.sinks.set(id, fn);
    const buffered = this.buffers.get(id);
    if (buffered) fn(buffered);
    return () => {
      if (this.sinks.get(id) === fn) this.sinks.delete(id);
    };
  }

  public selectTab(id: number): void {
    if (this.tabs().some((t) => t.id === id)) this.activeTabId.set(id);
  }

  public async openTab(cols = 80, rows = 24, cwd = ''): Promise<number | null> {
    const client = this.rpc.activeClient;
    if (!client || !this.hasShellCap() || this.opening()) return null;
    this.opening.set(true);
    this.lastError.set(null);
    try {
      const id = await client.shellOpen({ cols, rows, cwd });
      const label = `Shell ${this.tabCounter++}`;
      const tab: TerminalTab = { id, title: label, cols, rows, exited: false, exitCode: null };
      this.buffers.set(id, '');
      this.tabs.update((list) => [...list, tab]);
      this.activeTabId.set(id);
      return id;
    } catch (err) {
      const raw = err instanceof Error ? err.message : String(err);
      const msg = /\b436\b|0x01b4/i.test(raw)
        ? 'Host PTY shell is unsupported by the connected backend build.'
        : raw;
      this.lastError.set(msg);
      this.rpc.reportError('Open terminal failed', err);
      return null;
    } finally {
      this.opening.set(false);
    }
  }

  public async write(id: number, text: string): Promise<boolean> {
    const client = this.rpc.activeClient;
    if (!client || !this.hasShellCap() || !text) return false;
    try {
      return await client.shellWrite({ id, bytes: this.encoder.encode(text) });
    } catch (err) {
      this.rpc.noteOptionalError(err, 'Terminal write');
      return false;
    }
  }

  public async resize(id: number, cols: number, rows: number): Promise<void> {
    const client = this.rpc.activeClient;
    if (!client || !this.hasShellCap()) return;
    this.tabs.update((list) => list.map((t) => (t.id === id ? { ...t, cols, rows } : t)));
    try {
      await client.shellResize({ id, cols, rows });
    } catch (err) {
      this.rpc.noteOptionalError(err, 'Terminal resize');
    }
  }

  public async closeTab(id: number): Promise<void> {
    const client = this.rpc.activeClient;
    if (client && this.rpc.isConnected()) {
      try {
        await client.shellClose(id);
      } catch (err) {
        this.rpc.noteOptionalError(err, 'Terminal close');
      }
    }
    this.sinks.delete(id);
    this.buffers.delete(id);
    this.tabs.update((list) => list.filter((t) => t.id !== id));
    if (this.activeTabId() === id) {
      const next = this.tabs()[0]?.id ?? null;
      this.activeTabId.set(next);
    }
  }

  private handleData(ev: ShellDataEvent): void {
    const chunk = this.decoder.decode(ev.bytes, { stream: true });
    if (!chunk) return;
    const prev = this.buffers.get(ev.id) ?? '';
    const merged = prev + chunk;
    const capped = merged.length > MAX_BUFFER_CHARS ? merged.slice(merged.length - MAX_BUFFER_CHARS) : merged;
    this.buffers.set(ev.id, capped);
    this.sinks.get(ev.id)?.(chunk);
  }

  private handleExit(ev: ShellExitEvent): void {
    const note = `\r\n[process exited with code ${ev.exitCode}]\r\n`;
    const prev = this.buffers.get(ev.id) ?? '';
    this.buffers.set(ev.id, prev + note);
    this.sinks.get(ev.id)?.(note);
    this.tabs.update((list) =>
      list.map((t) => (t.id === ev.id ? { ...t, exited: true, exitCode: ev.exitCode } : t))
    );
  }

  private resetAll(): void {
    this.tabs.set([]);
    this.activeTabId.set(null);
    this.buffers.clear();
    this.sinks.clear();
    this.opening.set(false);
    this.lastError.set(null);
  }
}
