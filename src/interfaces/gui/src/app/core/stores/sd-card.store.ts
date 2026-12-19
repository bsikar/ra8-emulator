import { Injectable, computed, signal } from '@angular/core';

export interface StagedSdCardImage {
  name: string;
  sizeBytes: number;
  bytes: Uint8Array;
  fsLabel: string;
  loadedIso: string;
}

/** Inspect the first 512 bytes of an SD image to identify FAT16/FAT32/MBR signatures. */
export function inspectSdCardHeader(bytes: Uint8Array): string {
  if (bytes.byteLength < 512) return 'Raw binary image';
  const sig = (bytes[510] ?? 0) | ((bytes[511] ?? 0) << 8);
  const dec = new TextDecoder('ascii');
  if (sig === 0xaa55) {
    const fat32 = dec.decode(bytes.subarray(82, 87)).trim();
    if (fat32 === 'FAT32') return 'FAT32 volume';
    const fat16 = dec.decode(bytes.subarray(54, 59)).trim();
    if (fat16.startsWith('FAT')) return `${fat16} volume`;
    return 'MBR partitioned image';
  }
  return 'Raw SD image';
}

/** Holds client-side staged SD card images dropped or imported in browser WASM mode. */
@Injectable({ providedIn: 'root' })
export class SdCardStore {
  public readonly stagedImage = signal<StagedSdCardImage | null>(null);
  public readonly hasImage = computed(() => this.stagedImage() !== null);

  public stageImage(name: string, bytes: Uint8Array): StagedSdCardImage {
    const copy = new Uint8Array(bytes.byteLength);
    copy.set(bytes);
    const entry: StagedSdCardImage = {
      name,
      sizeBytes: copy.byteLength,
      bytes: copy,
      fsLabel: inspectSdCardHeader(copy),
      loadedIso: new Date().toISOString(),
    };
    this.stagedImage.set(entry);
    return entry;
  }

  public clear(): void {
    this.stagedImage.set(null);
  }
}
