import { TestBed } from '@angular/core/testing';
import { RewindStore } from '../../src/app/core/stores/rewind.store';
import { RewindRouteComponent } from '../../src/app/routes/rewind.route';

describe('RewindRouteComponent', () => {
  it('shows empty-state gate when history is disabled and full DAG/diff UI when enabled', () => {
    TestBed.configureTestingModule({});
    const rewind = TestBed.inject(RewindStore);
    const fixture = TestBed.createComponent(RewindRouteComponent);
    fixture.detectChanges();

    const el: HTMLElement = fixture.nativeElement;
    expect(el.textContent).toContain('EXECUTION BRANCHES');
    expect(el.querySelector('[data-testid="rewind-empty-state"]')).not.toBeNull();
    expect(el.querySelector('[data-testid="rewind-copy-cmd-btn"]')).not.toBeNull();

    rewind.historySupported.set(true);
    fixture.detectChanges();

    expect(el.querySelector('[data-testid="rewind-empty-state"]')).toBeNull();
    expect(el.textContent).toContain('BRANCH DAG');
    expect(el.textContent).toContain('STATE DIFF');
    expect(el.querySelector('[data-testid="rewind-step-back-btn"]')).not.toBeNull();
    expect(el.querySelector('[data-testid="rewind-diff-swap-btn"]')).not.toBeNull();
    expect(el.querySelector('[data-testid="rewind-export-tar-btn"]')).not.toBeNull();
  });
});
