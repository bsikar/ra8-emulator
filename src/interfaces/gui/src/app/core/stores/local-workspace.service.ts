import { Injectable, signal } from '@angular/core';
import {
  WorkspaceEntryKind,
  type WorkspaceSearchFileGroup,
  type WorkspaceSearchResult,
  type WorkspaceTreeNode,
} from 'ra8-rpc-client';
import type { EditorTab } from '../../features/editor/workspace-editor-io';
import { detectLanguageLabel } from '../../features/editor/workspace-file-routing';
import { isHiddenToolPath } from '../../features/editor/workspace-tree-helpers';

export type LocalWorkspaceMode = 'none' | 'scratch' | 'folder';

interface DirHandleLike {
  name: string;
  entries(): AsyncIterableIterator<[string, FileSystemEntryLike]>;
}

interface FileHandleLike {
  kind: 'file';
  name: string;
  getFile(): Promise<File>;
  createWritable(): Promise<{ write(data: string): Promise<void>; close(): Promise<void> }>;
}

interface DirectoryHandleLike extends DirHandleLike {
  kind: 'directory';
}

type FileSystemEntryLike = FileHandleLike | DirectoryHandleLike;

const SCRATCH_FILES: Readonly<Record<string, string>> = {
  'README.md': [
    '# RA8 Scratch Zig Workspace',
    '',
    'This in-browser workspace lets you draft and edit Zig firmware without a host daemon.',
    'Connect to `ra8_emulator serve --workspace <dir>` to run `zig build` and flash targets.',
    '',
  ].join('\n'),
  'build.zig': [
    'const std = @import("std");',
    '',
    'pub fn build(b: *std.Build) void {',
    '    const target = b.standardTargetOptions(.{});',
    '    const optimize = b.standardOptimizeOption(.{});',
    '    const exe = b.addExecutable(.{',
    '        .name = "ra8_app",',
    '        .root_source_file = b.path("src/main.zig"),',
    '        .target = target,',
    '        .optimize = optimize,',
    '    });',
    '    b.installArtifact(exe);',
    '}',
    '',
  ].join('\n'),
  'src/main.zig': [
    'const std = @import("std");',
    '',
    'pub fn main() void {',
    '    var ticks: u32 = 0;',
    '    while (true) {',
    '        ticks +%= 1;',
    '    }',
    '}',
    '',
  ].join('\n'),
};

function makeEmptyVersion() {
  return { kind: WorkspaceEntryKind.File, size: 0n, modifiedNs: 0n, identity: 0n };
}

export function canPickLocalDirectory(): boolean {
  return typeof window !== 'undefined' && 'showDirectoryPicker' in window;
}

@Injectable({ providedIn: 'root' })
export class LocalWorkspaceService {
  private readonly memoryFiles = new Map<string, string>();
  private readonly fileHandles = new Map<string, FileHandleLike>();

  public readonly mode = signal<LocalWorkspaceMode>('none');
  public readonly name = signal<string>('');
  public readonly lastWalkTruncated = signal<boolean>(false);
  public readonly active = (): boolean => this.mode() !== 'none';

  public openScratch(): WorkspaceTreeNode[] {
    this.memoryFiles.clear();
    this.fileHandles.clear();
    this.lastWalkTruncated.set(false);
    for (const [path, body] of Object.entries(SCRATCH_FILES)) this.memoryFiles.set(path, body);
    this.mode.set('scratch');
    this.name.set('Scratch Zig Project');
    return this.buildMemoryTree();
  }

  public async openLocalFolder(): Promise<WorkspaceTreeNode[] | null> {
    if (!canPickLocalDirectory()) return null;
    const picker = (window as unknown as { showDirectoryPicker: () => Promise<DirHandleLike> }).showDirectoryPicker;
    const root = await picker();
    this.memoryFiles.clear();
    this.fileHandles.clear();
    const nodes: WorkspaceTreeNode[] = [];
    await this.walkDirectory(root, '', 0, nodes);
    nodes.sort((a, b) => a.path.localeCompare(b.path));
    this.mode.set('folder');
    this.name.set(root.name || 'Local Folder');
    return nodes;
  }

  public clear(): void {
    this.memoryFiles.clear();
    this.fileHandles.clear();
    this.mode.set('none');
    this.name.set('');
  }

  public hasFile(path: string): boolean {
    return this.memoryFiles.has(path) || this.fileHandles.has(path);
  }

  public async readTab(path: string): Promise<EditorTab | null> {
    const handle = this.fileHandles.get(path);
    const content = handle ? await (await handle.getFile()).text() : this.memoryFiles.get(path);
    if (content === undefined) return null;
    const sizeBytes = new TextEncoder().encode(content).length;
    return {
      path,
      name: path.split('/').pop() ?? path,
      kind: 'text',
      language: detectLanguageLabel(path),
      content,
      savedContent: content,
      sizeBytes,
      version: { ...makeEmptyVersion(), size: BigInt(sizeBytes) },
      dirty: false,
      saving: false,
      saveError: null,
      lastSavedIso: null,
    };
  }

  public async saveFile(path: string, content: string): Promise<boolean> {
    const handle = this.fileHandles.get(path);
    if (handle) {
      const writable = await handle.createWritable();
      await writable.write(content);
      await writable.close();
      return true;
    }
    if (this.mode() === 'scratch') {
      this.memoryFiles.set(path, content);
      return true;
    }
    return false;
  }

  public createFile(path: string): WorkspaceTreeNode[] {
    if (!this.memoryFiles.has(path)) this.memoryFiles.set(path, '');
    return this.buildMemoryTree();
  }

  public deleteFile(path: string): WorkspaceTreeNode[] {
    const prefix = `${path}/`;
    for (const key of Array.from(this.memoryFiles.keys())) {
      if (key === path || key.startsWith(prefix)) this.memoryFiles.delete(key);
    }
    return this.buildMemoryTree();
  }

  public moveFile(from: string, to: string): WorkspaceTreeNode[] {
    const prefix = `${from}/`;
    for (const key of Array.from(this.memoryFiles.keys())) {
      if (key === from) {
        this.memoryFiles.set(to, this.memoryFiles.get(key) ?? '');
        this.memoryFiles.delete(key);
      } else if (key.startsWith(prefix)) {
        this.memoryFiles.set(`${to}/${key.slice(prefix.length)}`, this.memoryFiles.get(key) ?? '');
        this.memoryFiles.delete(key);
      }
    }
    return this.buildMemoryTree();
  }

  public searchFiles(query: string, opts: { regex: boolean; caseInsensitive: boolean }): WorkspaceSearchResult {
    const flags = opts.caseInsensitive ? 'i' : '';
    const pattern = opts.regex ? new RegExp(query, flags) : null;
    const needle = opts.caseInsensitive ? query.toLowerCase() : query;
    const results: WorkspaceSearchFileGroup[] = [];
    let matchCount = 0;
    let searchedFiles = 0;
    for (const [path, body] of Array.from(this.memoryFiles.entries()).sort(([a], [b]) => a.localeCompare(b))) {
      if (isHiddenToolPath(path)) continue;
      searchedFiles += 1;
      const matches: WorkspaceSearchFileGroup['matches'] = [];
      const lines = body.split(/\r?\n/);
      for (let i = 0; i < lines.length; i++) {
        const line = lines[i] ?? '';
        const found = pattern ? pattern.exec(line) : null;
        const col = pattern ? (found ? found.index : -1) : (opts.caseInsensitive ? line.toLowerCase() : line).indexOf(needle);
        const length = pattern ? (found?.[0].length ?? query.length) : query.length;
        if (col >= 0) matches.push({ line: i + 1, column: col + 1, length, preview: line.slice(0, 140) });
      }
      if (matches.length > 0) {
        results.push({ path, matches });
        matchCount += matches.length;
      }
    }
    return {
      fileCount: results.length,
      matchCount,
      searchedFiles,
      skippedBinary: 0,
      truncated: false,
      resultsJson: JSON.stringify(results),
      results,
    };
  }

  private buildMemoryTree(): WorkspaceTreeNode[] {
    const dirs = new Set<string>();
    const out: WorkspaceTreeNode[] = [];
    for (const [path, body] of Array.from(this.memoryFiles.entries()).sort(([a], [b]) => a.localeCompare(b))) {
      const parts = path.split('/');
      for (let i = 1; i < parts.length; i++) dirs.add(parts.slice(0, i).join('/'));
      out.push({ path, name: parts.at(-1) ?? path, kind: 'file', size: body.length, modified_ns: 0 });
    }
    for (const dir of Array.from(dirs).sort()) {
      out.push({ path: dir, name: dir.split('/').pop() ?? dir, kind: 'directory', size: 0, modified_ns: 0 });
    }
    return out.sort((a, b) => a.path.localeCompare(b.path));
  }

  private async walkDirectory(dir: DirHandleLike, prefix: string, depth: number, out: WorkspaceTreeNode[]): Promise<void> {
    if (depth > 4 || out.length >= 250) { this.lastWalkTruncated.set(true); return; }
    for await (const [entryName, handle] of dir.entries()) {
      if (out.length >= 250) { this.lastWalkTruncated.set(true); break; }
      if (entryName === 'node_modules' || isHiddenToolPath(entryName)) continue;
      const rel = prefix ? `${prefix}/${entryName}` : entryName;
      if (handle.kind === 'directory') {
        out.push({ path: rel, name: entryName, kind: 'directory', size: 0, modified_ns: 0 });
        await this.walkDirectory(handle, rel, depth + 1, out);
      } else {
        this.fileHandles.set(rel, handle);
        out.push({ path: rel, name: entryName, kind: 'file', size: 0, modified_ns: 0 });
      }
    }
  }
}
