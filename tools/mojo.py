"""Mojo V3 USB tool: program the FPGA through the on-board AVR, and talk to it.

    py tools/mojo.py load build/link/link_top.bin        # RAM (volatile, default)
    py tools/mojo.py load file.bin --flash [--verify]    # write SPI flash (persists)
    py tools/mojo.py mon                                 # print link_top frames
    py tools/mojo.py send 0x2A                           # send bytes to the FPGA

Loader protocol (embmicro mojo-loader / mojo-arduino):
  5 DTR falling edges within 250 ms -> AVR enters loader mode
  'R' (RAM) / 'F' (flash) / 'V' (flash+verify) -> AVR acks 'R'
  4-byte little-endian length                   -> 'O'
  raw .bin bytes                                -> 'D'
  verify: 'S' -> 0xAA, u32 (len+5), then the data
  flash: 'L' -> load the FPGA from flash -> 'D'
"""
import argparse
import struct
import sys
import time

import serial
from serial.tools import list_ports

MOJO_VID = 0x29DD


def find_port(name=None):
    if name:
        return name
    for p in list_ports.comports():
        if p.vid == MOJO_VID:
            return p.device
    sys.exit("no Mojo found (USB VID 29DD)")


def open_port(name=None, timeout=0.5):
    ser = serial.Serial(find_port(name), 115200, timeout=timeout)  # CDC: baud is nominal
    if hasattr(ser, "set_buffer_size"):
        ser.set_buffer_size(rx_size=1 << 20, tx_size=1 << 16)   # Windows driver buffer
    return ser


def expect(ser, want, timeout, what):
    ser.timeout = timeout
    got = ser.read(1)
    if got != want:
        sys.exit(f"{what}: expected {want!r}, got {got!r}")


def enter_loader(ser):
    ser.dtr = False
    time.sleep(0.005)
    for _ in range(5):
        ser.dtr = False
        time.sleep(0.005)
        ser.dtr = True
        time.sleep(0.005)
    time.sleep(0.05)
    ser.reset_input_buffer()


def load(path, port=None, flash=False, verify=False):
    data = open(path, "rb").read()
    if path.lower().endswith(".bit"):
        sys.exit("give the .bin (bitgen -g Binary:Yes), not the .bit")
    with open_port(port) as ser:
        cmd = b"V" if verify else (b"F" if flash else b"R")
        # A running design may still be streaming: stale bytes can arrive after the
        # reset sequence, so skip anything that isn't the ack, and retry the entry.
        for attempt in range(5):
            enter_loader(ser)
            # entering the loader holds the FPGA in reset, so its stream stops: drain
            # whatever is still in flight until the line has been quiet for 150 ms
            ser.timeout = 0.15
            t_end = time.time() + 2.0
            while time.time() < t_end and ser.read(4096):
                pass
            ser.reset_input_buffer()
            ser.write(cmd)
            ser.timeout = 2.0
            ok = ser.read(1) == b"R"      # the ack must be the very first byte
            if ok:
                break
            print(f"loader entry attempt {attempt + 1} failed, retrying")
        else:
            sys.exit("mode ack: AVR did not enter loader mode")
        ser.write(struct.pack("<I", len(data)))
        expect(ser, b"O", 10.0, "size ack")
        t0 = time.time()
        step = max(1, len(data) // 50)
        for i in range(0, len(data), step):
            ser.write(data[i:i + step])
            print(f"\r{'flash' if (flash or verify) else 'ram'}: {min(i + step, len(data)) * 100 // len(data):3d}%", end="", flush=True)
        expect(ser, b"D", 5.0, "done ack")
        print(f"  {len(data)} bytes in {time.time() - t0:.2f}s")
        if verify:
            ser.write(b"S")
            expect(ser, b"\xAA", 2.0, "verify header")
            ser.timeout = 2.0
            (size,) = struct.unpack("<I", ser.read(4))
            if size != len(data) + 5:
                sys.exit(f"verify: flash size {size} != {len(data) + 5}")
            back = b""
            while len(back) < len(data):
                chunk = ser.read(len(data) - len(back))
                if not chunk:
                    sys.exit(f"verify: timeout at {len(back)}")
                back += chunk
            if back != data:
                bad = next(i for i in range(len(data)) if back[i] != data[i])
                sys.exit(f"verify: mismatch at byte {bad}")
            print("verify ok")
        if flash or verify:
            ser.write(b"L")
            expect(ser, b"D", 5.0, "load-from-flash ack")
        print("loaded")


BAD_FRAMES = 0


def frames(ser):
    """Yield (type, payload) from the stream: A5 5A | type | len | payload | sum(type..payload)."""
    # Read big chunks with a short timeout: if the PC falls behind, the Mojo drops
    # data rather than back-pressuring (measured: ~13.6 KB/s is the link ceiling).
    global BAD_FRAMES
    ser.timeout = 0.02
    buf = bytearray()
    while True:
        buf += ser.read(65536)
        while True:
            i = buf.find(b"\xA5\x5A")
            if i < 0:
                del buf[:-1]
                break
            del buf[:i]
            if len(buf) < 4:
                break
            n = 5 + buf[3]
            if len(buf) < n:
                break
            fr = bytes(buf[:n])
            if sum(fr[2:n - 1]) & 0xFF == fr[n - 1]:
                yield fr[2], fr[4:n - 1]
                del buf[:n]
            else:
                BAD_FRAMES += 1
                del buf[:2]


def mon(port=None, count=0, quiet=False):
    with open_port(port, timeout=0.2) as ser:
        ser.reset_input_buffer()
        n, gaps, last_seq, t0 = 0, 0, None, None
        for typ, p in frames(ser):
            if typ != 0 or len(p) != 11:
                continue
            seq, last_rx, rx_cnt, flags, busy, edges, hi = struct.unpack("<IBHBBBB", p)
            if last_seq is not None and seq != last_seq + 1:
                gaps += seq - last_seq - 1
            last_seq = seq
            t0 = t0 or time.time()
            n += 1
            done = count and n >= count
            if not quiet or done:
                rate = (n - 1) / max(1e-3, time.time() - t0)
                print(f"seq={seq:8d} last_rx=0x{last_rx:02X} rx_cnt={rx_cnt:5d} flags={flags:03b} "
                      f"busy_seen={busy:3d} busy_edges/10ms={edges:3d} busy_hi={hi * 100 // 244:3d}% "
                      f"rate={rate:6.1f}/s lost={gaps} bad={BAD_FRAMES}")
            if done:
                return


def send(values, port=None):
    with open_port(port) as ser:
        ser.write(bytes(values))
        ser.flush()


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port")
    sub = ap.add_subparsers(dest="cmd", required=True)
    a = sub.add_parser("load"); a.add_argument("bin"); a.add_argument("--flash", action="store_true"); a.add_argument("--verify", action="store_true")
    a = sub.add_parser("mon"); a.add_argument("-n", type=int, default=0); a.add_argument("-q", action="store_true")
    a = sub.add_parser("send"); a.add_argument("bytes", nargs="+")
    a = ap.parse_args()
    if a.cmd == "load":
        load(a.bin, a.port, a.flash, a.verify)
    elif a.cmd == "mon":
        mon(a.port, a.n, a.q)
    elif a.cmd == "send":
        send([int(v, 0) for v in a.bytes], a.port)


if __name__ == "__main__":
    main()
