# RA8 Emulator Virtual Lab Guide

The Virtual Lab subsystem turns `ra8_emulator` into a deterministic multi-board hardware-in-the-loop (HIL) laboratory with live protocol capture, logic-analyzer waveform export, programmable network impairment, and audio capture/streaming.

## Architecture & Boundary Rules (ADR 0004 D20)

All Virtual Lab core simulation and format encoders live in `src/session/lab/` and are **100% pure in-memory / `*std.Io.Writer`** with zero host OS imports (see [HOST_LAYER.md](HOST_LAYER.md) for the ADR 0004 boundary and [RPC_AND_SERVE.md](RPC_AND_SERVE.md) for the `serve` transport/auth diagram):

| Module | Responsibility |
| --- | --- |
| `src/session/lab/pcapng.zig` | PCAP-NG SHB/IDB/EPB encoder (`LINKTYPE` Ethernet, 802.11/Radiotap, USB, BLE HCI/LE LL, SocketCAN CAN-FD) |
| `src/session/lab/logic.zig` | Deterministic pin/bus transition recorder (GPIO, SPI, I2C, UART, PWM, GLCDC) + compact JSON snapshot |
| `src/session/lab/vcd.zig` | IEEE 1364-2001 Value Change Dump (`.vcd`) stream exporter |
| `src/session/lab/sigrok.zig` | Sigrok Session (`.sr`) Stored-ZIP archive builder (`version`, `metadata`, `logic-1-1`) with IEEE CRC-32 |
| `src/session/lab/impairment.zig` | Deterministic seeded link-impairment queue (latency, jitter, drop ppm/every-N, bit-flip corruption) |
| `src/session/lab/eth_switch.zig` | Virtual L2 learning Ethernet switch (MAC learning, aging, flooding, per-port stats, PCAP-NG tap) |
| `src/session/lab/uart_cross.zig` | Full-duplex virtual UART crossover with baud timing, RTS/CTS gating, and logic waveform tap |
| `src/session/lab/canfd_bus.zig` | Shared CAN-FD bus with bitwise non-destructive arbitration (11-bit/29-bit, IDE/RTR, 64B FD, loser retry) |
| `src/session/lab/ble_air.zig` | Virtual BLE 5.x air medium (advertising, scan, `CONNECT_IND`, SMP/ATT data PDUs, RSSI) |
| `src/session/lab/cluster.zig` | Synchronized multi-board lock-step timeline coordinator (`Cluster`) |
| `src/session/lab/audio_ring.zig` | Interleaved signed `i16` PCM ring buffer (SSIE/I2S + 12-bit DAC ingestion) + 16-bit WAV encoder |
| `src/interfaces/cli/cluster/` | Host CLI configuration, runner (`ra8_emulator cluster`), and Wireshark file/FIFO/TCP streaming sink |
| `src/interfaces/rpc/session/lab_handlers.zig` | Session RPC handlers `lab_logic_snapshot` (`0x01AD`) and `lab_audio_poll` (`0x01AE`) |

---

## 1. Multi-Board Cluster Workflows (`ra8_emulator cluster`)

Boot two or more synchronized RA8 boards on a single deterministic virtual timeline (`--quantum-us`, default `10` us). Each quantum gives every board `quantum_ns / 10` instructions (a nominal 100 MIPS), so the default quantum runs 1000 instructions per board.

> [!NOTE]
> **Experimental.** The boards, the shared timeline, the fabrics (`--link`), the `--pcap` taps on the Ethernet, CAN-FD, and BLE media, and the `uart:` crossover waveforms in `--vcd`/`--sr` are wired. The boards' own Ethernet, CAN-FD, BLE, and UART peripherals are **not yet attached** to those fabrics, so a firmware image does not yet send traffic through them: captures hold only what the fabrics themselves carry, and `--wav` holds no board audio (the ring is never fed). `uart:A:B` must name two different `--node`s; an unknown node is refused before any board boots.

```sh
ra8_emulator cluster \
  --node node-a=build/sensor.elf \
  --node node-b=build/gateway.elf \
  --link eth-switch \
  --link canfd \
  --link ble \
  --link uart:node-a:node-b:921600 \
  --impair latency_us=250,jitter_us=50,drop_ppm=10000,flip_ppm=25,seed=42 \
  --pcap capture.pcapng \
  --vcd waves.vcd \
  --sr waves.sr \
  --wav audio.wav \
  --duration-ms 500 \
  --quantum-us 10
```

### Supported Virtual Media (`--link`)

- **`eth-switch`**: Virtual L2 learning Ethernet switch (up to 16 ports). Learns source MACs with aging, unicasts to learned destination ports, floods broadcast/multicast/unknown-unicast frames, and taps every transmitted frame to PCAP-NG (`LINKTYPE_ETHERNET = 1`).
- **`uart:<node_a>:<node_b>[:<baud>]`**: Full-duplex UART crossover (default `115200` baud). Computes exact 8N1 10-bit character serialization duration, honors RTS/CTS flow-control gating, and records TX/RX bit waveforms into the logic recorder.
- **`canfd`**: Multi-node shared CAN-FD bus with **non-destructive bitwise arbitration**:
  - Compares 11-bit base identifier first (dominant `0` beats recessive `1`).
  - Standard frames (`IDE=0`) beat extended 29-bit frames (`IDE=1`) sharing the same 11-bit prefix; Data frames (`RTR=0`) beat Remote frames (`RTR=1`).
  - Losing nodes record an arbitration loss and automatically re-contend in the next bus slot without dropping frames.
  - Supports 0..64-byte CAN-FD payloads (`FDF`, `BRS`, `ESI`) and SocketCAN PCAP-NG tapping (`LINKTYPE_CAN_SOCKETCAN = 227`).
- **`ble`**: Virtual BLE 5.x air medium supporting advertising channels (`ADV_IND`, `ADV_NONCONN_IND`, `SCAN_REQ`, `SCAN_RSP`, `CONNECT_IND`), connected data/SMP/ATT channels (`ll_data`, `smp_pairing_req/rsp/confirm/random`, `att_pdu`), simulated path-loss RSSI, and LE Link Layer PCAP-NG tapping (`LINKTYPE_BLUETOOTH_LE_LL_WITH_PHDR = 256`).

### Programmable Link Impairment (`--impair`)

Comma-separated deterministic fault profile applied to virtual fabric delivery queues:

| Key | Description |
| --- | --- |
| `latency_ns` / `latency_us` | Base one-way propagation delay |
| `jitter_us` | Symmetric uniform jitter (`+/- jitter_us`, clamped `>= 0`) |
| `drop_ppm` | Random drop probability in parts per million (`0..1_000_000`) |
| `drop_every` | Deterministic drop every N-th submitted packet (ideal for retransmission tests) |
| `flip_ppm` | Per-bit random bit-flip probability in parts per million |
| `seed` | 64-bit PRNG seed for 100% reproducible fault schedules |

---

## 2. Live Wireshark PCAP-NG Capture

`src/session/lab/pcapng.zig` emits PCAP-NG Section Header Blocks (SHB), Interface Description Blocks (IDB with nanosecond timestamp resolution `if_tsresol = 9`), and 32-bit aligned Enhanced Packet Blocks (EPB).

### Supported Wireshark `LINKTYPE` Values

| Enum | `LINKTYPE` | Protocol |
| --- | --- | --- |
| `ethernet` | `1` | IEEE 802.3 Ethernet frames |
| `ieee802_11` | `105` | Raw IEEE 802.11 Wi-Fi frames |
| `ieee802_11_radiotap` | `127` | IEEE 802.11 Wi-Fi with Radiotap RF header |
| `bluetooth_hci_h4` | `201` | Bluetooth HCI H4 with 4-byte direction pseudo-header |
| `usb_linux_mmapped` | `220` | Linux USB memory-mapped URB capture |
| `can_socketcan` | `227` | Classic CAN (16B) & CAN-FD (72B) SocketCAN frames |
| `bluetooth_le_ll` | `256` | BLE Link Layer with 10-byte RF pseudo-header |
| `usb_2_0` | `288` | Raw USB 2.0 packet capture |

### File, Named Pipe (FIFO), and Live TCP Streaming

1. **Offline file capture**:
   ```sh
   ra8_emulator cluster --node a=a.elf --node b=b.elf --link eth-switch --pcap trace.pcapng
   wireshark trace.pcapng
   ```
2. **Live named pipe (POSIX FIFO)**:
   ```sh
   mkfifo /tmp/ra8-live.pcapng
   wireshark -k -i /tmp/ra8-live.pcapng &
   ra8_emulator cluster --node a=a.elf --node b=b.elf --link canfd --pcap /tmp/ra8-live.pcapng
   ```
3. **Live TCP stream**:
   ```sh
   nc -l 19000 | wireshark -k -i - &
   ra8_emulator cluster --node a=a.elf --node b=b.elf --link ble --pcap tcp://127.0.0.1:19000
   ```

---

## 3. Logic Analyzer, VCD & Sigrok `.sr` Workflows

`LogicRecorder` captures deduplicated monotonic nanosecond transitions across up to 64 channels covering `gpio`, `spi`, `i2c`, `uart`, `pwm`, and `glcdc` signals.

- **GTKWave (`.vcd`)**:
  ```sh
  ra8_emulator cluster --node a=a.elf --node b=b.elf --link uart:a:b --vcd capture.vcd
  gtkwave capture.vcd
  ```
- **PulseView / `sigrok-cli` (`.sr`)**:
  The exporter writes a self-contained Stored-ZIP (method 0, IEEE 802.3 CRC-32) containing `version`, `metadata`, and `logic-1-1` packed bitmask samples resampled at `--sr-rate` (default `1_000_000` Hz):
  ```sh
  ra8_emulator cluster --node a=a.elf --node b=b.elf --link uart:a:b --sr capture.sr --sr-rate 2000000
  pulseview capture.sr
  sigrok-cli -i capture.sr -P uart:rx=BOARD_A_TX:baudrate=115200
  ```

---

## 4. Audio WAV Capture & WebAudio Streaming

- **Single-board SSIE0 WAV capture** (`--audio-out path.wav --audio-rate 48000`): taps SSIE0 shifts directly with virtual-time silence padding on underruns.
- **Virtual Lab PCM Ring (`AudioRing`)**: normalizes SSIE (8/16/18/20/22/24/32-bit, left- or right-justified) and 12-bit unsigned DAC codes into signed interleaved 16-bit PCM (`ring_capacity = 16_384` samples, monotonic `total_written` sequence index).
  - CLI WAV dump: `audio_out.writePcmRingWav(&ring, "audio.wav", io)` (also wired to `cluster --wav`).
  - Live WebAudio playback: WebSocket RPC clients can poll `lab_audio_poll` (`0x01AE`) and feeds `Int16Array` PCM frames into an `AudioWorklet` jitter buffer.

---

## 5. Session RPC Wire Schemas (`0x01AD` & `0x01AE`)

Both opcodes are registered in `src/interfaces/rpc/session/server.zig` and permitted for read-only Observers (see [RPC_AND_SERVE.md](RPC_AND_SERVE.md)). All multi-byte integers are **little-endian**; byte slices (`[]const u8`) are encoded as `u32` byte-length followed by raw bytes (`ra8_rpc_wire`).

### `lab_logic_snapshot` — Opcode `0x01AD`

**Request (`LogicSnapshotArgs`, 21 bytes):**

| Offset | Field | Type | Description |
| --- | --- | --- | --- |
| `0` | `since_ns` | `u64` LE | Inclusive lower virtual timestamp bound (`0` = start) |
| `8` | `until_ns` | `u64` LE | Inclusive upper virtual timestamp bound (`0` = unbounded) |
| `16` | `max_events` | `u32` LE | Maximum transitions to return (`0` = default `4096`) |
| `20` | `format` | `u8` enum | `0` = `json`, `1` = `vcd` |

**Reply (`LogicSnapshotReply`):**

| Field | Type | Description |
| --- | --- | --- |
| `format` | `u8` enum | `0` = `json`, `1` = `vcd` |
| `now_ns` | `u64` LE | Latest recorded virtual timestamp in nanoseconds |
| `total_events` | `u64` LE | Total transitions recorded by the session |
| `returned_events` | `u32` LE | Number of transitions included in `data` |
| `truncated` | `u8` | `1` if more transitions exist beyond `max_events`, else `0` |
| `data` | `[]const u8` (`u32` len + bytes) | UTF-8 JSON (`schema_version = 1`) or IEEE 1364 VCD text |

JSON payload format when `format = 0`:
```json
{
  "schema_version": 1,
  "now_ns": 200,
  "total_events": 2,
  "channels": [
    {"id": 0, "name": "SPI0_SCK", "kind": "spi", "width": 1, "initial": 0}
  ],
  "transitions": [[100, 0, 1], [200, 0, 0]],
  "truncated": false
}
```
Each transition tuple is `[timestamp_ns, channel_id, value]`.

### `lab_audio_poll` — Opcode `0x01AE`

**Request (`AudioPollArgs`, 12 bytes):**

| Offset | Field | Type | Description |
| --- | --- | --- | --- |
| `0` | `since_seq` | `u64` LE | Monotonic sample cursor (`0` on first call; pass previous `next_seq` thereafter) |
| `8` | `max_samples` | `u32` LE | Max `i16` samples to return (`0` = default `4096`) |

**Reply (`AudioPollReply`):**

| Field | Type | Description |
| --- | --- | --- |
| `sample_rate` | `u32` LE | Sample rate in Hz (e.g. `48000`) |
| `channels` | `u8` | Interleaved channel count (e.g. `1` or `2`) |
| `bits_per_sample` | `u8` | Always `16` (signed `i16` little-endian PCM) |
| `next_seq` | `u64` LE | Next monotonic sample cursor for subsequent polls |
| `dropped_samples` | `u64` LE | Samples overwritten before `since_seq` due to ring overrun |
| `pcm_le16` | `[]const u8` (`u32` len + bytes) | Interleaved signed 16-bit little-endian PCM bytes (`2 * sample_count` bytes) |
