import type { WorkspaceSearchResult, WorkspaceTreeNode } from 'ra8-rpc-client';
import type { EditorTab } from './workspace-editor-io';
import { detectLanguageLabel } from './workspace-file-routing';

export const HIDDEN_TOOL_DIRS = new Set(['.ra8-builds', '.ra8-history', '.zig-cache', '.git', 'node_modules']);

/** Returns true when any path segment belongs to an internal tool, cache, or VCS directory. */
export function isHiddenToolPath(relPath: string): boolean {
  return relPath.replace(/\\/g, '/').split('/').some((seg) => HIDDEN_TOOL_DIRS.has(seg));
}

/** Strips internal tool/history directory matches from a workspace search response. */
export function filterWorkspaceSearchResult(res: WorkspaceSearchResult): WorkspaceSearchResult {
  const results = res.results.filter((g) => !isHiddenToolPath(g.path));
  return {
    ...res,
    results,
    fileCount: results.length,
    matchCount: results.reduce((sum, g) => sum + g.matches.length, 0),
  };
}

export interface VisibleTreeRow {
  node: WorkspaceTreeNode;
  depth: number;
  expanded: boolean;
}

export interface BreadcrumbSegment {
  label: string;
  path: string;
  isLast: boolean;
}

/** Returns the parent directory path for a workspace-relative path, or `""` for root-level entries. */
export function parentDirOf(relPath: string): string {
  const clean = relPath.replace(/^\/+|\/+$/g, '');
  const idx = clean.lastIndexOf('/');
  return idx > 0 ? clean.slice(0, idx) : '';
}

/** Returns all ancestor directory paths of `relPath`, ordered from outermost to innermost. */
export function ancestorsOf(relPath: string): string[] {
  const clean = relPath.replace(/^\/+|\/+$/g, '');
  if (!clean) return [];
  const parts = clean.split('/');
  const out: string[] = [];
  for (let i = 1; i < parts.length; i++) {
    out.push(parts.slice(0, i).join('/'));
  }
  return out;
}

/** Joins a relative parent directory and child name cleanly without leading slashes. */
export function joinWorkspacePath(dir: string, name: string): string {
  const cleanDir = dir.replace(/^\/+|\/+$/g, '');
  const cleanName = name.replace(/^\/+|\/+$/g, '');
  if (!cleanDir) return cleanName;
  if (!cleanName) return cleanDir;
  return `${cleanDir}/${cleanName}`;
}

/** Builds clickable breadcrumb segments for a workspace-relative path. */
export function buildBreadcrumbSegments(relPath: string | null | undefined): BreadcrumbSegment[] {
  const clean = (relPath ?? '').replace(/^\/+|\/+$/g, '');
  if (!clean) return [];
  const parts = clean.split('/').filter((p) => p.length > 0);
  return parts.map((label, idx) => ({
    label,
    path: parts.slice(0, idx + 1).join('/'),
    isLast: idx === parts.length - 1,
  }));
}

/** Flattens workspace tree nodes into visible indented rows based on expanded directory paths. */
export function buildVisibleTreeRows(
  entries: readonly WorkspaceTreeNode[],
  expanded: ReadonlySet<string>
): VisibleTreeRow[] {
  const rows: VisibleTreeRow[] = [];
  for (const node of entries) {
    const parts = node.path.split('/');
    let hidden = false;
    for (let i = 1; i < parts.length; i++) {
      const ancestor = parts.slice(0, i).join('/');
      if (!expanded.has(ancestor)) {
        hidden = true;
        break;
      }
    }
    if (hidden) continue;
    rows.push({
      node,
      depth: Math.max(0, parts.length - 1),
      expanded: node.kind === 'directory' && expanded.has(node.path),
    });
  }
  return rows;
}

/** Returns true if `candidate` equals `target` or resides inside directory `target`. */
export function pathMatchesOrDescends(candidate: string, target: string): boolean {
  return candidate === target || candidate.startsWith(`${target}/`);
}

/** Rewrites a relative path when `fromPath` is renamed or moved to `toPath`. */
export function rewriteMovedPath(candidate: string, fromPath: string, toPath: string): string {
  if (candidate === fromPath) return toPath;
  if (candidate.startsWith(`${fromPath}/`)) {
    return `${toPath}${candidate.slice(fromPath.length)}`;
  }
  return candidate;
}

/** Updates an open editor tab if it matches or descends from a moved/renamed path. */
export function rewriteTabOnMove(tab: EditorTab, fromPath: string, toPath: string): EditorTab {
  if (!pathMatchesOrDescends(tab.path, fromPath)) return tab;
  const nextPath = rewriteMovedPath(tab.path, fromPath, toPath);
  const nextName = nextPath.split('/').pop() ?? nextPath;
  return {
    ...tab,
    path: nextPath,
    name: nextName,
    language: tab.kind === 'text' ? detectLanguageLabel(nextPath) : tab.language,
  };
}

/** Rewrites expanded directory paths after renaming or moving a file or folder. */
export function rewriteExpandedDirsOnMove(
  expanded: ReadonlySet<string>,
  fromPath: string,
  toPath: string
): Set<string> {
  const next = new Set<string>();
  for (const dir of expanded) {
    next.add(rewriteMovedPath(dir, fromPath, toPath));
  }
  for (const anc of ancestorsOf(toPath)) {
    next.add(anc);
  }
  return next;
}

/** Removes deleted directory paths and their descendants from the expanded-folder set. */
export function pruneExpandedDirsOnDelete(
  expanded: ReadonlySet<string>,
  deletedPath: string
): Set<string> {
  const next = new Set<string>();
  for (const dir of expanded) {
    if (!pathMatchesOrDescends(dir, deletedPath)) next.add(dir);
  }
  return next;
}
