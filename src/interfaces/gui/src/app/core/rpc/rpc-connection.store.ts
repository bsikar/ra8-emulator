import { Injectable, OnDestroy, computed, inject, signal } from '@angular/core';
import { Subject } from 'rxjs';
import {
  type BuildEvent, type BuildStatus, CAP_ARTIFACTS, CAP_BUILD, CAP_CUSTODIAN, CAP_PROJECT, CAP_RECOVERY,
  CAP_ROLE_OBSERVER, CAP_SESSION_LIFECYCLE, CAP_TARGETS, CAP_TRANSPORT, CAP_WORKSPACE, Core, type CustodianEvent,
  DEFAULT_RPC_URL, DirtyRect, Hello, RA8RpcClient, SessionEvent, type ShellDataEvent, type ShellExitEvent,
  Stopped, type TargetProgressEvent, Topic, TraceEvent, TransportEvent, UartEvent, type WorkspaceChange,
} from 'ra8-rpc-client';
import { TAB_LOCK_CONFLICT_MESSAGE, TabLockService } from './tab-lock.service';
import {
  checkMixedContentBlock, clearActiveSessionWsUrl, computeReconnectDelayMs,
  formatRpcConnectionError, isExpectedRefusal, saveActiveSessionWsUrl,
} from './ws-connection-helpers';

export { isExpectedRefusal };
export type ConnectionState = 'disconnected' | 'connecting' | 'connected' | 'error';
export type TransportKind = 'websocket' | 'wasm';
export interface ToastItem { id: number; message: string; tone: 'neutral' | 'fault'; }
export function formatConnectionError(url: string, err: unknown): string { return formatRpcConnectionError(url, err); }
export function resolveWsUrlFromSearch(search: string): string | null {
  const raw = new URLSearchParams(search).get('ws')?.trim();
  return raw && /^wss?:\/\/\S+$/i.test(raw) ? raw : null;
}

@Injectable({ providedIn: 'root' })
export class RpcConnectionStore implements OnDestroy {
  private readonly tabLock = inject(TabLockService);
  private client: RA8RpcClient | null = null;
  private reconnectTimer: ReturnType<typeof setTimeout> | null = null;
  private reconnectAttempt = 0;
  private connectInFlight = false;
  private pendingQueryUrl: string | null = null;
  private pendingQueryPromise: Promise<boolean> | null = null;
  private manualDisconnect = true;
  private sessionEverConnected = false;
  private nextToastId = 1;

  public readonly connectionState = signal<ConnectionState>('disconnected');
  public readonly transportKind = signal<TransportKind>('websocket');
  public readonly serverUrl = signal<string>(DEFAULT_RPC_URL);
  public readonly errorMessage = signal<string | null>(null);
  public readonly lockConflictUrl = signal<string | null>(null);
  public readonly sessionLoaded = signal<boolean>(false);
  public readonly sessionChanged$ = new Subject<boolean>();
  public readonly supportsSessionLifecycle = computed(() => this.hasCapability(CAP_SESSION_LIFECYCLE));
  public readonly serverCaps = signal<number>(0);
  public readonly toasts = signal<ToastItem[]>([]);

  public readonly connected$ = new Subject<Hello>();
  public readonly disconnected$ = new Subject<void>();
  public readonly stop$ = new Subject<Stopped>();
  public readonly uart$ = new Subject<UartEvent>();
  public readonly lcdDirty$ = new Subject<DirtyRect>();
  public readonly trace$ = new Subject<TraceEvent>();
  public readonly session$ = new Subject<SessionEvent>();
  public readonly transport$ = new Subject<TransportEvent>();
  public readonly buildEvent$ = new Subject<BuildEvent>();
  public readonly buildCompleted$ = new Subject<BuildStatus>();
  public readonly workspaceChange$ = new Subject<WorkspaceChange>();
  public readonly targetProgress$ = new Subject<TargetProgressEvent>();
  public readonly shellData$ = new Subject<ShellDataEvent>();
  public readonly shellExit$ = new Subject<ShellExitEvent>();
  public readonly custodianEvent$ = new Subject<CustodianEvent>();

  public readonly isConnected = computed(() => this.connectionState() === 'connected');
  public readonly isWasmMode = computed(() => this.isConnected() && this.transportKind() === 'wasm');
  public readonly capabilitiesSummary = computed<string>(() => {
    const caps: Array<[number, string]> = [
      [CAP_TRANSPORT, 'TRANSPORT'], [CAP_WORKSPACE, 'WORKSPACE'], [CAP_BUILD, 'BUILD'], [CAP_PROJECT, 'PROJECT'],
      [CAP_RECOVERY, 'RECOVERY'], [CAP_ARTIFACTS, 'ARTIFACTS'], [CAP_TARGETS, 'TARGETS'], [CAP_CUSTODIAN, 'CUSTODIAN'],
    ];
    const flags = caps.filter(([f]) => this.hasCapability(f)).map(([, label]) => label);
    return flags.length > 0 ? flags.join(' · ') : 'SESSION';
  });

  public get activeClient(): RA8RpcClient | null { return this.connectionState() === 'connected' ? this.client : null; }

  public hasCapability(flag: number): boolean { return (this.serverCaps() & flag) !== 0; }

  public pushToast(message: string, tone: 'neutral' | 'fault' = 'neutral', ttlMs = 3200): void {
    if (this.toasts().some((item) => item.message === message && item.tone === tone)) return;
    const id = this.nextToastId++;
    this.toasts.update((items) => [...items.slice(-3), { id, message, tone }]);
    setTimeout(() => this.dismissToast(id), ttlMs);
  }

  public dismissToast(id: number): void { this.toasts.update((items) => items.filter((item) => item.id !== id)); }

  public noteOptionalError(err: unknown, context?: string): void {
    if (isExpectedRefusal(err)) return;
    const detail = err instanceof Error ? err.message : String(err);
    this.errorMessage.set(context ? `${context}: ${detail}` : detail);
  }

  public reportError(context: string, err: unknown): void {
    const detail = err instanceof Error ? err.message : String(err);
    const msg = `${context}: ${detail}`;
    this.errorMessage.set(msg);
    this.pushToast(msg, 'fault', 4500);
  }

  public readonly observeOnly = signal<boolean>(false);
  public readonly serverObserver = signal<boolean>(false);
  public readonly activeProfileName = signal<string | null>(null);
  public readonly lastHandshakeMs = signal<number | null>(null);

  public setObserveOnly(observe: boolean): void {
    const effective = this.serverObserver() ? true : observe;
    this.observeOnly.set(effective);
    if (this.isConnected()) saveActiveSessionWsUrl(this.serverUrl(), effective);
  }

  public async connectFromQuerySearch(search?: string): Promise<string | null> {
    const raw = search ?? (typeof window !== 'undefined' ? window.location.search : '');
    const queryUrl = resolveWsUrlFromSearch(raw);
    if (!queryUrl) return null;
    if (this.isConnected() && this.serverUrl() === queryUrl) return queryUrl;
    if (this.pendingQueryPromise && this.pendingQueryUrl === queryUrl) {
      await this.pendingQueryPromise;
      return queryUrl;
    }
    this.pendingQueryUrl = queryUrl;
    const task = this.connect(queryUrl);
    this.pendingQueryPromise = task;
    try { await task; } finally {
      if (this.pendingQueryPromise === task) { this.pendingQueryPromise = null; this.pendingQueryUrl = null; }
    }
    return queryUrl;
  }

  public async takeControl(url = this.lockConflictUrl() ?? this.serverUrl()): Promise<boolean> {
    return this.connect(url, false, { steal: true });
  }

  public async connect(
    url = this.serverUrl(),
    silent = false,
    opts?: { observeOnly?: boolean; profileName?: string | null; handshakeMs?: number | null; steal?: boolean }
  ): Promise<boolean> {
    const trimmedUrl = url.trim();
    const mixedErr = checkMixedContentBlock(trimmedUrl);
    if (mixedErr) {
      if (!silent) { this.connectionState.set('error'); this.errorMessage.set(mixedErr); }
      return false;
    }
    this.stopReconnectLoop();
    this.resetSessionBeforeSwitch();
    if (!(await this.acquireTabLock(trimmedUrl, silent, opts?.steal))) return false;
    this.manualDisconnect = false;
    this.connectInFlight = true;
    this.serverUrl.set(trimmedUrl);
    if (opts?.observeOnly !== undefined) this.observeOnly.set(opts.observeOnly);
    else if (!silent) this.observeOnly.set(false);
    if (opts?.profileName !== undefined) this.activeProfileName.set(opts.profileName);
    else if (!silent) this.activeProfileName.set(null);
    if (!silent) { this.connectionState.set('connecting'); this.errorMessage.set(null); }

    this.transportKind.set('websocket');
    const client = new RA8RpcClient({ timeoutMs: silent ? 2500 : 5000 });
    return this.finishConnect(client, this.serverUrl(), silent, opts?.handshakeMs ?? null, true);
  }

  public async connectCustomClient(
    url: string,
    client: RA8RpcClient,
    opts?: { transportKind?: TransportKind; profileName?: string | null }
  ): Promise<boolean> {
    this.stopReconnectLoop(); this.resetSessionBeforeSwitch(); this.tabLock.release();
    this.manualDisconnect = true; this.connectInFlight = true;
    this.transportKind.set(opts?.transportKind ?? 'wasm');
    this.serverUrl.set(url); this.observeOnly.set(false);
    this.activeProfileName.set(opts?.profileName ?? null);
    this.connectionState.set('connecting'); this.errorMessage.set(null);
    return this.finishConnect(client, url, false, null, false);
  }

  private async finishConnect(
    client: RA8RpcClient, url: string, silent: boolean, handshakeMs: number | null, persistWs: boolean
  ): Promise<boolean> {
    this.client = client; this.wireClientEvents(client, silent);
    const t0 = typeof performance !== 'undefined' ? performance.now() : Date.now();
    try {
      const hello = await client.connect(url);
      if (this.client !== client) return false;
      const elapsed = (typeof performance !== 'undefined' ? performance.now() : Date.now()) - t0;
      this.lastHandshakeMs.set(handshakeMs ?? Math.max(0.1, Math.round(elapsed * 10) / 10));
      const isServerObs = (hello.caps & CAP_ROLE_OBSERVER) !== 0;
      this.serverCaps.set(hello.caps); this.serverObserver.set(isServerObs);
      if (isServerObs) this.observeOnly.set(true);
      this.connectionState.set('connected'); this.errorMessage.set(null);
      if (persistWs) {
        this.sessionEverConnected = true; this.reconnectAttempt = 0;
        saveActiveSessionWsUrl(url, this.observeOnly());
      }
      await this.refreshSession(false); await this.subscribeCoreTopics(client, Core.Cpu0);
      if (isServerObs) this.pushToast('Connected as read-only Observer (session controller active).', 'neutral', 4500);
      this.connected$.next(hello);
      return true;
    } catch (err) {
      if (this.client !== client) return false;
      this.cleanupClient(); this.tabLock.release();
      if (!silent) { this.connectionState.set('error'); this.errorMessage.set(formatConnectionError(url, err)); }
      else if (this.sessionEverConnected && !this.manualDisconnect) { this.scheduleReconnect(); }
      return false;
    } finally {
      if (this.client === client || this.client === null) this.connectInFlight = false;
    }
  }

  public async refreshSession(notify = true): Promise<void> {
    const client = this.activeClient;
    if (!client) return;
    const loaded = this.supportsSessionLifecycle() ? (await client.sessionStatus()).loaded : true;
    this.sessionLoaded.set(loaded);
    if (notify) this.sessionChanged$.next(loaded);
  }

  public async closeSession(): Promise<void> {
    const client = this.activeClient;
    if (!client || this.observeOnly() || !this.supportsSessionLifecycle()) return;
    try { await client.closeSession(); await this.refreshSession(); } catch (err) { this.reportError('Close session failed', err); }
  }

  public async subscribeCoreTopics(client: RA8RpcClient, core: Core): Promise<void> {
    await client.subscribe(core, Topic.Stop);
    await client.subscribe(core, Topic.Uart);
    await client.subscribe(core, Topic.Session);
    if (core === Core.Cpu0) {
      await this.trySubscribe(client, core, Topic.LcdDirty, 60);
      await this.trySubscribe(client, core, Topic.Transport);
    }
    await this.trySubscribe(client, core, Topic.Trace);
  }

  public disconnect(manual = true): void {
    this.manualDisconnect = manual;
    if (manual) {
      this.stopReconnectLoop(); this.sessionEverConnected = false; this.reconnectAttempt = 0; clearActiveSessionWsUrl();
      this.observeOnly.set(false); this.serverObserver.set(false);
      this.activeProfileName.set(null); this.lastHandshakeMs.set(null); this.lockConflictUrl.set(null);
    }
    this.cleanupClient();
    this.tabLock.release();
    this.sessionLoaded.set(false);
    this.connectionState.set('disconnected');
    this.serverCaps.set(0); this.serverObserver.set(false);
    this.transportKind.set('websocket'); this.disconnected$.next();
  }

  public ngOnDestroy(): void { this.stopReconnectLoop(); this.disconnect(true); }

  private async trySubscribe(client: RA8RpcClient, core: Core, topic: Topic, rate = 0): Promise<void> {
    try { await client.subscribe(core, topic, rate); } catch (err) { this.noteOptionalError(err, `Optional topic 0x${topic.toString(16)} unavailable`); }
  }

  private wireClientEvents(client: RA8RpcClient, silent: boolean): void {
    client.on('error', (err: Error) => {
      if (this.client === client && !silent && !isExpectedRefusal(err)) this.errorMessage.set(formatConnectionError(this.serverUrl(), err));
    });
    client.on('close', () => {
      if (this.client !== client) return;
      this.client = null; this.tabLock.release(); this.sessionLoaded.set(false);
      this.serverCaps.set(0); this.serverObserver.set(false); this.connectionState.set('disconnected'); this.disconnected$.next();
      if (this.sessionEverConnected && !this.manualDisconnect) this.scheduleReconnect();
    });
    client.on('stop', (evt) => this.stop$.next(evt));
    client.on('uart', (evt) => this.uart$.next(evt));
    client.on('lcd_dirty', (evt) => this.lcdDirty$.next(evt));
    client.on('trace', (evt) => this.trace$.next(evt));
    client.on('session', (evt) => this.session$.next(evt));
    client.on('transport', (evt) => this.transport$.next(evt));
    client.on('build_event', (evt) => this.buildEvent$.next(evt));
    client.on('build_completed', (evt) => this.buildCompleted$.next(evt));
    client.on('workspace_change', (evt) => this.workspaceChange$.next(evt));
    client.on('target_progress', (evt) => this.targetProgress$.next(evt));
    client.on('shell_data', (evt) => this.shellData$.next(evt));
    client.on('shell_exit', (evt) => this.shellExit$.next(evt));
    client.on('custodian_event', (evt) => this.custodianEvent$.next(evt));
  }

  private resetSessionBeforeSwitch(): void {
    const hadSession = this.client !== null || this.connectionState() === 'connected' || this.sessionLoaded();
    this.cleanupClient();
    if (!hadSession) return;
    this.sessionLoaded.set(false); this.serverCaps.set(0); this.serverObserver.set(false);
    this.lastHandshakeMs.set(null); this.lockConflictUrl.set(null);
    this.disconnected$.next(); this.sessionChanged$.next(false);
  }
  private cleanupClient(): void {
    if (!this.client) return;
    const prev = this.client;
    this.client = null;
    try { prev.disconnect(); } catch (err) { this.errorMessage.set(err instanceof Error ? err.message : String(err)); }
  }

  public async probeLiveness(): Promise<void> {
    const client = this.activeClient;
    if (!client) {
      if (this.sessionEverConnected && !this.manualDisconnect && !this.connectInFlight) {
        this.reconnectAttempt = 0;
        void this.connect(this.serverUrl(), true);
      }
      return;
    }
    try {
      if (this.supportsSessionLifecycle()) await client.sessionStatus();
      else await client.now(Core.Cpu0);
    } catch (err) {
      if (isExpectedRefusal(err)) return;
      this.disconnect(false);
      this.scheduleReconnect();
    }
  }

  private scheduleReconnect(): void {
    if (this.reconnectTimer || this.connectInFlight || typeof window === 'undefined') return;
    if (typeof navigator !== 'undefined' && navigator.onLine === false) return;
    const delay = computeReconnectDelayMs(this.reconnectAttempt++);
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = null;
      if (this.sessionEverConnected && !this.manualDisconnect && !this.connectInFlight && this.connectionState() === 'disconnected') {
        void this.connect(this.serverUrl(), true);
      }
    }, delay);
  }

  private stopReconnectLoop(): void { if (this.reconnectTimer) { clearTimeout(this.reconnectTimer); this.reconnectTimer = null; } }

  private async acquireTabLock(url: string, silent: boolean, steal?: boolean): Promise<boolean> {
    const res = await this.tabLock.acquire(url, { steal, onLost: () => this.handleLockStolen(url) });
    if (res.acquired) { this.lockConflictUrl.set(null); return true; }
    this.stopReconnectLoop(); this.manualDisconnect = true; this.lockConflictUrl.set(url);
    this.connectionState.set('error'); this.errorMessage.set(TAB_LOCK_CONFLICT_MESSAGE);
    if (!silent) this.pushToast(TAB_LOCK_CONFLICT_MESSAGE, 'fault', 6000);
    return false;
  }

  private handleLockStolen(url: string): void {
    this.disconnect(true);
    const msg = `Session control for ${url} was taken by another tab.`;
    this.errorMessage.set(msg); this.pushToast(msg, 'neutral', 5000);
  }
}
