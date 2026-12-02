#!/usr/bin/env python3
"""Minimal Android DTBO image packager (dt_table_header v0)."""

import argparse
import os
import struct
import sys

DT_TABLE_MAGIC = 0xD7B7AB1E
HEADER_SIZE = 32
ENTRY_SIZE = 32


def align_up(value: int, alignment: int) -> int:
    return (value + alignment - 1) & ~(alignment - 1)


def cmd_create(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="mkdtboimg.py create")
    parser.add_argument("output", help="Output dtbo.img path")
    parser.add_argument("--page_size", type=lambda x: int(x, 0), default=2048)
    parser.add_argument("--version", type=lambda x: int(x, 0), default=0)
    parser.add_argument("--id", dest="default_id", type=lambda x: int(x, 0), default=0)
    parser.add_argument("--rev", dest="default_rev", type=lambda x: int(x, 0), default=0)
    parser.add_argument("dtbos", nargs="+", help="Input .dtbo files")
    args = parser.parse_args(argv)

    blobs = []
    for path in args.dtbos:
        with open(path, "rb") as f:
            blobs.append(f.read())

    count = len(blobs)
    header_and_entries = HEADER_SIZE + count * ENTRY_SIZE
    offset = align_up(header_and_entries, args.page_size)

    entries = []
    padded_blobs = []
    for blob in blobs:
        padded_len = align_up(len(blob), args.page_size)
        entries.append((len(blob), offset, args.default_id, args.default_rev, 0, 0, 0, 0))
        padded_blobs.append(blob + b"\x00" * (padded_len - len(blob)))
        offset += padded_len

    total_size = offset
    header = struct.pack(
        ">8I",
        DT_TABLE_MAGIC,
        total_size,
        HEADER_SIZE,
        ENTRY_SIZE,
        count,
        HEADER_SIZE,
        args.page_size,
        args.version,
    )

    os.makedirs(os.path.dirname(os.path.abspath(args.output)), exist_ok=True)
    with open(args.output, "wb") as out:
        out.write(header)
        for entry in entries:
            out.write(struct.pack(">8I", *entry))
        pad_after_entries = align_up(header_and_entries, args.page_size) - header_and_entries
        if pad_after_entries:
            out.write(b"\x00" * pad_after_entries)
        for blob in padded_blobs:
            out.write(blob)

    return 0


def main() -> int:
    if len(sys.argv) < 2 or sys.argv[1] != "create":
        print("Usage: mkdtboimg.py create <dtbo.img> [--page_size=2048] [--id=0] <overlay.dtbo>...", file=sys.stderr)
        return 2
    return cmd_create(sys.argv[2:])


if __name__ == "__main__":
    sys.exit(main())
