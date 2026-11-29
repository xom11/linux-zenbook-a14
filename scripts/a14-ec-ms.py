#!/usr/bin/env python3
"""Notify the ASUS Zenbook A14 embedded controller of Modern Standby around sleep.

Protocol as in the ACPI DSDT (\\_SB.I2C6.ECRB/ECWB/ECCW/ECCR and \\_SB.PEP0._DSM):
talks directly to I2C address 0x5b on b94000.i2c without needing an extra
kernel driver. Without this notification, opening the lid while in deep sleep
never triggers the EC interrupt on GPIO 66 (PDC pin 142) to break CX collapse.

Usage:
  a14-ec-ms.py enter   # run before sleep.target
  a14-ec-ms.py exit    # run after sleep.target
"""
import ctypes
import fcntl
import glob
import os
import sys
import time

ADDR = 0x5B
I2C_RDWR = 0x0707
I2C_M_RD = 0x0001
OP_ADDR, OP_DATA = 0x10, 0x11


class Msg(ctypes.Structure):
    _fields_ = [
        ("addr", ctypes.c_uint16),
        ("flags", ctypes.c_uint16),
        ("len", ctypes.c_uint16),
        ("buf", ctypes.POINTER(ctypes.c_uint8)),
    ]


class Rdwr(ctypes.Structure):
    _fields_ = [
        ("msgs", ctypes.POINTER(Msg)),
        ("nmsgs", ctypes.c_uint32),
    ]


def open_bus():
    for d in glob.glob("/sys/bus/i2c/devices/i2c-*"):
        if "b94000.i2c" in os.path.realpath(d):
            return os.open("/dev/" + os.path.basename(d), os.O_RDWR)
    raise SystemExit("a14-ec-ms: b94000.i2c not found")


def main():
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd not in ("enter", "exit"):
        raise SystemExit(f"usage: {sys.argv[0]} enter|exit")

    fd = open_bus()

    def xfer(*parts):
        bufs, msgs = [], (Msg * len(parts))()
        for i, p in enumerate(parts):
            n = p if isinstance(p, int) else len(p)
            buf = (ctypes.c_uint8 * n)(*([] if isinstance(p, int) else p))
            bufs.append(buf)
            msgs[i] = Msg(
                ADDR,
                I2C_M_RD if isinstance(p, int) else 0,
                n,
                ctypes.cast(buf, ctypes.POINTER(ctypes.c_uint8)),
            )
        fcntl.ioctl(fd, I2C_RDWR, Rdwr(msgs, len(parts)))
        return bytes(bufs[-1])

    def rb(maj, mn):
        return xfer(bytes([OP_ADDR, maj, mn]), bytes([OP_DATA]), 1)[0]

    def wb(maj, mn, val):
        xfer(bytes([OP_ADDR, maj, mn]), bytes([OP_DATA, val]))

    def settle():
        end = time.monotonic() + 2.0
        while rb(0xC4, 0x30):
            if time.monotonic() > end:
                raise TimeoutError("a14-ec-ms: EC busy")
            time.sleep(0.02)

    def eccr(a1, a2):
        settle()
        wb(0xC4, 0x31, a2)
        wb(0xC4, 0x30, a1)
        settle()
        v = rb(0xC4, 0x32)
        wb(0xC4, 0x32, 0)
        return v

    def eccw(a1, a2, val):
        settle()
        wb(0xC4, 0x31, a2)
        wb(0xC4, 0x32, val)
        wb(0xC4, 0x30, a1)
        settle()

    def clear_event():
        v = rb(0xC4, 0x4F)
        if v:
            wb(0xC4, 0x4F, 0)
        return v

    if cmd == "enter":
        # Match Windows DSDT S4RE init once per boot before Modern Standby.
        if eccr(0x02, 0x06) != 1:
            eccw(0x02, 0x86, 1)
        clear_event()
        eccw(0x02, 0x81, 0)  # display off
        eccw(0x02, 0x85, 1)  # Modern Standby entry
        # Lowest power state entry. Without it the side LED blinks all night;
        # it does not stop the EC's 10-minute wake pulse.
        eccw(0x02, 0x84, 1)
        print("a14-ec-ms: enter ok")
    else:
        eccw(0x02, 0x84, 0)  # lowest power state exit
        eccw(0x02, 0x85, 0)  # Modern Standby exit
        eccw(0x02, 0x81, 1)  # display on
        ev = clear_event()
        print(f"a14-ec-ms: exit ok (event={ev:#04x})")


if __name__ == "__main__":
    main()
