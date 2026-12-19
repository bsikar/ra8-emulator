import { TestBed } from '@angular/core/testing';
import { Core, type CoverageSnapshot, type RA8RpcClient } from 'ra8-rpc-client';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { ProfileStore } from '../../../src/app/core/stores/profile.store';
import { ProfileCoveragePaneComponent } from '../../../src/app/features/profile/profile-coverage-pane.component';

const SAMPLE_COVERAGE: CoverageSnapshot = {
  schema_version: 1,
  summary: {
    files: 2,
    functions_found: 3,
    functions_hit: 2,
    function_pct: 66.7,
    lines_found: 10,
    lines_hit: 8,
    line_pct: 80.0,
    branches_found: 4,
    branches_hit: 3,
    branch_pct: 75.0,
    mcdc_decisions_total: 2,
    mcdc_decisions_covered: 1,
    mcdc_conditions_total: 4,
    mcdc_conditions_covered: 3,
    mcdc_pct: 75.0,
    unmapped_blocks: 2,
    unmapped_branches: 1,
  },
  files: [
    {
      path: 'src/motor/foc.c',
      functions_found: 2,
      functions_hit: 1,
      lines_found: 6,
      lines_hit: 5,
      branches_found: 2,
      branches_hit: 2,
      functions: [
        { name: 'foc_step', start_line: 20, start_pc: 0x0200_1000, hits: 18 },
        { name: 'foc_fault', start_line: 45, start_pc: 0x0200_1120, hits: 0 },
      ],
      lines: [
        { line: 20, hits: 18 },
        { line: 24, hits: 18 },
        { line: 46, hits: 0 },
      ],
      branches: [{ line: 24, pc: 0x0200_1020, block_id: 3, taken: 12, not_taken: 6 }],
    },
    {
      path: 'src/drivers/uart.c',
      functions_found: 1,
      functions_hit: 1,
      lines_found: 4,
      lines_hit: 3,
      branches_found: 2,
      branches_hit: 1,
      functions: [{ name: 'uart_tx', start_line: 10, start_pc: 0x0200_2000, hits: 9 }],
      lines: [{ line: 10, hits: 9 }],
      branches: [],
    },
  ],
};

describe('ProfileCoveragePaneComponent', () => {
  it('renders KPI strip, filters files, expands line/function/branch hits, and invokes Refresh/Reset RPCs', async () => {
    TestBed.configureTestingModule({});
    const rpc = TestBed.inject(RpcConnectionStore);
    const profile = TestBed.inject(ProfileStore);

    let snapshotCalls = 0;
    let resetCalls = 0;
    const fakeClient = {
      getCoverageSnapshot: async (_core: Core) => {
        snapshotCalls += 1;
        return SAMPLE_COVERAGE;
      },
      resetCoverage: async (_core: Core) => {
        resetCalls += 1;
        return true;
      },
    } as unknown as RA8RpcClient;

    rpc.connectionState.set('connected');
    rpc.sessionLoaded.set(true);
    Object.defineProperty(rpc, 'activeClient', { get: () => fakeClient });
    profile.coverage.set(SAMPLE_COVERAGE);

    const fixture = TestBed.createComponent(ProfileCoveragePaneComponent);
    fixture.detectChanges();
    const el: HTMLElement = fixture.nativeElement;

    const kpi = el.querySelector('[data-testid="coverage-kpi-strip"]');
    expect(kpi?.textContent).toContain('80.0%');
    expect(kpi?.textContent).toContain('75.0%');
    expect(kpi?.textContent).toContain('66.7%');
    expect(kpi?.textContent).toContain('3/4 cond');
    expect(el.querySelector('[data-testid="coverage-unmapped-note"]')?.textContent).toContain('2 blocks');

    const rows = el.querySelectorAll('[data-testid="coverage-file-row"]');
    expect(rows.length).toBe(2);

    (rows[0] as HTMLElement).click();
    fixture.detectChanges();
    const details = el.querySelector('[data-testid="coverage-file-details"]');
    expect(details).not.toBeNull();
    expect(details?.textContent).toContain('foc_step');
    expect(details?.textContent).toContain('foc_fault');
    expect(details?.textContent).toContain('L24');
    expect(details?.textContent).toContain('BR T:12 / NT:6');
    expect(details?.querySelectorAll('[data-testid="coverage-line-row"]').length).toBe(3);

    const filterInput = el.querySelector('[data-testid="coverage-file-filter"]') as HTMLInputElement;
    filterInput.value = 'uart';
    filterInput.dispatchEvent(new Event('input'));
    fixture.detectChanges();
    expect(el.querySelectorAll('[data-testid="coverage-file-row"]').length).toBe(1);

    (el.querySelector('[data-testid="coverage-refresh-btn"]') as HTMLButtonElement).click();
    await fixture.whenStable();
    expect(snapshotCalls).toBe(1);

    (el.querySelector('[data-testid="coverage-reset-btn"]') as HTMLButtonElement).click();
    await fixture.whenStable();
    expect(resetCalls).toBe(1);
    expect(snapshotCalls).toBe(2);
  });
});
