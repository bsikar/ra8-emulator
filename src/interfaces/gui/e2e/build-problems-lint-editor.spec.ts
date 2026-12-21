import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { expect, test } from '@playwright/test';
import { attachPageErrorGuard, auditEditorialSlateScreen } from './helpers/editorial-slate-audit';
import { startServeFixture, type ServedEmulatorHandle } from './helpers/serve-fixture';

function findZigExecutable(): string | null {
  const candidates = [
    process.env['ZIG_EXE'] || '',
    'C:\\Users\\sikar\\AppData\\Local\\Programs\\Zig\\0.17.0\\zig.exe',
    'zig',
  ].filter(Boolean);
  for (const bin of candidates) {
    try {
      execFileSync(bin, ['version'], { stdio: 'ignore' });
      return bin;
    } catch {
      continue;
    }
  }
  return null;
}

function makeTempWorkspace(withBuildZig: boolean): string {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'ra8-e2e-ed-'));
  fs.mkdirSync(path.join(dir, 'src'), { recursive: true });
  fs.mkdirSync(path.join(dir, '.ra8-history'), { recursive: true });
  fs.mkdirSync(path.join(dir, '.zig-cache'), { recursive: true });
  fs.mkdirSync(path.join(dir, '.git'), { recursive: true });
  fs.writeFileSync(path.join(dir, '.ra8-history', 'secret.txt'), 'RA8_HIDDEN_SENTINEL\n', 'utf8');
  fs.writeFileSync(path.join(dir, '.zig-cache', 'tmp.txt'), 'RA8_HIDDEN_SENTINEL\n', 'utf8');
  fs.writeFileSync(path.join(dir, '.git', 'HEAD'), 'ref: refs/heads/main\n', 'utf8');
  fs.writeFileSync(
    path.join(dir, 'src', 'main.zig'),
    [
      'pub fn main() void {',
      '    var count: u32 = 0;',
      '    count +%= 1;',
      '}',
      '',
    ].join('\n'),
    'utf8'
  );
  if (withBuildZig) {
    fs.writeFileSync(
      path.join(dir, 'linker.ld'),
      [
        'ENTRY(_start)',
        'MEMORY { MRAM (rx) : ORIGIN = 0x02000000, LENGTH = 1M }',
        'SECTIONS {',
        '  .text : { KEEP(*(.vectors)) *(.text*) *(.rodata*) } > MRAM',
        '  .bss (NOLOAD) : { *(.bss*) } > MRAM',
        '}',
        '',
      ].join('\n'),
      'utf8'
    );
    fs.writeFileSync(
      path.join(dir, 'build.zig'),
      [
        'const std = @import("std");',
        'pub fn build(b: *std.Build) void {',
        '    const target = b.resolveTargetQuery(.{',
        '        .cpu_arch = .thumb,',
        '        .os_tag = .freestanding,',
        '        .abi = .eabi,',
        '        .cpu_model = .{ .explicit = &std.Target.arm.cpu.cortex_m85 },',
        '    });',
        '    const optimize = b.standardOptimizeOption(.{});',
        '    const exe = b.addExecutable(.{',
        '        .name = "ra8_e2e_app.elf",',
        '        .root_module = b.createModule(.{',
        '            .root_source_file = b.path("src/main.zig"),',
        '            .target = target,',
        '            .optimize = optimize,',
        '        }),',
        '    });',
        '    exe.setLinkerScript(b.path("linker.ld"));',
        '    exe.entry = .{ .symbol_name = "_start" };',
        '    b.installArtifact(exe);',
        '}',
        '',
      ].join('\n'),
      'utf8'
    );
    fs.writeFileSync(
      path.join(dir, 'src', 'main.zig'),
      [
        'const Vectors = extern struct { sp: usize, reset: *const fn () callconv(.c) noreturn };',
        'export const vectors linksection(".vectors") = Vectors{ .sp = 0x22010000, .reset = &_start };',
        'pub export fn _start() callconv(.c) noreturn {',
        '    var x: u32 = 1;',
        '    while (true) {',
        '        x +%= 1;',
        '    }',
        '}',
        '',
      ].join('\n'),
      'utf8'
    );
  }
  return dir;
}

test.describe('Build, Problems, Live Syntax Lint, Editor & Scratch Workspace', () => {
  let server: ServedEmulatorHandle | null = null;
  let tempDir: string | null = null;

  test.afterEach(async () => {
    if (server) {
      await server.stop();
      server = null;
    }
    if (tempDir && fs.existsSync(tempDir)) {
      fs.rmSync(tempDir, { recursive: true, force: true });
      tempDir = null;
    }
  });

  test('verifies lint squiggles, Error Lens, Problems drawer, Grammarly opt-out, Vim Shift+Shift, dot-dir hiding, and dirty confirm', async ({
    page,
  }) => {
    const guard = attachPageErrorGuard(page);
    tempDir = makeTempWorkspace(false);
    server = await startServeFixture(null, ['--workspace', tempDir]);

    await page.goto(`/open?ws=${encodeURIComponent(server.wsUrl)}`);
    await expect(page.getByTestId('workspace-explorer-panel')).toContainText('src', { timeout: 10_000 });
    await expect(page.getByTestId('workspace-explorer-panel')).not.toContainText('.ra8-history');
    await expect(page.getByTestId('workspace-explorer-panel')).not.toContainText('.zig-cache');
    await expect(page.getByTestId('workspace-explorer-panel')).not.toContainText('.git');

    await page.getByTestId('editor-tree-item-src/main.zig').click();
    await expect(page).toHaveURL(/\/editor$/);
    const cm = page.locator('.cm-content');
    await expect(cm).toBeVisible();

    await expect(cm).toHaveAttribute('spellcheck', 'false');
    await expect(cm).toHaveAttribute('data-gramm', 'false');
    await expect(cm).toHaveAttribute('data-enable-grammarly', 'false');
    await expect(page.locator('body')).toHaveAttribute('data-gramm', 'false');

    // Hidden tool dirs must not appear in Search Everywhere or Editor Sidebar Search
    await page.getByTestId('editor-sidebar-tab-search').click();
    await page.getByTestId('editor-search-input').fill('RA8_HIDDEN_SENTINEL');
    await page.getByTestId('editor-search-submit').click();
    await expect(page.getByTestId('editor-search-results')).toContainText('No matches found');
    await page.getByTestId('editor-sidebar-tab-files').click();

    // Enable Vim, focus CodeMirror in VIM: NORMAL, confirm Shift+Shift opens Search Everywhere & Shift+A does not
    await page.getByTestId('statusbar-vim').click();
    await expect(page.getByTestId('statusbar-vim')).toHaveText('VIM: NORMAL');
    await cm.click();
    await page.keyboard.down('Shift');
    await page.keyboard.press('A');
    await page.keyboard.up('Shift');
    await expect(page.getByTestId('search-everywhere-dialog')).toBeHidden();
    await page.keyboard.press('Shift');
    await page.keyboard.press('Shift');
    const seDialog = page.getByTestId('search-everywhere-dialog');
    await expect(seDialog).toBeVisible();
    await expect(seDialog).not.toContainText('.ra8-history');
    await page.keyboard.press('Escape');
    await expect(seDialog).toBeHidden();

    // Disable Vim so plain typing works reliably, inject syntax error, assert squiggle + Error Lens + Problems badge
    await page.getByTestId('statusbar-vim').click();
    await expect(page.getByTestId('statusbar-vim')).toHaveText('VIM: OFF');
    await cm.click();
    await page.keyboard.press('ControlOrMeta+a');
    await page.keyboard.type('pub fn broken() void {\n  const msg = "unterminated\n');
    await expect(page.locator('.cm-diag-squiggle-error').first()).toBeVisible();
    await expect(page.locator('.cm-diag-lens-error').first()).toBeVisible();
    await page.getByTestId('toggle-drawer-btn').click();
    await expect(page.getByTestId('drawer-problems-count')).toBeVisible();
    await page.getByTestId('bottom-drawer-tab-problems').click();
    await expect(page.getByTestId('drawer-problem-item').first()).toBeVisible();

    // Dirty tab close confirmation (Cancel / Revert)
    await page.getByTestId('editor-tab-close-src/main.zig').click();
    await expect(page.getByTestId('editor-unsaved-confirm-dialog')).toBeVisible();
    await page.getByTestId('editor-unsaved-cancel-btn').click();
    await expect(page.getByTestId('editor-unsaved-confirm-dialog')).toBeHidden();
    page.once('dialog', (dialog) => void dialog.accept());
    await page.getByTestId('editor-revert-btn').click();
    await expect(page.getByTestId('editor-saved-status')).toBeVisible();
    await expect(page.locator('.cm-diag-squiggle-error')).toHaveCount(0);
    guard.assertNoPageErrors();
  });

  test('runs real zig build, navigates from Problems error, fixes, rebuilds, and loads built ELF', async ({ page }) => {
    test.setTimeout(90_000);
    const zigBin = findZigExecutable();
    test.skip(!zigBin, 'zig compiler unavailable');
    const guard = attachPageErrorGuard(page);
    tempDir = makeTempWorkspace(true);
    const mainPath = path.join(tempDir, 'src', 'main.zig');
    const validSrc = fs.readFileSync(mainPath, 'utf8');
    fs.writeFileSync(mainPath, 'pub export fn _start() callconv(.c) noreturn { undefined_sym(); }\n', 'utf8');

    server = await startServeFixture(null, ['--workspace', tempDir, '--build-zig', zigBin!]);
    await page.goto(`/open?ws=${encodeURIComponent(server.wsUrl)}`);
    await page.getByTestId('toggle-drawer-btn').click();
    await page.getByTestId('bottom-drawer-tab-build').click();
    await page.getByTestId('drawer-build-run-btn').click();
    await expect(page.getByTestId('drawer-build-status')).toHaveText('failed', { timeout: 60_000 });

    await page.getByTestId('bottom-drawer-tab-problems').click();
    const firstProblem = page.getByTestId('drawer-problem-item').first();
    await expect(firstProblem).toBeVisible();
    await firstProblem.click();
    await expect(page).toHaveURL(/\/editor$/);
    await expect(page.getByTestId('editor-active-path')).toContainText('main.zig');

    // Fix file, save, rebuild, and load artifact via 1-click Load Built ELF
    await page.getByTestId('editor-tree-item-src/main.zig').click();
    await page.getByTestId('editor-textarea').locator('.cm-content').click();
    await page.keyboard.press('ControlOrMeta+a');
    await page.keyboard.type(validSrc.trimEnd());
    await page.getByTestId('editor-save-btn').click();
    await expect(page.getByTestId('editor-saved-status')).toBeVisible();

    await page.getByTestId('bottom-drawer-tab-build').click();
    await page.getByTestId('drawer-build-run-btn').click();
    await expect(page.getByTestId('drawer-build-status')).toHaveText('succeeded', { timeout: 60_000 });
    await expect(page.getByTestId('build-artifact-bar')).toBeVisible({ timeout: 15_000 });
    await page.getByTestId('build-load-elf-btn').click();
    await expect(page).toHaveURL(/\/debug$/, { timeout: 15_000 });
    await expect(page.locator('[data-reg="pc"]')).toContainText(/0x[0-9a-f]{8}/);
    guard.assertNoPageErrors();
  });

  test('supports offline Scratch Zig Project create, edit, save, search, and delete', async ({ page }) => {
    const guard = attachPageErrorGuard(page);
    await page.goto('/editor');
    await page.getByTestId('editor-empty-scratch-btn').click();
    await expect(page.getByTestId('editor-active-path')).toContainText('src / main.zig');

    await page.getByTestId('editor-new-file-toggle').click();
    await page.getByTestId('explorer-dialog-input').fill('src/helper.zig');
    await page.getByTestId('explorer-dialog-confirm').click();
    await expect(page.getByTestId('editor-active-path')).toContainText('src / helper.zig');

    await page.locator('.cm-content').click();
    await page.keyboard.type('pub const SCRATCH_TOKEN: u32 = 7;\n');
    await page.getByTestId('editor-save-btn').click();
    await expect(page.getByTestId('editor-saved-status')).toBeVisible();

    await page.getByTestId('editor-sidebar-tab-search').click();
    await page.getByTestId('editor-search-input').fill('SCRATCH_TOKEN');
    await page.getByTestId('editor-search-submit').click();
    await expect(page.getByTestId('editor-search-results')).toContainText('src/helper.zig');
    await page.getByTestId('editor-sidebar-tab-files').click();

    await page.getByTestId('explorer-row-menu-src/helper.zig').click();
    await page.getByTestId('ctx-delete').click();
    await page.getByTestId('explorer-dialog-confirm').click();
    await expect(page.getByTestId('editor-tree-item-src/helper.zig')).toBeHidden();
    await auditEditorialSlateScreen(page, 'scratch-zig-editor');
    guard.assertNoPageErrors();
  });
});
