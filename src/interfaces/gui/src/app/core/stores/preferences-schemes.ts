export type WorkbenchSchemeId =
  | 'editorial-slate-vivid'
  | 'tokyo-slate'
  | 'nordic-frost'
  | 'high-contrast-mono';

export interface WorkbenchSchemeTokens {
  tokKw: string;
  tokType: string;
  tokFn: string;
  tokNum: string;
  tokId: string;
  tokCmt: string;
  signalCursor: string;
  signalNominal: string;
  signalFault: string;
}

export interface WorkbenchSchemeSpec {
  id: WorkbenchSchemeId;
  name: string;
  subtitle: string;
  isDefault?: boolean;
  swatches: readonly [string, string, string, string, string, string];
  tokens: WorkbenchSchemeTokens;
  lightTokens: WorkbenchSchemeTokens;
}

export const WORKBENCH_SCHEMES: readonly WorkbenchSchemeSpec[] = [
  {
    id: 'editorial-slate-vivid',
    name: 'Editorial Slate Vivid',
    subtitle: 'Balanced architectural chroma · 9.5:1 contrast',
    isDefault: true,
    swatches: ['#95a6c8', '#7faab8', '#f2f5fc', '#c4aa84', '#7fa88d', '#d9776c'],
    tokens: {
      tokKw: '#95a6c8',
      tokType: '#7faab8',
      tokFn: '#f2f5fc',
      tokNum: '#c4aa84',
      tokId: '#c8cdd8',
      tokCmt: '#5a606d',
      signalCursor: '#b8c4d9',
      signalNominal: '#7fa88d',
      signalFault: '#d9776c',
    },
    lightTokens: {
      tokKw: '#36528c',
      tokType: '#1d6b7a',
      tokFn: '#141923',
      tokNum: '#8a5614',
      tokId: '#273244',
      tokCmt: '#687588',
      signalCursor: '#3b5998',
      signalNominal: '#2b7a4b',
      signalFault: '#b9382e',
    },
  },
  {
    id: 'tokyo-slate',
    name: 'Tokyo Slate',
    subtitle: 'Higher-saturation indigo, cyan, and warm amber',
    swatches: ['#9d8ec7', '#73b7c9', '#eef2fc', '#d4a672', '#82b39a', '#de7d78'],
    tokens: {
      tokKw: '#9d8ec7',
      tokType: '#73b7c9',
      tokFn: '#eef2fc',
      tokNum: '#d4a672',
      tokId: '#c6cee0',
      tokCmt: '#5c6375',
      signalCursor: '#a9b9de',
      signalNominal: '#82b39a',
      signalFault: '#de7d78',
    },
    lightTokens: {
      tokKw: '#5b459e',
      tokType: '#146d82',
      tokFn: '#1a2234',
      tokNum: '#965a18',
      tokId: '#2c364c',
      tokCmt: '#6a738a',
      signalCursor: '#42599e',
      signalNominal: '#257654',
      signalFault: '#c23f3a',
    },
  },
  {
    id: 'nordic-frost',
    name: 'Nordic Frost',
    subtitle: 'Cool arctic blues, sage, and muted aurora accents',
    swatches: ['#88a4bf', '#8ebbb8', '#edf3f8', '#ccb28b', '#8fb59b', '#cf7975'],
    tokens: {
      tokKw: '#88a4bf',
      tokType: '#8ebbb8',
      tokFn: '#edf3f8',
      tokNum: '#ccb28b',
      tokId: '#d2dae4',
      tokCmt: '#616c7a',
      signalCursor: '#a7c0d4',
      signalNominal: '#8fb59b',
      signalFault: '#cf7975',
    },
    lightTokens: {
      tokKw: '#2f5d84',
      tokType: '#236e6a',
      tokFn: '#15202b',
      tokNum: '#876124',
      tokId: '#2b3847',
      tokCmt: '#627182',
      signalCursor: '#356080',
      signalNominal: '#2d7548',
      signalFault: '#b43e3a',
    },
  },
  {
    id: 'high-contrast-mono',
    name: 'High-Contrast Mono',
    subtitle: 'Achromatic weight & luminance hierarchy (WCAG AAA)',
    swatches: ['#ffffff', '#dce2ee', '#e4e8f2', '#adb4c2', '#96bfa4', '#e3887e'],
    tokens: {
      tokKw: '#ffffff',
      tokType: '#dce2ee',
      tokFn: '#ffffff',
      tokNum: '#e4e8f2',
      tokId: '#cad0dc',
      tokCmt: '#7e8594',
      signalCursor: '#e6ecf8',
      signalNominal: '#96bfa4',
      signalFault: '#e3887e',
    },
    lightTokens: {
      tokKw: '#0a0d14',
      tokType: '#222b3a',
      tokFn: '#0a0d14',
      tokNum: '#2e3848',
      tokId: '#1f2937',
      tokCmt: '#596475',
      signalCursor: '#1e293b',
      signalNominal: '#1d6b3f',
      signalFault: '#a62620',
    },
  },
];
