import { DestroyRef, Injectable, computed, effect, inject, signal } from '@angular/core';
import { takeUntilDestroyed } from '@angular/core/rxjs-interop';
import { Access, Core, type ElfSymbol, type NamedPointResult } from 'ra8-rpc-client';
import { formatHex32 } from '../../shared/utils/hex';
import { RpcConnectionStore } from '../rpc/rpc-connection.store';

export interface RestoredBreakpointSummary {
  applied: number;
  deferred: number;
  unresolved: number;
}

function isHexAddressLabel(label: string): boolean {
  return /^0x[0-9a-f]+$/i.test(label.trim());
}

export interface BreakpointEntry {
  id: number;
  core: Core;
  address: number;
  label: string;
  deferred: boolean;
}

export interface WatchpointEntry {
  id: number;
  core: Core;
  first: number;
  last: number;
  access: Access;
}

@Injectable({ providedIn: 'root' })
export class DebugPointsStore {
  private readonly rpc = inject(RpcConnectionStore);
  private readonly bpLabelsCpu0 = new Map<number, string>();
  private readonly bpLabelsCpu1 = new Map<number, string>();

  public readonly cpu0Breakpoints = signal<Map<number, number>>(new Map());
  public readonly cpu1Breakpoints = signal<Map<number, number>>(new Map());
  public readonly deferredBreakpoints = signal<BreakpointEntry[]>([]);
  public readonly disabledBreakpoints = signal<BreakpointEntry[]>([]);
  public readonly watchpoints = signal<WatchpointEntry[]>([]);

  public readonly allBreakpoints = computed<BreakpointEntry[]>(() => {
    const out: BreakpointEntry[] = [];
    for (const [address, id] of this.cpu0Breakpoints().entries()) {
      out.push({
        id,
        core: Core.Cpu0,
        address,
        label: this.bpLabelsCpu0.get(address) ?? formatHex32(address),
        deferred: false,
      });
    }
    for (const [address, id] of this.cpu1Breakpoints().entries()) {
      out.push({
        id,
        core: Core.Cpu1,
        address,
        label: this.bpLabelsCpu1.get(address) ?? formatHex32(address),
        deferred: false,
      });
    }
    return [...out, ...this.deferredBreakpoints()];
  });

  constructor() {
    effect(() => {
      if (!this.rpc.sessionLoaded()) this.reset();
    });
    this.rpc.sessionChanged$.pipe(takeUntilDestroyed(inject(DestroyRef))).subscribe(() => this.reset());
  }

  private reset(): void {
    this.cpu0Breakpoints.set(new Map());
    this.cpu1Breakpoints.set(new Map());
    this.bpLabelsCpu0.clear();
    this.bpLabelsCpu1.clear();
    this.deferredBreakpoints.set([]);
    this.disabledBreakpoints.set([]);
    this.watchpoints.set([]);
  }

  public async disableBreakpoint(bp: BreakpointEntry): Promise<boolean> {
    if (bp.deferred || this.rpc.observeOnly()) return false;
    const ok = await this.toggleBreakpoint(bp.address, bp.core);
    if (ok) {
      this.disabledBreakpoints.update((list) =>
        list.some((x) => x.core === bp.core && x.address === bp.address) ? list : [...list, bp]
      );
    }
    return ok;
  }

  public async enableBreakpoint(bp: BreakpointEntry): Promise<boolean> {
    if (this.rpc.observeOnly()) return false;
    const ok = await this.toggleBreakpoint(bp.address, bp.core, bp.label);
    if (ok) this.dropDisabledBreakpoint(bp);
    return ok;
  }

  public dropDisabledBreakpoint(bp: BreakpointEntry): void {
    this.disabledBreakpoints.update((list) =>
      list.filter((x) => !(x.address === bp.address && x.core === bp.core))
    );
  }

  public async removeBreakpoint(bp: BreakpointEntry): Promise<boolean> {
    if (this.rpc.observeOnly()) return false;
    if (!bp.deferred) return this.toggleBreakpoint(bp.address, bp.core);
    const client = this.rpc.activeClient;
    if (client) {
      try {
        await client.clearBreakpointById(bp.core, bp.id);
      } catch (err) {
        this.rpc.noteOptionalError(err, 'Clear deferred breakpoint');
      }
    }
    this.deferredBreakpoints.update((arr) =>
      arr.filter((item) => !(item.id === bp.id && item.core === bp.core && item.label === bp.label))
    );
    return true;
  }

  public async toggleBreakpoint(address: number, core: Core, label?: string): Promise<boolean> {
    const client = this.rpc.activeClient;
    if (!client) return false;
    const normalized = (address & ~1) >>> 0;
    const sig = core === Core.Cpu1 ? this.cpu1Breakpoints : this.cpu0Breakpoints;
    const labels = core === Core.Cpu1 ? this.bpLabelsCpu1 : this.bpLabelsCpu0;
    const next = new Map(sig());
    try {
      const existingId = next.get(normalized);
      if (existingId !== undefined) {
        await client.clearBreakpointById(core, existingId);
        next.delete(normalized);
        labels.delete(normalized);
      } else {
        const id = await client.setBreakpointId(core, normalized);
        next.set(normalized, id);
        if (label) labels.set(normalized, label);
      }
      sig.set(next);
      return true;
    } catch (err) {
      this.rpc.reportError('Breakpoint error', err);
      return false;
    }
  }

  public async addNamedBreakpoint(name: string, core: Core): Promise<NamedPointResult | null> {
    const client = this.rpc.activeClient;
    const clean = name.trim();
    if (!client || !clean) return null;
    try {
      const res = await client.setBreakpointByName(core, clean);
      this.recordNamedPoint(core, clean, res);
      return res;
    } catch (err) {
      this.rpc.reportError(`Named breakpoint "${clean}" failed`, err);
      return null;
    }
  }

  public collectSymbolBreakpointNames(core: Core, elfSymbols: readonly ElfSymbol[]): string[] {
    const names = new Set<string>();
    for (const entry of this.deferredBreakpoints()) {
      if (entry.core !== core) continue;
      const clean = entry.label.trim();
      if (clean && !isHexAddressLabel(clean)) names.add(clean);
    }
    const sig = core === Core.Cpu1 ? this.cpu1Breakpoints : this.cpu0Breakpoints;
    const labels = core === Core.Cpu1 ? this.bpLabelsCpu1 : this.bpLabelsCpu0;
    for (const address of sig().keys()) {
      const explicit = labels.get(address)?.trim();
      if (explicit && !isHexAddressLabel(explicit)) {
        names.add(explicit);
        continue;
      }
      const norm = (address & ~1) >>> 0;
      const match = elfSymbols.find((s) => ((s.address & ~1) >>> 0) === norm);
      if (match?.name) names.add(match.name);
    }
    return [...names];
  }

  public collectAddressBreakpoints(core: Core, elfSymbols: readonly ElfSymbol[]): number[] {
    const out: number[] = [];
    const sig = core === Core.Cpu1 ? this.cpu1Breakpoints : this.cpu0Breakpoints;
    const labels = core === Core.Cpu1 ? this.bpLabelsCpu1 : this.bpLabelsCpu0;
    for (const addr of sig().keys()) {
      const explicit = labels.get(addr)?.trim();
      const norm = (addr & ~1) >>> 0;
      const hasSym = (explicit && !isHexAddressLabel(explicit)) || elfSymbols.some((s) => ((s.address & ~1) >>> 0) === norm);
      if (!hasSym) out.push(norm);
    }
    return out;
  }

  public async restoreAddressBreakpoints(core: Core, addresses: readonly number[]): Promise<number> {
    const client = this.rpc.activeClient;
    if (!client || addresses.length === 0) return 0;
    let restored = 0;
    for (const addr of addresses) {
      if (await this.toggleBreakpoint(addr, core)) restored += 1;
    }
    return restored;
  }

  public async clearBreakpointsForCore(core: Core): Promise<void> {
    const client = this.rpc.activeClient;
    const sig = core === Core.Cpu1 ? this.cpu1Breakpoints : this.cpu0Breakpoints;
    const labels = core === Core.Cpu1 ? this.bpLabelsCpu1 : this.bpLabelsCpu0;
    const ids = [
      ...sig().values(),
      ...this.deferredBreakpoints()
        .filter((b) => b.core === core)
        .map((b) => b.id),
    ];
    if (client) {
      for (const id of ids) {
        try {
          await client.clearBreakpointById(core, id);
        } catch (err) {
          this.rpc.noteOptionalError(err, 'Clear breakpoint before reload');
        }
      }
    }
    sig.set(new Map());
    labels.clear();
    this.deferredBreakpoints.update((arr) => arr.filter((b) => b.core !== core));
    this.disabledBreakpoints.update((arr) => arr.filter((b) => b.core !== core));
  }

  public async restoreNamedBreakpoints(
    core: Core,
    names: readonly string[]
  ): Promise<RestoredBreakpointSummary> {
    const unique = [...new Set(names.map((n) => n.trim()).filter(Boolean))];
    const client = this.rpc.activeClient;
    if (!client || unique.length === 0) {
      return { applied: 0, deferred: 0, unresolved: unique.length };
    }
    let applied = 0;
    let deferred = 0;
    let unresolved = 0;
    for (const clean of unique) {
      try {
        const res = await client.setBreakpointByName(core, clean);
        this.recordNamedPoint(core, clean, res);
        if (res.deferred) deferred += 1;
        else applied += 1;
      } catch (err) {
        this.rpc.noteOptionalError(err, `Unresolved breakpoint symbol on reload (${clean})`);
        unresolved += 1;
      }
    }
    return { applied, deferred, unresolved };
  }

  private recordNamedPoint(core: Core, clean: string, res: NamedPointResult): void {
    if (res.deferred) {
      this.deferredBreakpoints.update((arr) => [
        ...arr.filter((b) => !(b.core === core && b.label === clean)),
        { id: res.id, core, address: 0, label: clean, deferred: true },
      ]);
      return;
    }
    const normalized = (res.address & ~1) >>> 0;
    const sig = core === Core.Cpu1 ? this.cpu1Breakpoints : this.cpu0Breakpoints;
    const labels = core === Core.Cpu1 ? this.bpLabelsCpu1 : this.bpLabelsCpu0;
    const next = new Map(sig());
    next.set(normalized, res.id);
    labels.set(normalized, clean);
    sig.set(next);
  }

  public async addWatchpoint(
    address: number,
    sizeBytes = 4,
    access: Access = Access.Write,
    core: Core = Core.Cpu0
  ): Promise<boolean> {
    const client = this.rpc.activeClient;
    if (!client) return false;
    const first = address >>> 0;
    const last = (first + Math.max(1, sizeBytes) - 1) >>> 0;
    try {
      const id = await client.setWatchpoint(core, first, last, access);
      this.watchpoints.update((arr) => [...arr, { id, core, first, last, access }]);
      return true;
    } catch (err) {
      this.rpc.reportError('Watchpoint failed', err);
      return false;
    }
  }

  public async removeWatchpoint(wp: WatchpointEntry): Promise<void> {
    const client = this.rpc.activeClient;
    if (client) {
      try {
        await client.clearWatchpoint(wp.core, wp.id);
      } catch (err) {
        this.rpc.reportError('Clear watchpoint failed', err);
      }
    }
    this.watchpoints.update((arr) => arr.filter((item) => !(item.id === wp.id && item.core === wp.core)));
  }
}
