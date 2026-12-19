import { Injectable, OnDestroy, computed, effect, inject, signal } from '@angular/core';
import { Subscription } from 'rxjs';
import {
  type BuildEvent,
  BuildEventKind,
  type BuildStatus,
  CAP_BUILD,
  type WorkspaceChange,
  WorkspaceChangeState,
} from 'ra8-rpc-client';
import { RpcConnectionStore } from '../rpc/rpc-connection.store';
import {
  type BuildProblem,
  type ParsedBuildResult,
  matchesDiagnosticPath,
  parseBuildResultSummary,
  parseDiagnosticLines,
  stripSeverityPrefix,
} from './build-diagnostics';
import { RecentElfStore } from './recent-elf.store';
import { WorkspaceStore } from './workspace.store';

export type BuildRunState = 'idle' | 'building' | 'succeeded' | 'failed' | 'canceled';

export interface BuildLogEntry {
  id: number;
  sequence: bigint;
  kind: 'stdout' | 'stderr' | 'diagnostic' | 'status';
  text: string;
}

const MAX_LOG_ENTRIES = 500;
const textDecoder = new TextDecoder();

@Injectable({ providedIn: 'root' })
export class BuildStore implements OnDestroy {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly workspace = inject(WorkspaceStore);
  private readonly recentElf = inject(RecentElfStore);
  private readonly subs = new Subscription();
  private nextLogId = 1;
  private reloadInFlight = false;

  public readonly status = signal<BuildRunState>('idle');
  public readonly activeBuildId = signal<bigint | null>(null);
  public readonly logs = signal<BuildLogEntry[]>([]);
  public readonly problems = signal<BuildProblem[]>([]);
  public readonly step = signal<string>('install');
  public readonly watchedElfPath = signal<string | null>(null);
  public readonly watchId = signal<number | null>(null);
  public readonly lastResult = signal<string>('');
  public readonly builtArtifactPath = signal<string | null>(null);

  public readonly hasBuildCap = computed(
    () => this.rpc.isConnected() && this.rpc.hasCapability(CAP_BUILD)
  );
  public readonly isBuilding = computed(() => this.status() === 'building');
  public readonly errorCount = computed(
    () => this.problems().filter((p) => p.severity === 'error').length
  );
  public readonly warningCount = computed(
    () => this.problems().filter((p) => p.severity === 'warning').length
  );
  public readonly noteCount = computed(
    () => this.problems().filter((p) => p.severity === 'note').length
  );

  constructor() {
    this.subs.add(this.rpc.buildEvent$.subscribe((evt) => this.handleBuildEvent(evt)));
    this.subs.add(this.rpc.buildCompleted$.subscribe((done) => this.handleBuildCompleted(done)));
    this.subs.add(this.rpc.workspaceChange$.subscribe((chg) => void this.handleWorkspaceChange(chg)));
    this.subs.add(this.rpc.disconnected$.subscribe(() => this.handleDisconnect()));

    effect(() => {
      const src = this.recentElf.activeSource();
      const connected = this.rpc.isConnected();
      const hasWs = this.workspace.hasWorkspaceCap();
      if (!connected || !hasWs) return;
      const targetPath = src?.workspacePath ?? null;
      if (targetPath && targetPath !== this.watchedElfPath()) {
        void this.watchWorkspaceElf(targetPath);
      }
    });
  }

  public problemsForPath(path: string): BuildProblem[] {
    if (!path) return [];
    return this.problems().filter((p) => matchesDiagnosticPath(p.path, path));
  }

  public clearLogs(): void {
    this.logs.set([]);
    this.problems.set([]);
    this.lastResult.set('');
    this.builtArtifactPath.set(null);
    if (this.status() !== 'building') this.status.set('idle');
  }

  public async startBuild(step = this.step(), options = '[]', artifact = ''): Promise<boolean> {
    const client = this.rpc.activeClient;
    if (!client || !this.hasBuildCap() || this.rpc.observeOnly()) {
      if (this.rpc.observeOnly()) {
        this.rpc.pushToast('Observe mode is read-only: Build disabled', 'neutral');
      }
      return false;
    }
    const cleanStep = step.trim() || 'install';
    this.step.set(cleanStep);
    this.logs.set([]);
    this.problems.set([]);
    this.lastResult.set('');
    this.builtArtifactPath.set(null);
    this.status.set('building');
    this.appendLog(0n, 'status', `Starting build step "${cleanStep}"…`);

    try {
      const id = await client.buildStart({ step: cleanStep, options, artifact });
      this.activeBuildId.set(id);
      return true;
    } catch (err) {
      this.status.set('failed');
      this.activeBuildId.set(null);
      const msg = err instanceof Error ? err.message : String(err);
      this.appendLog(0n, 'stderr', msg);
      this.rpc.reportError('Build start failed', err);
      return false;
    }
  }

  public async cancelBuild(): Promise<boolean> {
    const client = this.rpc.activeClient;
    const id = this.activeBuildId();
    if (!client || id === null || this.rpc.observeOnly()) return false;
    try {
      const ok = await client.buildCancel(id);
      if (ok) {
        this.status.set('canceled');
        this.activeBuildId.set(null);
        this.appendLog(0n, 'status', `Build #${id.toString()} canceled.`);
      }
      return ok;
    } catch (err) {
      this.rpc.reportError('Cancel build failed', err);
      return false;
    }
  }

  public async watchWorkspaceElf(path: string): Promise<number | null> {
    const client = this.rpc.activeClient;
    const clean = path.trim();
    if (!client || !clean || !this.workspace.hasWorkspaceCap()) return null;
    await this.unwatchWorkspaceElf();
    try {
      const id = await client.workspaceWatch(clean);
      this.watchedElfPath.set(clean);
      this.watchId.set(id);
      return id;
    } catch (err) {
      this.rpc.noteOptionalError(err, `Watch ${clean}`);
      return null;
    }
  }

  public async unwatchWorkspaceElf(): Promise<void> {
    const id = this.watchId();
    const client = this.rpc.activeClient;
    this.watchId.set(null);
    this.watchedElfPath.set(null);
    if (id !== null && client && this.workspace.hasWorkspaceCap()) {
      try {
        await client.workspaceUnwatch(id);
      } catch (err) {
        void err;
      }
    }
  }

  public ngOnDestroy(): void {
    this.subs.unsubscribe();
  }

  private handleBuildEvent(evt: BuildEvent): void {
    const active = this.activeBuildId();
    if (active !== null && evt.id !== active) return;
    const text = textDecoder.decode(evt.bytes);
    const kind =
      evt.kind === BuildEventKind.Diagnostic
        ? 'diagnostic'
        : evt.kind === BuildEventKind.Stderr
          ? 'stderr'
          : 'stdout';
    this.appendLog(evt.sequence, kind, text);
    const parsed = parseDiagnosticLines(text);
    if (parsed.length > 0) this.appendProblems(parsed);
  }

  private handleBuildCompleted(done: BuildStatus): void {
    const active = this.activeBuildId();
    if (active !== null && done.id !== active) return;
    this.activeBuildId.set(null);
    this.lastResult.set(done.result);
    const { parsed, summaryLine } = parseBuildResultSummary(done.result);
    if (!parsed) {
      const diag = parseDiagnosticLines(done.result);
      if (diag.length > 0) this.appendProblems(diag);
    }

    const ok = parsed?.state
      ? parsed.state.toLowerCase() === 'succeeded' && (parsed.exitCode ?? 0) === 0
      : isSuccessResult(done.result, this.errorCount());
    if (this.status() !== 'canceled') {
      this.status.set(ok ? 'succeeded' : 'failed');
    }
    const summary = summaryLine || (ok ? 'Build succeeded.' : 'Build failed.');
    this.appendLog(0n, 'status', summary);
    this.rpc.pushToast(ok ? 'Build succeeded' : 'Build failed', ok ? 'neutral' : 'fault');
    if (ok && parsed) void this.discoverBuiltArtifact(parsed);
  }

  private async discoverBuiltArtifact(parsed: ParsedBuildResult): Promise<void> {
    const direct = parsed.artifact?.trim();
    if (direct) {
      this.builtArtifactPath.set(direct);
      return;
    }
    const dir = parsed.directory?.trim().replace(/\/+$/, '');
    const client = this.rpc.activeClient;
    if (!dir || !client || !this.workspace.hasWorkspaceCap()) return;
    const outPath = `${dir}/out`;
    try {
      const page = await client.workspaceTree({ path: outPath, maxDepth: 4, maxEntries: 100, skipIgnored: false });
      const match = page.entries.find(
        (e) => e.kind === 'file' && /\.(elf|axf|ra8app)$/i.test(e.name)
      );
      if (match) {
        this.builtArtifactPath.set(match.path.startsWith(dir) ? match.path : `${outPath}/${match.path}`);
        return;
      }
    } catch (err) {
      void err;
    }
    try {
      const binPage = await client.workspaceList({ path: `${outPath}/bin`, offset: 0, limit: 64 });
      const match =
        binPage.entries.find((e) => e.kind === 'file' && /\.(elf|axf|ra8app)$/i.test(e.name)) ??
        binPage.entries.find((e) => e.kind === 'file' && !/\.(pdb|map|txt|json|md|o|a|lib|d)$/i.test(e.name));
      if (match) this.builtArtifactPath.set(`${outPath}/bin/${match.name}`);
    } catch (err) {
      void err;
    }
  }

  private async handleWorkspaceChange(chg: WorkspaceChange): Promise<void> {
    const watched = this.watchedElfPath();
    if (!watched || chg.state !== WorkspaceChangeState.Changed) return;
    if (chg.path !== watched && !chg.path.endsWith(`/${watched}`)) return;
    if (this.reloadInFlight || this.rpc.observeOnly() || !this.rpc.isConnected()) return;
    this.reloadInFlight = true;
    try {
      await this.recentElf.reloadActiveElf();
    } finally {
      this.reloadInFlight = false;
    }
  }

  private handleDisconnect(): void {
    this.activeBuildId.set(null);
    this.watchId.set(null);
    this.watchedElfPath.set(null);
    this.logs.set([]);
    this.problems.set([]);
    this.lastResult.set('');
    this.builtArtifactPath.set(null);
    this.status.set('idle');
  }

  private appendLog(sequence: bigint, kind: BuildLogEntry['kind'], text: string): void {
    const entry: BuildLogEntry = { id: this.nextLogId++, sequence, kind, text };
    this.logs.update((prev) => [...prev.slice(-(MAX_LOG_ENTRIES - 1)), entry]);
  }

  private appendProblems(next: BuildProblem[]): void {
    this.problems.update((prev) => {
      const keyOf = (p: BuildProblem) => `${p.path}:${p.line}:${p.col}:${p.severity}:${stripSeverityPrefix(p.message)}`;
      const seen = new Set(prev.map(keyOf));
      const merged = [...prev];
      for (const item of next) {
        const cleanMsg = stripSeverityPrefix(item.message);
        const normalized = cleanMsg === item.message ? item : { ...item, message: cleanMsg };
        const key = keyOf(normalized);
        if (!seen.has(key)) {
          seen.add(key);
          merged.push(normalized);
        }
      }
      return merged.slice(-200);
    });
  }
}

function isSuccessResult(raw: string, errCount: number): boolean {
  const lower = raw.trim().toLowerCase();
  if (lower.includes('"ok":false') || lower.includes('"status":"failed"') || lower.includes('exit code')) {
    return false;
  }
  if (lower.includes('"ok":true') || lower.includes('"status":"ok"') || lower === 'ok') {
    return true;
  }
  return errCount === 0;
}
