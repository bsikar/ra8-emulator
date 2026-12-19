import { TestBed } from '@angular/core/testing';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { ExecutionStore } from '../../../src/app/core/stores/execution.store';
import { LogicAnalyzerStore } from '../../../src/app/core/stores/logic-analyzer.store';
import { RewindStore } from '../../../src/app/core/stores/rewind.store';
import { LogicAnalyzerPaneComponent } from '../../../src/app/features/logic-analyzer/logic-analyzer-pane.component';
import {
  createSampleLogicSnapshot,
  decodeSnapshotProtocols,
} from '../../../src/app/features/logic-analyzer/protocol-decoders';

describe('Logic Analyzer decoders, store & pane', () => {
  beforeEach(() => {
    TestBed.configureTestingModule({});
  });

  it('decodes UART, SPI, and I2C protocol frames accurately', () => {
    const snap = createSampleLogicSnapshot();
    const decoded = decodeSnapshotProtocols(snap, 115200);

    const uart = decoded.filter((s) => s.protocol === 'uart');
    expect(uart.map((u) => u.value)).toEqual([0x4f, 0x4b]);
    expect(uart.every((u) => u.ok)).toBe(true);

    const spi = decoded.filter((s) => s.protocol === 'spi');
    expect(spi.length).toBe(1);
    expect(spi[0]?.value).toBe(0xa5);
    expect(spi[0]?.label).toContain('0xA5');

    const i2c = decoded.filter((s) => s.protocol === 'i2c');
    expect(i2c.map((x) => x.label)).toEqual(['START', '0x50:W ACK', '0x42 ACK', 'STOP']);
  });

  it('zooms, pans, and syncs scrub cursor with ExecutionStore and RewindStore', () => {
    const store = TestBed.inject(LogicAnalyzerStore);
    const execution = TestBed.inject(ExecutionStore);
    const rewind = TestBed.inject(RewindStore);
    const rpc = TestBed.inject(RpcConnectionStore);

    store.loadSampleCapture();
    expect(store.viewStartNs()).toBe(0);
    expect(store.viewEndNs()).toBeGreaterThanOrEqual(220_000);

    const beforeSpan = store.viewEndNs() - store.viewStartNs();
    store.zoom(0.5);
    expect(store.viewEndNs() - store.viewStartNs()).toBeLessThan(beforeSpan);

    store.panBy(10_000);
    expect(store.viewStartNs()).toBeGreaterThan(0);

    execution.virtualTimeNs.set(42_500n);
    TestBed.flushEffects();
    expect(store.cursorNs()).toBe(42_500);

    rpc.connectionState.set('connected');
    rewind.historySupported.set(true);
    const seekSpy = vi.spyOn(rewind, 'seekTo').mockResolvedValue(true);
    store.scrubTo(15_000);
    expect(store.cursorNs()).toBe(15_000);
    expect(seekSpy).toHaveBeenCalledWith('15000ns');
  });

  it('renders waveform canvas and decoded protocol chips in LogicAnalyzerPaneComponent', () => {
    const fixture = TestBed.createComponent(LogicAnalyzerPaneComponent);
    fixture.detectChanges();
    const el: HTMLElement = fixture.nativeElement;
    expect(el.querySelector('[data-testid="la-empty-state"]')).not.toBeNull();

    (el.querySelector('[data-testid="la-demo-btn"]') as HTMLButtonElement).click();
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="logic-waveform-canvas"]')).not.toBeNull();
    const strip = el.querySelector('[data-testid="la-decoded-strip"]')?.textContent ?? '';
    expect(strip).toContain('UART');
    expect(strip).toContain('SPI');
    expect(strip).toContain('I2C');
  });
});
