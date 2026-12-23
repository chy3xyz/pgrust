#!/usr/bin/env python3
"""Userspace NBD server with a volatile write cache and crash injection.

Used by scripts/ops/powerloss_nbd_drill.sh to model a block device whose
volatile write cache acknowledges writes before they are durable.  The server
advertises NBD_FLAG_SEND_FLUSH and NBD_FLAG_SEND_FUA:

- Writes are acknowledged immediately after being appended to an in-memory
  pending list; the backing file is NOT updated until the client sends a
  flush, a FUA write, or a clean shutdown.
- FLUSH persists every pending write in arrival order and fsyncs the backing
  file before replying.
- A FUA write persists pending writes (stronger than strictly required) and
  fsyncs before replying.
- Reads overlay pending writes on the backing file.
- SIGUSR2 simulates a power cut at the block-device cache boundary.  The
  server stops accepting work, materializes the configured crash mode into
  the backing file, fsyncs it, writes a JSON stats file, closes the NBD
  connection, and exits:
    * drop:    discard every pending (unflushed) write;
    * reorder: write pending entries in reverse arrival order (deterministic
               reordering of unflushed writes);
    * tear:    write pending entries in reverse order, except the newest
               pending entry loses the tail of its last 4 KiB page
               (3072 of the page's 4096 bytes are dropped).
- SIGUSR1 or a client disconnect is a clean stop that persists pending writes
  before exit.

This is a userspace block-device volatile-cache model, not a physical disk,
VM reset, or host power cut.  It does create real block-layer fault states
(missing unflushed writes, partial/torn 4 KiB pages, reordered pending
writes) on a real kernel NBD block device mounted with ext4 and used by
pgrust.  The backing file is a normal host file: the simulated power cut does
not test host filesystem or physical storage durability.
"""

import argparse
import json
import os
import select
import signal
import socket
import struct
import sys
import threading

NBD_REQUEST_MAGIC = 0x25609513
NBD_REPLY_MAGIC = 0x67446698
NBD_OPT_MAGIC = 0x49484156454F5054
NBD_REQ_MAGIC = 0x4E42444D41474943

NBD_CMD_READ = 0
NBD_CMD_WRITE = 1
NBD_CMD_DISC = 2
NBD_CMD_FLUSH = 3
NBD_CMD_TRIM = 4
NBD_CMD_WRITE_ZEROES = 6

NBD_FLAG_FIXED_NEWSTYLE = 1
NBD_FLAG_NO_ZEROES = 2
NBD_FLAG_C_NO_ZEROES = 2
NBD_FLAG_HAS_FLAGS = 1
NBD_FLAG_SEND_FLUSH = 4
NBD_FLAG_SEND_FUA = 8

NBD_OPT_EXPORT_NAME = 1
NBD_OPT_ABORT = 2
NBD_OPT_INFO = 6
NBD_OPT_GO = 7
NBD_REP_ACK = 1
NBD_REP_INFO = 3
NBD_REP_ERR_UNSUP = 0x80000001
NBD_INFO_EXPORT = 0
NBD_INFO_BLOCK_SIZE = 3
NBD_CMD_FLAG_FUA = 1


def recvall(conn, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            raise EOFError("connection closed during read")
        buf += chunk
    return bytes(buf)


class Store:
    def __init__(self, backing, size, crash_mode, status_path):
        self.size = size
        self.crash_mode = crash_mode
        self.status_path = status_path
        self.fd = os.open(backing, os.O_RDWR)
        self.lock = threading.Lock()
        self.order = []  # list of (seq, offset, bytes), newest last
        self.seq = 0
        self.stats = {
            "reads": 0,
            "read_bytes": 0,
            "writes": 0,
            "write_bytes": 0,
            "flush": 0,
            "flush_while_pending": 0,
            "fua": 0,
            "trim": 0,
            "write_zeroes": 0,
            "max_pending_bytes": 0,
            "pending_at_crash": 0,
            "pending_bytes_at_crash": 0,
            "dropped_bytes_on_crash": 0,
            "persisted_bytes_on_crash": 0,
            "reordered_writes_on_crash": 0,
            "torn_writes": 0,
            "torn_bytes": 0,
            "persisted_bytes_on_disconnect": 0,
            "zero_reads": 0,
            "errors": [],
            "crash_mode": crash_mode,
            "handshake": "none",
        }

    def close(self):
        try:
            os.close(self.fd)
        except OSError:
            pass

    def pending_bytes_locked(self):
        return sum(len(data) for _, _, data in self.order)

    def write_status(self):
        if not self.status_path:
            return
        try:
            with self.lock:
                line = "%d %d %d %d %d %d %d\n" % (
                    self.pending_bytes_locked(),
                    len(self.order),
                    self.stats["writes"],
                    self.stats["reads"],
                    self.stats["flush"],
                    self.stats["fua"],
                    self.stats["read_bytes"],
                )
            fd = os.open(self.status_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
            try:
                os.write(fd, line.encode())
            finally:
                os.close(fd)
        except OSError:
            pass

    def _read_backing(self, off, n):
        if off >= self.size:
            return b"\0" * n
        return os.pread(self.fd, n, off)

    def read(self, off, n):
        with self.lock:
            self.stats["reads"] += 1
            self.stats["read_bytes"] += n
            out = bytearray(self._read_backing(off, n))
            for _, woff, data in self.order:
                lo = max(off, woff)
                hi = min(off + n, woff + len(data))
                if lo < hi:
                    out[lo - off:hi - off] = data[lo - woff:hi - woff]
            if not any(out):
                self.stats["zero_reads"] += 1
            return bytes(out)

    def _pwrite(self, off, data, tag):
        try:
            os.pwrite(self.fd, data, off)
        except OSError as exc:
            self.stats["errors"].append("%s pwrite: %s" % (tag, exc))
            raise

    def _persist_all_order_locked(self):
        while self.order:
            _, off, data = self.order.pop(0)
            self._pwrite(off, data, "flush")
        os.fsync(self.fd)

    def write(self, off, data, fua):
        with self.lock:
            self.stats["writes"] += 1
            self.stats["write_bytes"] += len(data)
            if fua:
                self.stats["fua"] += 1
            if off + len(data) > self.size:
                self.stats["errors"].append("write beyond end")
                return 28  # EINVAL
            self.seq += 1
            self.order.append((self.seq, off, bytes(data)))
            pending = self.pending_bytes_locked()
            if pending > self.stats["max_pending_bytes"]:
                self.stats["max_pending_bytes"] = pending
            if fua:
                self._persist_all_order_locked()
            return 0

    def write_zeroes(self, off, n, fua):
        with self.lock:
            self.stats["write_zeroes"] += 1
            if fua:
                self.stats["fua"] += 1
            if off + n > self.size:
                self.stats["errors"].append("write_zeroes beyond end")
                return 28
            self.seq += 1
            self.order.append((self.seq, off, b"\0" * n))
            pending = self.pending_bytes_locked()
            if pending > self.stats["max_pending_bytes"]:
                self.stats["max_pending_bytes"] = pending
            if fua:
                self._persist_all_order_locked()
            return 0

    def flush(self):
        with self.lock:
            self.stats["flush"] += 1
            if self.order:
                self.stats["flush_while_pending"] += 1
            self._persist_all_order_locked()
            return 0

    def trim(self, off, n):
        with self.lock:
            self.stats["trim"] += 1
            return 0

    def apply_crash(self):
        with self.lock:
            pending = list(self.order)
            self.stats["pending_at_crash"] = len(pending)
            self.stats["pending_bytes_at_crash"] = sum(len(d) for _, _, d in pending)
            mode = self.crash_mode
            if mode == "drop":
                for _, _, data in pending:
                    self.stats["dropped_bytes_on_crash"] += len(data)
                self.order = []
            elif mode == "reorder":
                for _, off, data in reversed(pending):
                    self._pwrite(off, data, "reorder")
                    self.stats["persisted_bytes_on_crash"] += len(data)
                self.stats["reordered_writes_on_crash"] = max(0, len(pending) - 1)
                self.order = []
            elif mode == "tear":
                # Reverse order for all non-target entries; tear the newest
                # pending write: its last 4 KiB page is partially persisted
                # (first 1024 bytes of that page kept, remaining 3072 dropped).
                self.stats["reordered_writes_on_crash"] = max(0, len(pending) - 1)
                if pending:
                    target = pending[-1]
                    others = pending[:-1]
                else:
                    target = None
                    others = []
                for _, off, data in reversed(others):
                    self._pwrite(off, data, "tear-reorder")
                    self.stats["persisted_bytes_on_crash"] += len(data)
                if target is not None:
                    _, off, data = target
                    if len(data) >= 4096:
                        keep = len(data) - 4096 + 512
                        self._pwrite(off, data[:keep], "tear-full")
                        self._pwrite(off + keep, data[keep:keep + 512], "tear-page")
                        persisted = keep + 512
                    else:
                        keep = max(1, len(data) // 2)
                        self._pwrite(off, data[:keep], "tear-partial")
                        persisted = keep
                    dropped = len(data) - persisted
                    self.stats["persisted_bytes_on_crash"] += persisted
                    self.stats["dropped_bytes_on_crash"] += dropped
                    self.stats["torn_writes"] = 1
                    self.stats["torn_bytes"] += dropped
                self.order = []
            else:
                raise ValueError("unknown crash mode: %s" % mode)
            os.fsync(self.fd)

    def persist_on_disconnect(self):
        with self.lock:
            before = self.pending_bytes_locked()
            self._persist_all_order_locked()
            self.stats["persisted_bytes_on_disconnect"] += before

    def dump_stats(self, path, extra=None):
        with self.lock:
            data = dict(self.stats)
            data["pending_now"] = len(self.order)
            data["pending_bytes_now"] = self.pending_bytes_locked()
            if extra:
                data.update(extra)
        tmp = path + ".tmp"
        with open(tmp, "w") as fh:
            json.dump(data, fh, indent=2, sort_keys=True)
            fh.write("\n")
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)


def send_reply(conn, handle, err, data=b""):
    conn.sendall(struct.pack(">IIQ", NBD_REPLY_MAGIC, err, handle) + data)


def send_opt_reply(conn, opt, rtype, data=b""):
    conn.sendall(
        struct.pack(">QII", 0x3E889045565A9, opt, rtype)
        + struct.pack(">I", len(data))
        + data
    )


def handshake(conn, size, flags):
    conn.sendall(
        struct.pack(
            ">QQH",
            NBD_REQ_MAGIC,
            NBD_OPT_MAGIC,
            NBD_FLAG_FIXED_NEWSTYLE,
        )
    )
    cflags = struct.unpack(">I", recvall(conn, 4))[0]
    no_zeroes = bool(cflags & NBD_FLAG_C_NO_ZEROES)
    while True:
        magic = struct.unpack(">Q", recvall(conn, 8))[0]
        if magic != NBD_OPT_MAGIC:
            raise ValueError("bad NBD option magic 0x%x" % magic)
        opt, length = struct.unpack(">II", recvall(conn, 8))
        data = recvall(conn, length) if length else b""
        if opt == NBD_OPT_EXPORT_NAME:
            conn.sendall(
                struct.pack(">QH", size, flags)
                + (b"" if no_zeroes else b"\0" * 124)
            )
            return "export_name"
        if opt == NBD_OPT_ABORT:
            send_opt_reply(conn, opt, NBD_REP_ACK)
            raise EOFError("client sent NBD_OPT_ABORT")
        if opt in (NBD_OPT_GO, NBD_OPT_INFO):
            send_opt_reply(
                conn,
                opt,
                NBD_REP_INFO,
                struct.pack(">H", NBD_INFO_EXPORT) + struct.pack(">QH", size, flags),
            )
            send_opt_reply(
                conn,
                opt,
                NBD_REP_INFO,
                struct.pack(">HIII", NBD_INFO_BLOCK_SIZE, 1, 4096, 32 * 1024 * 1024),
            )
            send_opt_reply(conn, opt, NBD_REP_ACK)
            if opt == NBD_OPT_GO:
                return "go"
            continue
        send_opt_reply(conn, opt, NBD_REP_ERR_UNSUP)
        # Ignore unsupported non-fatal options (nbd-client may probe them).


def serve(args):
    store = Store(args.backing, args.size, args.crash_mode, args.status_file)
    stop = {"clean": False, "crash": False}

    def on_clean(_signum, _frame):
        stop["clean"] = True

    def on_crash(_signum, _frame):
        stop["crash"] = True

    signal.signal(signal.SIGUSR1, on_clean)
    signal.signal(signal.SIGUSR2, on_crash)

    listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    listener.bind((args.listen, args.port))
    actual_port = listener.getsockname()[1]
    listener.listen(4)
    listener.settimeout(0.05)
    with open(args.ready_file, "w") as fh:
        fh.write("ready %s %d %d\n" % (args.listen, actual_port, args.size))
        fh.flush()
        os.fsync(fh.fileno())

    conn = None
    exit_reason = "signal"
    try:
        while conn is None:
            if stop["crash"] or stop["clean"]:
                exit_reason = "crash" if stop["crash"] else "clean"
                break
            try:
                conn, _ = listener.accept()
            except socket.timeout:
                continue
        if conn is not None:
            conn.settimeout(0.05)
            flags = NBD_FLAG_HAS_FLAGS | NBD_FLAG_SEND_FLUSH | NBD_FLAG_SEND_FUA
            store.stats["handshake"] = handshake(conn, args.size, flags)
            while True:
                if stop["crash"]:
                    exit_reason = "crash"
                    break
                if stop["clean"]:
                    exit_reason = "clean"
                    break
                ready, _, _ = select.select([conn], [], [], 0.05)
                if stop["crash"]:
                    exit_reason = "crash"
                    break
                if stop["clean"]:
                    exit_reason = "clean"
                    break
                if not ready:
                    continue
                try:
                    hdr = recvall(conn, 28)
                except socket.timeout:
                    continue
                except (EOFError, ConnectionResetError, BrokenPipeError):
                    exit_reason = "disconnect"
                    break
                magic, reqflags, rtype, handle, off, length = struct.unpack(
                    ">IHHQQI", hdr
                )
                if magic != NBD_REQUEST_MAGIC:
                    raise ValueError("bad NBD request magic 0x%x" % magic)
                if stop["crash"]:
                    exit_reason = "crash"
                    break
                if rtype == NBD_CMD_READ:
                    if length > 64 * 1024 * 1024:
                        send_reply(conn, handle, 27)
                        continue
                    send_reply(conn, handle, 0, store.read(off, length))
                elif rtype == NBD_CMD_WRITE:
                    data = recvall(conn, length)
                    err = store.write(off, data, bool(reqflags & NBD_CMD_FLAG_FUA))
                    send_reply(conn, handle, err)
                elif rtype == NBD_CMD_FLUSH:
                    send_reply(conn, handle, store.flush())
                elif rtype == NBD_CMD_TRIM:
                    send_reply(conn, handle, store.trim(off, length))
                elif rtype == NBD_CMD_WRITE_ZEROES:
                    err = store.write_zeroes(
                        off, length, bool(reqflags & NBD_CMD_FLAG_FUA)
                    )
                    send_reply(conn, handle, err)
                elif rtype == NBD_CMD_DISC:
                    exit_reason = "disconnect"
                    break
                else:
                    store.stats["errors"].append("unknown cmd %d" % rtype)
                    send_reply(conn, handle, 22)
                store.write_status()
            if exit_reason == "crash":
                store.apply_crash()
            else:
                store.persist_on_disconnect()
            try:
                conn.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            conn.close()
        elif stop["crash"]:
            store.apply_crash()
    except Exception as exc:  # noqa: BLE001 - record protocol/serving failure
        store.stats["errors"].append("server exception: %s" % exc)
        exit_reason = "error"
        raise
    finally:
        listener.close()
        store.dump_stats(args.stats_file, {"exit_reason": exit_reason})
        store.close()
    return 0


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--backing", required=True)
    ap.add_argument("--size", type=int, required=True)
    ap.add_argument("--listen", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=0, help="0 selects an ephemeral port")
    ap.add_argument("--crash-mode", choices=["drop", "reorder", "tear"], required=True)
    ap.add_argument("--ready-file", required=True)
    ap.add_argument("--stats-file", required=True)
    ap.add_argument("--status-file", default=None)
    args = ap.parse_args()
    if args.size <= 0 or args.size % 512 != 0:
        ap.error("--size must be a positive multiple of 512")
    sys.exit(serve(args))


if __name__ == "__main__":
    main()
