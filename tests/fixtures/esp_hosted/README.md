# ESP-Hosted bench capture fixtures

`scan.bin` (233600 bytes, 73 SPI transactions of 1600-byte TX + 1600-byte RX,
sha256 `dcc911a7c518fa0e02fb0eb5175485f1be18f938ed7d58f5a4b32d985b8a795f`) is a
real hardware capture of one ESP32-C6 Wi-Fi scan exchange on the EK-RA8D2
bench (RA8EMU-599 / RA8FW-609).

## Bench setup

- **Host MCU**: EK-RA8D2 (`R7KA8D2KFLCAC`) running `c6_wifi_link` from
  `ra8-firmware` commit `283313a3f` built with `-DC6_WIFI_CAPTURE=ON` and a
  single-AP scan filter (`ssid = "ra8-c6-bench"`, `channel = 6`) so only the
  bench Soft-AP record appears in the capture (zero neighbor SSIDs).
- **Co-processor (C6-A)**: ESP32-C6 on Pmod1/J26 running esp-hosted v2.12.11
  (station MAC `ac:eb:e6:0c:4e:cc`).
- **Bench Soft-AP (C6-B)**: Standalone ESP32-C6 running ESP-IDF v5.5.4
  `wifi_softAP` with fixed SSID `"ra8-c6-bench"`, channel `6`, open auth
  (`authmode = 0`), Soft-AP BSSID `20:6e:f1:11:4b:4d`, observed RSSI `-25 dBm`.
- **Packing**: Captured over the EK-RA8D2 J-Link VCOM console as `c6cap` lines
  and packed with `libs/ra8_c6link/scripts/c6cap_to_bin.py --first 39 --last 111`.

## Non-filler frames in `scan.bin`

| Txn | Dir | Header seq | Endpoint | RPC id | Meaning |
|-----|-----|------------|----------|--------|---------|
| 0 | TX | 0 | `RPCRsp` | 286 | `Req_WifiScanStart` (uid 6) |
| 2 | RX | 11 | `RPCRsp` | 542 | `Resp_WifiScanStart` (uid 6, resp 0) |
| 11 | RX | 12 | `RPCEvt` | 774 | `Event_StaScanDone` (number 1, scan_id 128) |
| 67 | TX | 0 | `RPCRsp` | 288 | `Req_WifiScanGetApNum` (uid 7) |
| 69 | RX | 13 | `RPCRsp` | 544 | `Resp_WifiScanGetApNum` (uid 7, number 1) |
| 70 | TX | 0 | `RPCRsp` | 289 | `Req_WifiScanGetApRecords` (uid 8, number 1) |
| 72 | RX | 14 | `RPCRsp` | 545 | `Resp_WifiScanGetApRecords` (uid 8, 1 AP: `ra8-c6-bench`) |
