/**
 * Complete RA8 Emulator WebSocket RPC client adding backend workspace, build,
 * project, artifact transfer, and target lease methods (`0x0140..0x0193`).
 */

import { crc32 } from "../binary/crc32.js";
import {
  ArtifactChunk,
  ArtifactCommit,
  ArtifactDescriptor,
  ArtifactExportResult,
  decodeArtifactChunk,
  decodeArtifactCommit,
  decodeArtifactDescriptor,
  decodeArtifactId,
  encodeArtifactBegin,
  encodeArtifactChunk,
  encodeArtifactExport,
  encodeArtifactId,
  encodeArtifactRead,
  streamArtifactExport,
  streamArtifactImport,
} from "../wire/artifacts.js";
import {
  BuildStartArgs,
  BuildStatus,
  decodeBuildId,
  decodeBuildStatus,
  encodeBuildId,
  encodeBuildStart,
} from "../wire/build.js";
import {
  ProjectPrepared,
  decodeProjectPrepared,
  encodeProjectBuild,
  encodeProjectOpen,
} from "../wire/project.js";
import { encodeProfileToggle } from "../wire/session.js";
import {
  TARGET_FLASH_MAX_CHUNK,
  TARGET_FLASH_MAX_ELF,
  TargetEntry,
  TargetFlashBeginArgs,
  TargetFlashChunkArgs,
  TargetFlashCommitArgs,
  TargetFlashReceiptArgs,
  TargetPerformArgs,
  TargetSelection,
  decodeTargetText,
  decodeTargetsList,
  encodeTargetFlashBegin,
  encodeTargetFlashChunk,
  encodeTargetFlashCommit,
  encodeTargetFlashReceipt,
  encodeTargetPerform,
  encodeTargetSelection,
} from "../wire/targets.js";
import { Method } from "../wire/types.js";
import {
  WorkspaceContents,
  WorkspaceListArgs,
  WorkspacePage,
  WorkspaceReadArgs,
  WorkspaceVersion,
  WorkspaceWriteArgs,
  decodeWorkspaceContents,
  decodeWorkspacePage,
  decodeWorkspaceVersion,
  decodeWorkspaceWatch,
  encodeWorkspaceList,
  encodeWorkspacePath,
  encodeWorkspaceRead,
  encodeWorkspaceWatch,
  encodeWorkspaceWrite,
} from "../wire/workspace.js";
import {
  WorkspaceCreateEntryArgs,
  WorkspaceDeleteEntryArgs,
  WorkspaceMeta,
  WorkspaceMoveEntryArgs,
  WorkspaceReadTextArgs,
  WorkspaceSearchArgs,
  WorkspaceSearchResult,
  WorkspaceTextContents,
  WorkspaceTreeArgs,
  WorkspaceTreePage,
  decodeWorkspaceMeta,
  decodeWorkspaceSearchResult,
  decodeWorkspaceTextContents,
  decodeWorkspaceTreePage,
  encodeWorkspaceCreateEntry,
  encodeWorkspaceDeleteEntry,
  encodeWorkspaceMoveEntry,
  encodeWorkspaceReadText,
  encodeWorkspaceSearch,
  encodeWorkspaceTree,
} from "../wire/workspace-files.js";
import {
  WorkspaceCreateArgs,
  WorkspaceInfo,
  WorkspaceOpenArgs,
  WorkspaceRegistryPage,
  decodeWorkspaceInfo,
  decodeWorkspaceRegistryPage,
  encodeWorkspaceCreate,
  encodeWorkspaceId,
  encodeWorkspaceOpen,
} from "../wire/workspace-lifecycle.js";
import { RA8RpcDebugClient } from "./ws-debug.js";

/** Full RA8 Emulator WebSocket RPC Client (`0x0100..0x0193`). */
export class RA8RpcClient extends RA8RpcDebugClient {
  public async workspaceList(args: WorkspaceListArgs): Promise<WorkspacePage> {
    return decodeWorkspacePage(await this.call(Method.WorkspaceList, encodeWorkspaceList(args)));
  }

  public async workspaceStat(path: string): Promise<WorkspaceVersion> {
    return decodeWorkspaceVersion(await this.call(Method.WorkspaceStat, encodeWorkspacePath(path)));
  }

  public async workspaceRead(args: WorkspaceReadArgs): Promise<WorkspaceContents> {
    return decodeWorkspaceContents(await this.call(Method.WorkspaceRead, encodeWorkspaceRead(args)));
  }

  public async workspaceWrite(args: WorkspaceWriteArgs): Promise<WorkspaceVersion> {
    return decodeWorkspaceVersion(await this.call(Method.WorkspaceWrite, encodeWorkspaceWrite(args)));
  }

  public async workspaceWatch(path: string): Promise<number> {
    return decodeWorkspaceWatch(await this.call(Method.WorkspaceWatch, encodeWorkspacePath(path)));
  }

  public workspaceUnwatch(id: number): Promise<boolean> {
    return this.ack(Method.WorkspaceUnwatch, encodeWorkspaceWatch(id));
  }

  public async workspaceCreate(args: WorkspaceCreateArgs): Promise<WorkspaceInfo> {
    return decodeWorkspaceInfo(
      await this.call(Method.WorkspaceCreate, encodeWorkspaceCreate(args))
    );
  }

  public async workspaceOpen(args: WorkspaceOpenArgs): Promise<WorkspaceInfo> {
    return decodeWorkspaceInfo(
      await this.call(Method.WorkspaceOpen, encodeWorkspaceOpen(args))
    );
  }

  public async workspaceInfo(): Promise<WorkspaceInfo> {
    return decodeWorkspaceInfo(await this.call(Method.WorkspaceInfo, new Uint8Array(0)));
  }

  public async workspaceListWorkspaces(): Promise<WorkspaceRegistryPage> {
    return decodeWorkspaceRegistryPage(
      await this.call(Method.WorkspaceListWorkspaces, new Uint8Array(0))
    );
  }

  public workspaceDetach(): Promise<boolean> {
    return this.ack(Method.WorkspaceDetach, new Uint8Array(0));
  }

  public workspaceRemove(id: string): Promise<boolean> {
    return this.ack(Method.WorkspaceRemove, encodeWorkspaceId(id));
  }

  public async workspaceTree(args: WorkspaceTreeArgs = {}): Promise<WorkspaceTreePage> {
    return decodeWorkspaceTreePage(await this.call(Method.WorkspaceTree, encodeWorkspaceTree(args)));
  }

  public async workspaceCreateEntry(args: WorkspaceCreateEntryArgs): Promise<WorkspaceVersion> {
    return decodeWorkspaceVersion(
      await this.call(Method.WorkspaceCreateEntry, encodeWorkspaceCreateEntry(args))
    );
  }

  public async workspaceMoveEntry(args: WorkspaceMoveEntryArgs): Promise<WorkspaceVersion> {
    return decodeWorkspaceVersion(
      await this.call(Method.WorkspaceMoveEntry, encodeWorkspaceMoveEntry(args))
    );
  }

  public workspaceDeleteEntry(args: WorkspaceDeleteEntryArgs): Promise<boolean> {
    return this.ack(Method.WorkspaceDeleteEntry, encodeWorkspaceDeleteEntry(args));
  }

  public async workspaceMeta(path: string): Promise<WorkspaceMeta> {
    return decodeWorkspaceMeta(await this.call(Method.WorkspaceMeta, encodeWorkspacePath(path)));
  }

  public async workspaceReadText(args: WorkspaceReadTextArgs): Promise<WorkspaceTextContents> {
    return decodeWorkspaceTextContents(
      await this.call(Method.WorkspaceReadText, encodeWorkspaceReadText(args))
    );
  }

  public async workspaceSearch(args: WorkspaceSearchArgs): Promise<WorkspaceSearchResult> {
    return decodeWorkspaceSearchResult(
      await this.call(Method.WorkspaceSearch, encodeWorkspaceSearch(args))
    );
  }

  public async buildStart(args: BuildStartArgs): Promise<bigint> {
    return decodeBuildId(await this.call(Method.BuildStart, encodeBuildStart(args)));
  }

  public async buildStatus(id: bigint | number): Promise<BuildStatus> {
    return decodeBuildStatus(await this.call(Method.BuildStatus, encodeBuildId(id)));
  }

  public buildCancel(id: bigint | number): Promise<boolean> {
    return this.ack(Method.BuildCancel, encodeBuildId(id));
  }

  public projectOpen(config: string): Promise<boolean> {
    return this.ack(Method.ProjectOpen, encodeProjectOpen(config));
  }

  public projectClose(): Promise<boolean> {
    return this.ack(Method.ProjectClose, new Uint8Array(0));
  }

  public async projectBuild(recipe: string): Promise<bigint> {
    return decodeBuildId(await this.call(Method.ProjectBuild, encodeProjectBuild(recipe)));
  }

  public async projectPrepare(id: bigint | number): Promise<ProjectPrepared> {
    return decodeProjectPrepared(await this.call(Method.ProjectPrepare, encodeBuildId(id)));
  }

  public async artifactsExportBegin(recording = false): Promise<ArtifactDescriptor> {
    return decodeArtifactDescriptor(
      await this.call(Method.ArtifactsExportBegin, encodeArtifactExport(recording))
    );
  }

  public async artifactsExportRead(
    id: bigint | number,
    offset: bigint | number,
    length: number
  ): Promise<ArtifactChunk> {
    return decodeArtifactChunk(
      await this.call(Method.ArtifactsExportRead, encodeArtifactRead(id, offset, length))
    );
  }

  public async artifactsImportBegin(total: bigint | number, sha256: Uint8Array): Promise<bigint> {
    return decodeArtifactId(
      await this.call(Method.ArtifactsImportBegin, encodeArtifactBegin(total, sha256))
    );
  }

  public artifactsImportWrite(
    id: bigint | number,
    offset: bigint | number,
    bytes: Uint8Array
  ): Promise<boolean> {
    return this.ack(Method.ArtifactsImportWrite, encodeArtifactChunk(id, offset, bytes));
  }

  public async artifactsImportEnd(id: bigint | number): Promise<ArtifactCommit> {
    return decodeArtifactCommit(await this.call(Method.ArtifactsImportEnd, encodeArtifactId(id)));
  }

  public artifactsAbort(id: bigint | number): Promise<boolean> {
    return this.ack(Method.ArtifactsAbort, encodeArtifactId(id));
  }

  public exportArtifact(
    recording = false,
    onProgress?: (readBytes: number, totalBytes: number) => void,
    chunkSize?: number
  ): Promise<ArtifactExportResult> {
    return streamArtifactExport(
      (m, a, t) => this.call(m, a, t),
      recording,
      onProgress,
      chunkSize
    );
  }

  public importArtifact(
    bytes: Uint8Array,
    onProgress?: (sentBytes: number, totalBytes: number) => void,
    chunkSize?: number
  ): Promise<ArtifactCommit> {
    return streamArtifactImport(
      (m, a, t) => this.call(m, a, t),
      bytes,
      onProgress,
      chunkSize
    );
  }

  public async targetsList(): Promise<{ json: string; targets: TargetEntry[] }> {
    return decodeTargetsList(await this.call(Method.TargetsList, new Uint8Array(0)));
  }

  public targetsReserve(selection: TargetSelection): Promise<boolean> {
    return this.ack(Method.TargetsReserve, encodeTargetSelection(selection));
  }

  public targetsRelease(): Promise<boolean> {
    return this.ack(Method.TargetsRelease, new Uint8Array(0));
  }

  public async targetsPerform(args: TargetPerformArgs): Promise<string> {
    return decodeTargetText(await this.call(Method.TargetsPerform, encodeTargetPerform(args)));
  }

  public targetFlashBegin(args: TargetFlashBeginArgs): Promise<boolean> {
    return this.ack(Method.TargetFlashBegin, encodeTargetFlashBegin(args));
  }

  public targetFlashChunk(args: TargetFlashChunkArgs): Promise<boolean> {
    return this.ack(Method.TargetFlashChunk, encodeTargetFlashChunk(args));
  }

  public async targetFlashCommit(args: TargetFlashCommitArgs): Promise<string> {
    return decodeTargetText(await this.call(Method.TargetFlashCommit, encodeTargetFlashCommit(args), 60_000));
  }

  public async targetFlashReceipt(args: TargetFlashReceiptArgs): Promise<string> {
    return decodeTargetText(await this.call(Method.TargetFlashReceipt, encodeTargetFlashReceipt(args), 60_000));
  }

  public async targetFlashElf(
    selection: TargetSelection,
    elfBytes: Uint8Array,
    opts?: { reset?: boolean; uart?: boolean },
    onChunk?: (sentBytes: number, totalBytes: number) => void
  ): Promise<string> {
    if (elfBytes.length === 0) throw new Error("ELF image is empty");
    if (elfBytes.length > TARGET_FLASH_MAX_ELF) {
      throw new Error(`ELF image exceeds ${TARGET_FLASH_MAX_ELF} byte flash limit`);
    }
    onChunk?.(0, elfBytes.length);
    const began = await this.targetFlashBegin({ totalLen: elfBytes.length, checksum: crc32(elfBytes) });
    if (!began) throw new Error("Target flash begin was refused");
    for (let offset = 0; offset < elfBytes.length; offset += TARGET_FLASH_MAX_CHUNK) {
      const end = Math.min(offset + TARGET_FLASH_MAX_CHUNK, elfBytes.length);
      const sent = await this.targetFlashChunk({ offset, bytes: elfBytes.subarray(offset, end) });
      if (!sent) throw new Error(`Target flash chunk refused at offset ${offset}`);
      onChunk?.(end, elfBytes.length);
    }
    return this.targetFlashCommit({ ...selection, reset: opts?.reset, uart: opts?.uart });
  }

  public setProfileFolded(enabled: boolean, every = 1000): Promise<boolean> {
    return this.ack(Method.SetProfileFolded, encodeProfileToggle(enabled, every));
  }
}
