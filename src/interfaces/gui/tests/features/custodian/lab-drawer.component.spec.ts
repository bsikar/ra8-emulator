import { ComponentFixture, TestBed } from '@angular/core/testing';
import { CAP_CUSTODIAN, type CustodianEvent, type Hello } from 'ra8-rpc-client';
import { Subject } from 'rxjs';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import { RpcConnectionStore } from '../../../src/app/core/rpc/rpc-connection.store';
import { CustodianStore } from '../../../src/app/core/stores/custodian.store';
import { LabDrawerComponent } from '../../../src/app/features/custodian/lab-drawer.component';

describe('LabDrawerComponent', () => {
  let fixture: ComponentFixture<LabDrawerComponent>;
  let store: CustodianStore;

  beforeEach(async () => {
    TestBed.resetTestingModule();
    const client = {
      subscribe: vi.fn(async () => true),
      custodianOverview: vi.fn(async () => ({
        boards: [{ board_id: 'ra8p1-bench-0', state: 'leased', holder: 'ci-runner', version: 2 }],
      })),
      custodianTake: vi.fn(async () => ({
        board_id: 'ra8p1-bench-0',
        lease_id: 'L99',
        generation: 4,
        expires_at: new Date(Date.now() + 1_200_000).toISOString(),
      })),
      custodianExtend: vi.fn(),
      custodianRelease: vi.fn(async () => true),
      custodianCancelWait: vi.fn(async () => true),
    };
    const rpcMock = {
      serverCaps: () => CAP_CUSTODIAN,
      observeOnly: () => false,
      activeClient: client,
      connected$: new Subject<Hello>(),
      disconnected$: new Subject<void>(),
      custodianEvent$: new Subject<CustodianEvent>(),
      pushToast: vi.fn(),
      noteOptionalError: vi.fn(),
    };

    await TestBed.configureTestingModule({
      imports: [LabDrawerComponent],
      providers: [CustodianStore, { provide: RpcConnectionStore, useValue: rpcMock }],
    }).compileComponents();

    store = TestBed.inject(CustodianStore);
    fixture = TestBed.createComponent(LabDrawerComponent);
  });

  it('renders drawer boards and opens takeover confirmation modal', async () => {
    await store.refreshOverview();
    store.openDrawer();
    fixture.detectChanges();

    const el = fixture.nativeElement as HTMLElement;
    expect(el.querySelector('[data-testid="lab-bench-drawer"]')).not.toBeNull();
    expect(el.textContent).toContain('ra8p1-bench-0');

    const takeBtn = el.querySelector<HTMLButtonElement>('[data-testid="lab-takeover-btn"]');
    takeBtn?.click();
    fixture.detectChanges();
    expect(el.querySelector('[data-testid="yield-takeover-modal"]')).not.toBeNull();
  });
});
