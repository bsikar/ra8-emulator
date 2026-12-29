# SPDX-License-Identifier: MIT
# Copyright (c) 2026 Brighton Sikarskie
"""Minimal stdlib RPC framing client and serve-process harness for smoke tests."""
import hashlib
import queue
import signal
import socket
import struct
import subprocess
import threading
import time

KIND_HELLO = 1
KIND_REQUEST = 2
KIND_RESPONSE = 3
KIND_EVENT = 4
KIND_FAULT = 5
MAX_FRAME_PAYLOAD = 1_048_586

METHODS = {}
CODES = {
    "unknown_method": 1,
    "bad_args": 2,
    "failed": 3,
    "version_mismatch": 4,
    "bad_magic": 5,
    "not_ready": 6,
    "refused": 0x0100,
    "no_core": 0x0101,
    "too_long": 0x0102,
    "history": 0x0103,
    "no_session": 0x0104,
    "err_read_only": 0x0105,
    "err_forbidden": 0x0106,
    "err_lease_required": 0x0107,
    "err_quota_exceeded": 0x0108,
    "err_epoch_mismatch": 0x0109,
}


def blob(value):
    if isinstance(value, str):
        value = value.encode("utf8")
    return struct.pack("<I", len(value)) + value


def take_blob(data, offset=0):
    assert offset + 4 <= len(data), "truncated blob length"
    size, = struct.unpack_from("<I", data, offset)
    end = offset + 4 + size
    assert end <= len(data), "truncated blob body"
    return data[offset + 4:end], end


class Client:
    def close(self):
        self.socket.close()

    def send(self, kind, payload, fragmented=False):
        packet = struct.pack("<IH", len(payload), kind) + payload
        self.trace(dict(direction="client", kind=kind, bytes=len(packet),
                        sha256=hashlib.sha256(packet).hexdigest(), preview_hex=packet[:96].hex()))
        if fragmented:
            for offset in range(0, len(packet), 7):
                self.socket.sendall(packet[offset:offset + 7])
        else:
            self.socket.sendall(packet)

    def frame(self, timeout=3):
        deadline = min(self.deadline, time.monotonic() + timeout)
        while True:
            if len(self.buffer) >= 6:
                length, kind = struct.unpack_from("<IH", self.buffer)
                assert length <= MAX_FRAME_PAYLOAD, "server sent oversized frame"
                if len(self.buffer) >= 6 + length:
                    packet = bytes(self.buffer[:6 + length])
                    del self.buffer[:6 + length]
                    self.trace(dict(direction="server", kind=kind, bytes=len(packet),
                                    sha256=hashlib.sha256(packet).hexdigest(), preview_hex=packet[:96].hex()))
                    return kind, packet[6:]
            left = deadline - time.monotonic()
            if left <= 0:
                raise TimeoutError("RPC frame deadline")
            self.socket.settimeout(left)
            try:
                chunk = self.socket.recv(65536)
            except socket.timeout as error:
                raise TimeoutError("RPC frame deadline") from error
            if not chunk:
                raise EOFError("RPC peer closed")
            self.buffer.extend(chunk)

    def call(self, method, args, error=None, fragmented=False):
        self.next_id += 1
        request_id = self.next_id
        self.send(2, struct.pack("<IH", request_id, METHODS[method]) + blob(args), fragmented)
        while True:
            kind, payload = self.frame()
            if kind == KIND_EVENT:
                self.events.append(payload)
                continue
            if kind == KIND_FAULT:
                assert len(payload) == 4, "fault frame shape"
                code, version = struct.unpack("<HH", payload)
                self.trace(dict(type="fault", method=method, id=request_id, code=code, version=version))
                if error is not None and code == CODES.get(error, error):
                    return None
                raise RuntimeError(f"RPC fault on {method}: code={code} version={version}")
            assert kind == KIND_RESPONSE and len(payload) >= 5, "expected RPC response"
            received_id, tag = struct.unpack_from("<IB", payload)
            assert received_id == request_id, "response correlation"
            if tag == 1:
                assert len(payload) == 7, "error response shape"
                code, = struct.unpack_from("<H", payload, 5)
                self.trace(dict(type="response", method=method, id=request_id, code=code))
                assert error is not None and code == CODES.get(error, error), (method, error, code)
                return None
            assert tag == 0 and error is None, (method, "expected refusal", error)
            result, end = take_blob(payload, 5)
            assert end == len(payload), "response trailing bytes"
            self.trace(dict(type="response", method=method, id=request_id, code=0, body_bytes=len(result)))
            return result


class Server:
    def __init__(self, emulator, fixture, _unused, output, trace, deadline, sanitize, options=()):
        command = [str(emulator), "serve", *map(str, options),
                   "--history", "off", "--listen", "tcp::0", str(fixture)]
        flags = subprocess.CREATE_NEW_PROCESS_GROUP if hasattr(subprocess, "CREATE_NEW_PROCESS_GROUP") else 0
        self.process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                        stderr=subprocess.STDOUT, text=True, encoding="utf8",
                                        errors="replace", creationflags=flags)
        self.output, self.trace, self.lines, self.sanitize = output, trace, [], sanitize
        self.queue = queue.Queue(maxsize=128)
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()
        trace(dict(type="server_start", command=command, pid=self.process.pid))
        try:
            ready = min(deadline, time.monotonic() + 15)
            while time.monotonic() < ready:
                if self.process.poll() is not None:
                    raise RuntimeError("server exited before publishing listener")
                try:
                    line = self.queue.get(timeout=0.1)
                except queue.Empty:
                    continue
                if line.startswith("serve: listening on tcp:"):
                    self.port = int(line.rsplit(":", 1)[1])
                    return
            raise TimeoutError("RPC listener startup deadline")
        except Exception:
            self.close()
            raise

    def _read(self):
        captured = 0
        for line in iter(lambda: self.process.stdout.readline(4096), ""):
            if captured < 1024 * 1024:
                bounded = line[:1024 * 1024 - captured]
                self.lines.append(bounded)
                captured += len(bounded)
            try:
                self.queue.put_nowait(line[:4096])
            except queue.Full:
                pass

    def close(self):
        if hasattr(self, "cleanup"):
            return self.cleanup
        method = "already_exited"
        if self.process.poll() is None:
            try:
                event = signal.CTRL_BREAK_EVENT if hasattr(signal, "CTRL_BREAK_EVENT") else signal.SIGTERM
                self.process.send_signal(event)
                method = "graceful_signal"
                self.process.wait(timeout=5)
            except (OSError, subprocess.TimeoutExpired) as error:
                method = "owned_terminate_after_" + type(error).__name__
                try:
                    self.process.terminate()
                    self.process.wait(timeout=5)
                except (OSError, subprocess.TimeoutExpired):
                    method = "owned_kill_after_termination_failure"
                    self.process.kill()
                    self.process.wait(timeout=5)
        self.reader.join(timeout=1)
        self.process.stdout.close()
        self.output.write_text(self.sanitize("".join(self.lines)), encoding="utf8")
        result = dict(method=method, exit_code=self.process.returncode,
                      owned_child_reaped=self.process.poll() is not None)
        self.trace(dict(type="server_cleanup", **result))
        self.cleanup = result
        return result
