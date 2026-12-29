#!/usr/bin/env python3
"""Fetch the public 24A437 kernelcache IM4P for the lara-f2 alias bundle.

The build runner downloads only the required zip members with HTTP Range
requests, verifies the IM4P SHA-256 and writes the file into the built app.
The app itself still verifies the decompressed kernelcache SHA-256 against the
signed lara-f2 profile before using it.
"""
from __future__ import annotations

import argparse
import hashlib
import struct
import sys
import urllib.request
import zlib

DEFAULT_URL = (
    "https://updates.cdn-apple.com/2026FallFCS/"
    "e99ae395-544d-46ee-9dbd-402c7760755e/"
    "iPhone19,7_27.0_24A437_Restore.ipsw"
)
DEFAULT_MEMBER = "kernelcache.release.v6x-pandia"
DEFAULT_SHA256 = (
    "b9c1ec180a9868415d47131cbe6d9065f29cf5bf06a3dc59e461e4bffb0cee34"
)


def fetch_range(url: str, start: int, end: int) -> bytes:
    request = urllib.request.Request(
        url,
        headers={
            "Range": f"bytes={start}-{end}",
            "User-Agent": "Facet-build/0.4.0",
        },
    )
    with urllib.request.urlopen(request, timeout=180) as response:
        if response.status != 206:
            raise RuntimeError(
                f"expected HTTP 206 for bytes {start}-{end}, got {response.status}"
            )
        data = response.read()
    expected = end - start + 1
    if len(data) != expected:
        raise RuntimeError(
            f"short range read: wanted {expected} bytes, got {len(data)}"
        )
    return data


def read_size(url: str) -> int:
    request = urllib.request.Request(
        url, method="HEAD", headers={"User-Agent": "Facet-build/0.4.0"}
    )
    with urllib.request.urlopen(request, timeout=60) as response:
        length = response.headers.get("Content-Length")
        if not length:
            raise RuntimeError("server did not report Content-Length")
        return int(length)


def zip_entries(url: str, size: int) -> dict[str, dict]:
    tail_start = max(0, size - 200000)
    tail = fetch_range(url, tail_start, size - 1)
    eocd_pos = tail.rfind(b"PK\x05\x06")
    if eocd_pos < 0:
        raise RuntimeError("end of central directory not found")
    eocd = tail[eocd_pos : eocd_pos + 22]
    (_, _, _, entries_total, cd_size, cd_offset, _) = struct.unpack(
        "<HHHHIIH", eocd[4:22]
    )
    if entries_total == 0xFFFF or cd_size == 0xFFFFFFFF or cd_offset == 0xFFFFFFFF:
        locator_pos = tail.rfind(b"PK\x06\x07", 0, eocd_pos)
        if locator_pos < 0:
            raise RuntimeError("zip64 locator not found")
        locator = tail[locator_pos : locator_pos + 20]
        zip64_offset = struct.unpack("<Q", locator[8:16])[0]
        zip64 = fetch_range(url, zip64_offset, zip64_offset + 55)
        if zip64[:4] != b"PK\x06\x06":
            raise RuntimeError("bad zip64 end of central directory")
        entries_total = struct.unpack("<Q", zip64[32:40])[0]
        cd_size = struct.unpack("<Q", zip64[40:48])[0]
        cd_offset = struct.unpack("<Q", zip64[48:56])[0]
    central = fetch_range(url, cd_offset, cd_offset + cd_size - 1)
    entries: dict[str, dict] = {}
    pos = 0
    while pos + 46 <= len(central):
        if central[pos : pos + 4] != b"PK\x01\x02":
            break
        (
            _,
            _,
            _,
            method,
            _,
            _,
            crc,
            compressed,
            uncompressed,
            name_len,
            extra_len,
            comment_len,
            _,
            _,
            _,
            local_offset,
        ) = struct.unpack("<HHHHHHIIIHHHHHII", central[pos + 4 : pos + 46])
        name = central[pos + 46 : pos + 46 + name_len].decode("utf-8", "replace")
        extra = central[pos + 46 + name_len : pos + 46 + name_len + extra_len]
        pos += 46 + name_len + extra_len + comment_len
        extra_pos = 0
        while extra_pos + 4 <= len(extra):
            extra_id, extra_size = struct.unpack(
                "<HH", extra[extra_pos : extra_pos + 4]
            )
            if extra_id == 0x0001:
                values = extra[extra_pos + 4 : extra_pos + 4 + extra_size]
                value_pos = 0
                if uncompressed == 0xFFFFFFFF:
                    uncompressed = struct.unpack(
                        "<Q", values[value_pos : value_pos + 8]
                    )[0]
                    value_pos += 8
                if compressed == 0xFFFFFFFF:
                    compressed = struct.unpack(
                        "<Q", values[value_pos : value_pos + 8]
                    )[0]
                    value_pos += 8
                if local_offset == 0xFFFFFFFF:
                    local_offset = struct.unpack(
                        "<Q", values[value_pos : value_pos + 8]
                    )[0]
                    value_pos += 8
            extra_pos += 4 + extra_size
        entries[name] = {
            "method": method,
            "compressed": compressed,
            "uncompressed": uncompressed,
            "local_offset": local_offset,
            "crc": crc,
        }
    return entries


def fetch_member(url: str, entry: dict) -> bytes:
    local = fetch_range(url, entry["local_offset"], entry["local_offset"] + 29)
    if local[:4] != b"PK\x03\x04":
        raise RuntimeError("bad local file header")
    name_len, extra_len = struct.unpack("<HH", local[26:30])
    data_start = entry["local_offset"] + 30 + name_len + extra_len
    compressed = fetch_range(
        url, data_start, data_start + entry["compressed"] - 1
    )
    if entry["method"] == 0:
        data = compressed
    elif entry["method"] == 8:
        data = zlib.decompress(compressed, -15)
    else:
        raise RuntimeError(f"unsupported zip method {entry['method']}")
    if len(data) != entry["uncompressed"]:
        raise RuntimeError(
            f"size mismatch: expected {entry['uncompressed']}, got {len(data)}"
        )
    if zlib.crc32(data) & 0xFFFFFFFF != entry["crc"]:
        raise RuntimeError("zip member CRC mismatch")
    return data


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default=DEFAULT_URL)
    parser.add_argument("--member", default=DEFAULT_MEMBER)
    parser.add_argument("--sha256", default=DEFAULT_SHA256)
    parser.add_argument("--out", required=True)
    args = parser.parse_args(argv)

    size = read_size(args.url)
    entries = zip_entries(args.url, size)
    if args.member not in entries:
        raise RuntimeError(
            f"member {args.member!r} not found; first entries: "
            + ", ".join(list(entries)[:8])
        )
    data = fetch_member(args.url, entries[args.member])
    digest = hashlib.sha256(data).hexdigest()
    if digest.lower() != args.sha256.lower():
        raise RuntimeError(
            f"IM4P sha256 mismatch: expected {args.sha256}, got {digest}"
        )
    with open(args.out, "wb") as handle:
        handle.write(data)
    print(f"wrote {args.out} ({len(data)} bytes, sha256 {digest})")
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:  # noqa: BLE001 - build-time diagnostic
        print(f"fetch-alias-kernelcache: {error}", file=sys.stderr)
        raise SystemExit(1)
