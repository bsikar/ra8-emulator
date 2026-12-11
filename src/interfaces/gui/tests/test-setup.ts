import '@angular/compiler';
import '@analogjs/vitest-angular/setup-zone';

import { getTestBed } from '@angular/core/testing';
import {
  BrowserDynamicTestingModule,
  platformBrowserDynamicTesting,
} from '@angular/platform-browser-dynamic/testing';

const TESTBED_KEY = Symbol.for('ra8-testbed-init');
const globalObj = globalThis as Record<symbol, boolean | undefined>;

if (!globalObj[TESTBED_KEY]) {
  globalObj[TESTBED_KEY] = true;
  getTestBed().initTestEnvironment(
    BrowserDynamicTestingModule,
    platformBrowserDynamicTesting(),
    { teardown: { destroyAfterEach: true } }
  );
}

const POLYFILL_KEY = Symbol.for('ra8-cm-jsdom-polyfills');
if (!globalObj[POLYFILL_KEY]) {
  globalObj[POLYFILL_KEY] = true;

  if (typeof globalThis.ResizeObserver === 'undefined') {
    class ResizeObserverStub {
      public observe(): void {}
      public unobserve(): void {}
      public disconnect(): void {}
    }
    globalThis.ResizeObserver = ResizeObserverStub as unknown as typeof ResizeObserver;
  }

  if (typeof Range !== 'undefined') {
    const emptyRect = (): DOMRect => ({
      x: 0,
      y: 0,
      top: 0,
      left: 0,
      bottom: 0,
      right: 0,
      width: 0,
      height: 0,
      toJSON: () => ({}),
    });
    if (typeof Range.prototype.getClientRects !== 'function') {
      Range.prototype.getClientRects = () =>
        Object.assign([], { item: () => null }) as unknown as DOMRectList;
    }
    if (typeof Range.prototype.getBoundingClientRect !== 'function') {
      Range.prototype.getBoundingClientRect = emptyRect;
    }
  }

  if (typeof Element !== 'undefined' && typeof Element.prototype.scrollIntoView !== 'function') {
    Element.prototype.scrollIntoView = () => {};
  }
}
