import { Injectable, computed, effect, inject, signal } from '@angular/core';
import {
  LogicSnapshotFormat,
  type ParsedLogicSnapshot,
  decodeUtf8,
  parseLogicSnapshotJson,
} from 'ra8-rpc-client';
import {
  type DecodedSpan,
  createSampleLogicSnapshot,
  decodeSnapshotProtocols,
} from '../../features/logic-analyzer/protocol-decoders';
import { RpcConnectionStore } from '../rpc/rpc-connection.store';
import { ExecutionStore } from './execution.store';
import { RewindStore } from './rewind.store';

@Injectable({ providedIn: 'root' })
export class LogicAnalyzerStore {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly execution = inject(ExecutionStore);
  private readonly rewind = inject(RewindStore);

  public readonly snapshot = signal<ParsedLogicSnapshot | null>(null);
  public readonly loading = signal<boolean>(false);
  public readonly errorMessage = signal<string | null>(null);
  public readonly isDemo = signal<boolean>(false);
  public readonly syncToTimeTravel = signal<boolean>(true);
  public readonly uartBaudRate = signal<number>(115200);
  public readonly viewStartNs = signal<number>(0);
  public readonly viewEndNs = signal<number>(100_000);
  public readonly cursorNs = signal<number>(0);
  public readonly sourceLabel = signal<string>('Idle');

  public readonly decodedSpans = computed<DecodedSpan[]>(() => {
    const snap = this.snapshot();
    if (!snap) return [];
    return decodeSnapshotProtocols(snap, this.uartBaudRate());
  });

  public readonly totalSpanNs = computed<number>(() => {
    const snap = this.snapshot();
    if (!snap) return 100_000;
    let maxNs = snap.nowNs;
    for (const tr of snap.transitions) {
      if (tr.tsNs > maxNs) maxNs = tr.tsNs;
    }
    return Math.max(1_000, maxNs);
  });

  constructor() {
    effect(() => {
      const vt = Number(this.execution.virtualTimeNs());
      if (this.syncToTimeTravel() && Number.isFinite(vt) && vt >= 0) {
        this.cursorNs.set(vt);
      }
    });
  }

  /** Fetch the latest logic analyzer capture via RPC `lab_logic_snapshot` (0x01AD). */
  public async refreshFromRpc(maxEvents = 4096): Promise<boolean> {
    const client = this.rpc.activeClient;
    if (!client) {
      this.errorMessage.set('Connect a live session to capture pin waveforms, or click Load Demo.');
      return false;
    }
    this.loading.set(true);
    this.errorMessage.set(null);
    try {
      const reply = await client.labLogicSnapshot({
        sinceNs: 0n,
        untilNs: 0n,
        maxEvents,
        format: LogicSnapshotFormat.Json,
      });
      const parsed = parseLogicSnapshotJson(reply.data);
      this.isDemo.set(false);
      this.applySnapshot(parsed, 'RPC 0x01AD');
      return true;
    } catch (err) {
      const detail = err instanceof Error ? err.message : String(err);
      this.errorMessage.set(
        `Live pin trace unavailable on this target (${detail}). Click Load Demo to inspect sample UART/SPI/I2C decoding.`
      );
      this.rpc.noteOptionalError(err, 'Logic snapshot unavailable');
      return false;
    } finally {
      this.loading.set(false);
    }
  }

  /** Export current logic trace in IEEE 1364 VCD format via `lab_logic_snapshot(format=Vcd)`. */
  public async exportVcdText(): Promise<string | null> {
    const client = this.rpc.activeClient;
    if (client) {
      try {
        const reply = await client.labLogicSnapshot({
          sinceNs: 0n,
          untilNs: 0n,
          maxEvents: 16384,
          format: LogicSnapshotFormat.Vcd,
        });
        return decodeUtf8(reply.data);
      } catch (err) {
        this.rpc.noteOptionalError(err, 'VCD export');
      }
    }
    return null;
  }

  /** Load a deterministic UART/SPI/I2C sample capture for offline inspection or demos. */
  public loadSampleCapture(): void {
    this.errorMessage.set(null);
    this.isDemo.set(true);
    this.applySnapshot(createSampleLogicSnapshot(), 'DEMO · Sample Bus');
  }

  public applySnapshot(snap: ParsedLogicSnapshot, label: string): void {
    this.snapshot.set(snap);
    this.sourceLabel.set(label);
    this.fitAll();
  }

  public fitAll(): void {
    const total = this.totalSpanNs();
    this.viewStartNs.set(0);
    this.viewEndNs.set(total);
  }

  public zoom(factor: number, anchorNs?: number): void {
    const start = this.viewStartNs();
    const end = this.viewEndNs();
    const span = Math.max(10, end - start);
    const center = anchorNs ?? (start + end) / 2;
    const ratio = (center - start) / span;
    const total = this.totalSpanNs();
    const nextSpan = Math.max(20, Math.min(total * 2, span * factor));
    let nextStart = center - nextSpan * ratio;
    let nextEnd = nextStart + nextSpan;
    if (nextStart < 0) {
      nextEnd -= nextStart;
      nextStart = 0;
    }
    this.viewStartNs.set(Math.round(nextStart));
    this.viewEndNs.set(Math.round(Math.max(nextStart + 20, nextEnd)));
  }

  public panBy(deltaNs: number): void {
    const start = this.viewStartNs();
    const end = this.viewEndNs();
    const span = Math.max(20, end - start);
    const total = this.totalSpanNs();
    const clampedStart = Math.max(0, Math.min(Math.max(0, total - span * 0.25), start + deltaNs));
    this.viewStartNs.set(Math.round(clampedStart));
    this.viewEndNs.set(Math.round(clampedStart + span));
  }

  /** Scrub cursor to `tsNs` and sync to Rewind time-travel when history is active. */
  public scrubTo(tsNs: number): void {
    const clamped = Math.max(0, Math.round(tsNs));
    this.cursorNs.set(clamped);
    if (this.syncToTimeTravel() && this.rewind.historySupported() && this.rpc.isConnected()) {
      void this.rewind.seekTo(`${clamped}ns`);
    }
  }
}
