import { AfterViewInit, Directive, ElementRef, OnDestroy, inject } from '@angular/core';

const FOCUSABLE_SEL =
  'a[href], button:not([disabled]), input:not([disabled]), select:not([disabled]), textarea:not([disabled]), [tabindex]:not([tabindex="-1"])';

@Directive({
  selector: '[appFocusTrap]',
  host: {
    '(keydown.tab)': 'onTab($event)',
    '(keydown.shift.tab)': 'onTab($event)',
  },
})
export class FocusTrapDirective implements AfterViewInit, OnDestroy {
  private readonly host = inject<ElementRef<HTMLElement>>(ElementRef);
  private previousFocus: HTMLElement | null = null;

  public ngAfterViewInit(): void {
    if (typeof document === 'undefined') return;
    const active = document.activeElement;
    this.previousFocus = active instanceof HTMLElement ? active : null;
    queueMicrotask(() => {
      const root = this.host.nativeElement;
      if (root.contains(document.activeElement)) return;
      const first = this.getFocusable()[0];
      if (first) {
        first.focus();
      } else {
        if (!root.hasAttribute('tabindex')) root.setAttribute('tabindex', '-1');
        root.focus();
      }
    });
  }

  public ngOnDestroy(): void {
    const prev = this.previousFocus;
    this.previousFocus = null;
    if (prev && typeof document !== 'undefined' && document.contains(prev)) {
      queueMicrotask(() => prev.focus());
    }
  }

  protected onTab(event: Event): void {
    if (!(event instanceof KeyboardEvent)) return;
    const items = this.getFocusable();
    if (items.length === 0) {
      event.preventDefault();
      return;
    }
    const first = items[0]!;
    const last = items[items.length - 1]!;
    const active = document.activeElement;
    if (event.shiftKey) {
      if (active === first || !this.host.nativeElement.contains(active)) {
        event.preventDefault();
        last.focus();
      }
    } else if (active === last || !this.host.nativeElement.contains(active)) {
      event.preventDefault();
      first.focus();
    }
  }

  private getFocusable(): HTMLElement[] {
    return Array.from(this.host.nativeElement.querySelectorAll<HTMLElement>(FOCUSABLE_SEL)).filter(
      (el) => el.offsetParent !== null || el === document.activeElement
    );
  }
}
