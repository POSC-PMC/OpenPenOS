#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Rootless firmware/OTA container & filesystem inspector/extractor for Youdao Dictionary Pens.

Supports:
  - Youdao `YDIH`/`YDII` OTA images (e.g. X6P `YDPX6-1-OTA.img`)
  - Rockchip `RKFW` / `RKAF` OTA images (e.g. X7P `YDPY02-OTA.img`)
  - Raw `ext4`, `EROFS` (flat, inline, LZ4 compressed), and `FIT`/`FDT` images

Zero mount / root privileges required.
"""

from __future__ import annotations

import argparse
import ctypes
import datetime
import fnmatch
import json
import os
import posixpath
import stat
import struct
import subprocess
import sys
import zlib
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import BinaryIO, Dict, Iterable, List, Optional, Tuple


# ---------------------------------------------------------------------------
# Container parsing (YDIH/YDII, RKFW/RKAF, raw)
# ---------------------------------------------------------------------------

@dataclass
class PartitionEntry:
    name: str
    file_name: str
    offset: int
    size: int
    flash_offset: int = 0
    padded_size: int = 0
    crc32: Optional[int] = None
    fs_type: str = "unknown"


@dataclass
class ContainerInfo:
    kind: str
    file_size: int
    timestamp: str
    metadata: Dict[str, object]
    partitions: List[PartitionEntry]


def detect_magic_type(f: BinaryIO, offset: int, size: int) -> str:
    if size <= 0:
        return "empty"
    f.seek(offset)
    head = f.read(min(size, 2048))
    if len(head) >= 4 and struct.unpack_from(">I", head, 0)[0] == 0xD00DFEED:
        return "fit/dtb"
    if len(head) >= 1028 and struct.unpack_from("<I", head, 1024)[0] == 0xE0F5E1E2:
        return "erofs"
    if len(head) >= 1024 + 0x3A and struct.unpack_from("<H", head, 1024 + 0x38)[0] == 0xEF53:
        return "ext4"
    if head.startswith(b"RKAF"):
        return "rkaf"
    if head.startswith(b"PARM"):
        return "rk-parm"
    if head.startswith(b"LDR "):
        return "rk-loader"
    if head.startswith(b"ANDROID!"):
        return "android-boot"
    if head.startswith(b"hsqs") or head.startswith(b"sqsh"):
        return "squashfs"
    if all(b == 0 for b in head[:64]):
        return "zero/sparse"
    return "raw"


def parse_ydih(f: BinaryIO, file_size: int) -> ContainerInfo:
    f.seek(0)
    hdr = f.read(136)
    if len(hdr) < 136 or hdr[4:8] != b"YDIH":
        raise ValueError("Not a YDIH image")
    (
        hdr_crc32,
        _magic,
        total_size,
        flags,
        ydii_off,
        payload_size,
        yr,
        mo,
        dy,
        hr,
        mn,
        sc,
    ) = struct.unpack_from("<I 4s Q Q Q Q HBBBBB", hdr, 0)
    ts = f"{yr:04d}-{mo:02d}-{dy:02d} {hr:02d}:{mn:02d}:{sc:02d}"

    f.seek(ydii_off)
    ydii_hdr = f.read(0x9C)
    if len(ydii_hdr) < 0x9C or ydii_hdr[0:4] != b"YDII":
        raise ValueError(f"Missing YDII table at 0x{ydii_off:x}")
    count = struct.unpack_from("<I", ydii_hdr, 0x18)[0]
    raw_entries = f.read(count * 136)
    parts: List[PartitionEntry] = []
    for i in range(count):
        if (i + 1) * 136 > len(raw_entries):
            break
        pname_b, fname_b, ioff, foff, raw_sz, part_sz, pad_sz, crc = struct.unpack_from(
            "<32s 64s Q Q Q Q I I", raw_entries, i * 136
        )
        pname = pname_b.split(b"\x00", 1)[0].decode("utf-8", "replace")
        fname = fname_b.split(b"\x00", 1)[0].decode("utf-8", "replace")
        eff_sz = min(raw_sz, max(0, file_size - ioff))
        fs_type = detect_magic_type(f, ioff, eff_sz)
        parts.append(
            PartitionEntry(
                name=pname,
                file_name=fname,
                offset=ioff,
                size=eff_sz,
                flash_offset=foff,
                padded_size=pad_sz or part_sz,
                crc32=crc,
                fs_type=fs_type,
            )
        )
    return ContainerInfo(
        kind="YDIH",
        file_size=file_size,
        timestamp=ts,
        metadata={
            "header_crc32": f"0x{hdr_crc32:08x}",
            "total_size": total_size,
            "flags": f"0x{flags:x}",
            "ydii_offset": f"0x{ydii_off:x}",
            "payload_size": payload_size,
        },
        partitions=parts,
    )


def parse_rkaf_entries(f: BinaryIO, rkaf_base: int, file_size: int) -> Tuple[Dict[str, object], List[PartitionEntry]]:
    f.seek(rkaf_base)
    rhdr = f.read(0x8C)
    if len(rhdr) < 0x8C or rhdr[:4] != b"RKAF":
        raise ValueError(f"Not a RKAF header at 0x{rkaf_base:x}")
    fw_len = struct.unpack_from("<I", rhdr, 4)[0]
    model = rhdr[8:42].split(b"\x00", 1)[0].decode("utf-8", "replace").strip()
    chip_id = rhdr[42:72].split(b"\x00", 1)[0].decode("utf-8", "replace").strip()
    mfr = rhdr[72:128].split(b"\x00", 1)[0].decode("utf-8", "replace").strip()
    count = struct.unpack_from("<I", rhdr, 0x88)[0]

    raw_entries = f.read(count * 112)
    temp: List[Tuple[str, str, int, int, int, int]] = []
    for i in range(count):
        if (i + 1) * 112 > len(raw_entries):
            break
        pname_b, fpath_b, _nand_addr, rel_ioff, nand_off, pad_sec, fsz = struct.unpack_from(
            "<32s 60s I I I I I", raw_entries, i * 112
        )
        pname = pname_b.split(b"\x00", 1)[0].decode("utf-8", "replace")
        fpath = fpath_b.split(b"\x00", 1)[0].decode("utf-8", "replace")
        abs_off = rkaf_base + rel_ioff
        temp.append((pname, fpath, abs_off, nand_off, pad_sec, fsz))

    parts: List[PartitionEntry] = []
    for idx, (pname, fpath, abs_off, nand_off, pad_sec, fsz) in enumerate(temp):
        next_off = temp[idx + 1][2] if idx + 1 < len(temp) else file_size
        if fsz in (0, 0xFFFFFFFF):
            eff_sz = max(0, min(next_off, file_size) - abs_off)
        else:
            eff_sz = min(fsz, max(0, file_size - abs_off))
        fs_type = detect_magic_type(f, abs_off, eff_sz)
        parts.append(
            PartitionEntry(
                name=pname,
                file_name=fpath,
                offset=abs_off,
                size=eff_sz,
                flash_offset=nand_off,
                padded_size=pad_sec * 512 if pad_sec != 0xFFFFFFFF else 0,
                crc32=None,
                fs_type=fs_type,
            )
        )
    meta = {
        "rkaf_offset": f"0x{rkaf_base:x}",
        "rkaf_length": fw_len,
        "rk_model": model,
        "rk_id": chip_id,
        "manufacturer": mfr,
    }
    return meta, parts


def parse_rkfw(f: BinaryIO, file_size: int) -> ContainerInfo:
    f.seek(0)
    hdr = f.read(0x66)
    if len(hdr) < 0x29 or hdr[:4] != b"RKFW":
        raise ValueError("Not a RKFW image")
    (
        _magic,
        hdr_len,
        ver,
        code,
        yr,
        mo,
        dy,
        hr,
        mn,
        sc,
        chip,
        boot_off,
        boot_sz,
        fw_off,
        fw_sz,
    ) = struct.unpack_from("<4s H I I HBBBBBI I I I I", hdr, 0)
    ts = f"{yr:04d}-{mo:02d}-{dy:02d} {hr:02d}:{mn:02d}:{sc:02d}"
    parts: List[PartitionEntry] = []
    if boot_sz > 0 and boot_off + boot_sz <= file_size:
        parts.append(
            PartitionEntry(
                name="rkfw_boot",
                file_name="MiniLoaderAll.bin",
                offset=boot_off,
                size=boot_sz,
                fs_type=detect_magic_type(f, boot_off, boot_sz),
            )
        )
    rkaf_meta, rkaf_parts = parse_rkaf_entries(f, fw_off, file_size)
    parts.extend(rkaf_parts)
    meta: Dict[str, object] = {
        "hdr_len": f"0x{hdr_len:x}",
        "version": f"0x{ver:08x}",
        "code": f"0x{code:08x}",
        "chip": f"0x{chip:08x}",
        "fw_size": fw_sz,
    }
    meta.update(rkaf_meta)
    return ContainerInfo(
        kind="RKFW/RKAF",
        file_size=file_size,
        timestamp=ts,
        metadata=meta,
        partitions=parts,
    )


def inspect_container(f: BinaryIO, file_size: int) -> ContainerInfo:
    f.seek(0)
    head = f.read(min(2048, file_size))
    if len(head) >= 8 and head[4:8] == b"YDIH":
        return parse_ydih(f, file_size)
    if head.startswith(b"RKFW"):
        return parse_rkfw(f, file_size)
    if head.startswith(b"RKAF"):
        meta, parts = parse_rkaf_entries(f, 0, file_size)
        return ContainerInfo(
            kind="RKAF",
            file_size=file_size,
            timestamp="",
            metadata=meta,
            partitions=parts,
        )
    fs_type = detect_magic_type(f, 0, file_size)
    return ContainerInfo(
        kind=f"RAW({fs_type})",
        file_size=file_size,
        timestamp="",
        metadata={},
        partitions=[
            PartitionEntry(
                name="raw",
                file_name="raw.img",
                offset=0,
                size=file_size,
                fs_type=fs_type,
            )
        ],
    )


def select_partition(info: ContainerInfo, part_name: Optional[str], preferred_types: Tuple[str, ...]) -> PartitionEntry:
    if part_name:
        for p in info.partitions:
            if p.name == part_name:
                return p
        avail = ", ".join(p.name for p in info.partitions)
        raise KeyError(f"Partition '{part_name}' not found (available: {avail})")

    for want_name in ("system_a", "system", "rootfs", "boot_a", "boot"):
        for p in info.partitions:
            if p.name == want_name and p.fs_type in preferred_types:
                return p
    for p in info.partitions:
        if p.fs_type in preferred_types:
            return p
    if len(info.partitions) == 1:
        return info.partitions[0]
    avail = ", ".join(f"{p.name}({p.fs_type})" for p in info.partitions)
    raise RuntimeError(f"Could not auto-select partition matching {preferred_types}; available: {avail}")


# ---------------------------------------------------------------------------
# Filesystem readers: Ext4Reader & ErofsReader
# ---------------------------------------------------------------------------

S_IFMT = 0o170000
S_IFREG = 0o100000
S_IFDIR = 0o040000
S_IFLNK = 0o120000


@dataclass
class FsStat:
    inode_id: int
    mode: int
    size: int
    mtime: int

    @property
    def is_dir(self) -> bool:
        return (self.mode & S_IFMT) == S_IFDIR

    @property
    def is_link(self) -> bool:
        return (self.mode & S_IFMT) == S_IFLNK

    @property
    def is_reg(self) -> bool:
        return (self.mode & S_IFMT) == S_IFREG


def mode_to_str(mode: int) -> str:
    ft = {
        S_IFDIR: "d",
        S_IFREG: "-",
        S_IFLNK: "l",
        0o020000: "c",
        0o060000: "b",
        0o010000: "p",
        0o140000: "s",
    }.get(mode & S_IFMT, "?")
    bits = []
    for shift, chars in ((6, "rwx"), (3, "rwx"), (0, "rwx")):
        val = (mode >> shift) & 7
        bits.append("".join(c if (val & (4 >> idx)) else "-" for idx, c in enumerate(chars)))
    return ft + "".join(bits)


class Ext4Reader:
    ROOT_INODE = 2

    def __init__(self, f: BinaryIO, base: int) -> None:
        self.f = f
        self.base = base
        f.seek(base + 1024)
        sb = f.read(1024)
        if len(sb) < 256:
            raise ValueError("Truncated ext4 superblock")
        magic = struct.unpack_from("<H", sb, 0x38)[0]
        if magic != 0xEF53:
            raise ValueError(f"Not ext4 superblock at 0x{base:x} (magic=0x{magic:04x})")
        self.inodes_count = struct.unpack_from("<I", sb, 0x00)[0]
        log_blk_sz = struct.unpack_from("<I", sb, 0x18)[0]
        self.blksz = 1024 << log_blk_sz
        self.inodes_per_group = struct.unpack_from("<I", sb, 0x28)[0]
        self.rev_level = struct.unpack_from("<I", sb, 0x4C)[0]
        self.inode_size = struct.unpack_from("<H", sb, 0x58)[0] if self.rev_level >= 1 else 128
        if self.inode_size < 128:
            self.inode_size = 128
        self.incompat = struct.unpack_from("<I", sb, 0x60)[0]
        raw_desc_sz = struct.unpack_from("<H", sb, 0xFE)[0] if (self.incompat & 0x80) else 32
        self.desc_size = raw_desc_sz if raw_desc_sz >= 32 else 32
        self.gdt_off = 2048 if self.blksz == 1024 else self.blksz

    def _read_inode_raw(self, ino: int) -> Tuple[FsStat, int, bytes]:
        if ino < 1 or ino > self.inodes_count:
            raise FileNotFoundError(f"Invalid inode {ino}")
        grp = (ino - 1) // self.inodes_per_group
        idx = (ino - 1) % self.inodes_per_group
        self.f.seek(self.base + self.gdt_off + grp * self.desc_size)
        gd = self.f.read(self.desc_size)
        it_lo = struct.unpack_from("<I", gd, 8)[0]
        it_hi = struct.unpack_from("<I", gd, 40)[0] if self.desc_size >= 64 else 0
        it_blk = it_lo | (it_hi << 32)
        self.f.seek(self.base + it_blk * self.blksz + idx * self.inode_size)
        ib = self.f.read(self.inode_size)
        mode = struct.unpack_from("<H", ib, 0x00)[0]
        sz_lo = struct.unpack_from("<I", ib, 0x04)[0]
        mtime = struct.unpack_from("<I", ib, 0x10)[0]
        flags = struct.unpack_from("<I", ib, 0x20)[0]
        sz_hi = struct.unpack_from("<I", ib, 0x6C)[0] if (mode & S_IFMT) == S_IFREG else 0
        size = sz_lo | (sz_hi << 32)
        return FsStat(inode_id=ino, mode=mode, size=size, mtime=mtime), flags, ib

    def stat(self, ino: int) -> FsStat:
        return self._read_inode_raw(ino)[0]

    def _read_extents(self, buf: bytes, pos: int, out: bytearray, sz: int) -> None:
        eh_magic, eh_entries, _eh_max, eh_depth = struct.unpack_from("<HHHH", buf, pos)
        if eh_magic != 0xF30A:
            raise RuntimeError(f"Invalid ext4 extent header magic 0x{eh_magic:04x}")
        if eh_depth == 0:
            for i in range(eh_entries):
                ee_block, ee_len, ee_start_hi, ee_start_lo = struct.unpack_from("<IHHI", buf, pos + 12 + i * 12)
                uninit = ee_len > 0x8000
                cnt = ee_len - 0x8000 if uninit else ee_len
                pblk = ee_start_lo | (ee_start_hi << 32)
                off = ee_block * self.blksz
                if off >= sz or uninit or cnt == 0:
                    continue
                nbytes = min(cnt * self.blksz, sz - off)
                self.f.seek(self.base + pblk * self.blksz)
                out[off : off + nbytes] = self.f.read(nbytes)
        else:
            for i in range(eh_entries):
                _ei_block, ei_leaf_lo, ei_leaf_hi, _unused = struct.unpack_from("<IIHH", buf, pos + 12 + i * 12)
                pblk = ei_leaf_lo | (ei_leaf_hi << 32)
                self.f.seek(self.base + pblk * self.blksz)
                nbuf = self.f.read(self.blksz)
                self._read_extents(nbuf, 0, out, sz)

    def _read_block_ptrs(self, blk_nums: Iterable[int], out: bytearray, logical_blk: int, depth: int, sz: int) -> int:
        ptrs_per_blk = self.blksz // 4
        for blk in blk_nums:
            if logical_blk * self.blksz >= sz:
                break
            if depth == 0:
                off = logical_blk * self.blksz
                nbytes = min(self.blksz, sz - off)
                if blk != 0 and nbytes > 0:
                    self.f.seek(self.base + blk * self.blksz)
                    out[off : off + nbytes] = self.f.read(nbytes)
                logical_blk += 1
            else:
                if blk == 0:
                    logical_blk += ptrs_per_blk ** depth
                else:
                    self.f.seek(self.base + blk * self.blksz)
                    raw = self.f.read(self.blksz)
                    sub_blks = struct.unpack_from(f"<{ptrs_per_blk}I", raw, 0)
                    logical_blk = self._read_block_ptrs(sub_blks, out, logical_blk, depth - 1, sz)
        return logical_blk

    def read_file(self, ino: int) -> bytes:
        st, flags, ib = self._read_inode_raw(ino)
        if st.size == 0:
            return b""
        if st.is_link and st.size < 60 and not (flags & 0x80000):
            return ib[0x28 : 0x28 + st.size]
        out = bytearray(st.size)
        if flags & 0x80000:
            self._read_extents(ib, 0x28, out, st.size)
            return bytes(out)
        ptrs = struct.unpack_from("<15I", ib, 0x28)
        lblk = self._read_block_ptrs(ptrs[:12], out, 0, 0, st.size)
        if lblk * self.blksz < st.size:
            lblk = self._read_block_ptrs([ptrs[12]], out, lblk, 1, st.size)
        if lblk * self.blksz < st.size:
            lblk = self._read_block_ptrs([ptrs[13]], out, lblk, 2, st.size)
        if lblk * self.blksz < st.size:
            self._read_block_ptrs([ptrs[14]], out, lblk, 3, st.size)
        return bytes(out)

    def list_dir(self, ino: int) -> List[Tuple[str, int, FsStat]]:
        ddata = self.read_file(ino)
        entries: List[Tuple[str, int, FsStat]] = []
        pos = 0
        while pos + 8 <= len(ddata):
            dino, rec_len, name_len, _ftype = struct.unpack_from("<IHBB", ddata, pos)
            if rec_len < 8 or pos + rec_len > len(ddata):
                break
            if dino != 0 and name_len > 0:
                name = ddata[pos + 8 : pos + 8 + name_len].decode("utf-8", "replace")
                if name not in (".", ".."):
                    entries.append((name, dino, self.stat(dino)))
            pos += rec_len
        return entries

    def lookup(self, path: str, follow_symlinks: bool = True, depth: int = 0) -> Optional[Tuple[int, FsStat]]:
        if depth > 16:
            return None
        cur = self.ROOT_INODE
        cur_st = self.stat(cur)
        parts = [p for p in path.split("/") if p and p != "."]
        for idx, seg in enumerate(parts):
            if not cur_st.is_dir:
                return None
            found: Optional[Tuple[int, FsStat]] = None
            for name, dino, dst in self.list_dir(cur):
                if name == seg:
                    found = (dino, dst)
                    break
            if found is None:
                return None
            dino, dst = found
            is_last = idx == len(parts) - 1
            if dst.is_link and (follow_symlinks or not is_last):
                target = self.read_file(dino).decode("utf-8", "replace")
                prefix = "/" + "/".join(parts[:idx]) if idx > 0 else ""
                full = target if target.startswith("/") else posixpath.join(prefix or "/", target)
                norm = posixpath.normpath("/" + full.lstrip("/"))
                rest = parts[idx + 1 :]
                joined = posixpath.join(norm, *rest) if rest else norm
                return self.lookup(joined, follow_symlinks=follow_symlinks, depth=depth + 1)
            cur, cur_st = dino, dst
        return cur, cur_st


_LZ4_LIB = None


def _get_lz4():
    global _LZ4_LIB
    if _LZ4_LIB is not None:
        return _LZ4_LIB
    for cand in ("liblz4.so.1", "liblz4.so"):
        try:
            lib = ctypes.CDLL(cand)
            lib.LZ4_decompress_safe_partial.argtypes = [
                ctypes.c_char_p,
                ctypes.c_char_p,
                ctypes.c_int,
                ctypes.c_int,
                ctypes.c_int,
            ]
            lib.LZ4_decompress_safe_partial.restype = ctypes.c_int
            _LZ4_LIB = lib
            return lib
        except OSError:
            continue
    raise RuntimeError("Missing liblz4 shared library required for compressed EROFS images")


class ErofsReader:
    def __init__(self, f: BinaryIO, base: int) -> None:
        self.f = f
        self.base = base
        f.seek(base + 1024)
        sb = f.read(128)
        if len(sb) < 128:
            raise ValueError("Truncated EROFS superblock")
        (
            self.magic,
            _,
            _,
            blkszbits,
            _,
            self.root_nid,
            _,
            _,
            _,
            _,
            self.meta_blkaddr,
            _,
        ) = struct.unpack_from("<III BB H Q Q I I I I", sb, 0)
        if self.magic != 0xE0F5E1E2:
            raise ValueError(f"Not EROFS at 0x{base:x}")
        self.fincompat = struct.unpack_from("<I", sb, 0x50)[0]
        self.BLKSZ = 1 << blkszbits
        self.ROOT_INODE = self.root_nid

    def _read_inode_raw(self, nid: int) -> Tuple[FsStat, dict]:
        off = self.meta_blkaddr * self.BLKSZ + nid * 32
        self.f.seek(self.base + off)
        ibuf = self.f.read(64)
        i_format, i_xattr_icount, i_mode = struct.unpack_from("<HHH", ibuf, 0)
        ver = i_format & 1
        datalayout = (i_format >> 1) & 7
        if ver == 0:
            # Compact 32B inode has no mtime field
            _, i_size, _, raw_blk, _ = struct.unpack_from("<HIIII", ibuf, 6)
            hdr_sz = 32
            mtime = 0
        else:
            # Extended 64B inode: i_size @ +0x08, raw_blk @ +0x10, i_mtime @ +0x20
            i_size, raw_blk, _ino = struct.unpack_from("<QII", ibuf, 8)
            mtime = struct.unpack_from("<Q", ibuf, 0x20)[0]
            hdr_sz = 64
        xattr_sz = (12 + 4 * (i_xattr_icount - 1)) if i_xattr_icount else 0
        meta = {
            "nid": nid,
            "layout": datalayout,
            "u": raw_blk,
            "data_off": off + hdr_sz + xattr_sz,
            "iloc": off,
            "isize": hdr_sz,
            "xsize": xattr_sz,
        }
        return FsStat(inode_id=nid, mode=i_mode, size=i_size, mtime=int(mtime)), meta

    def stat(self, nid: int) -> FsStat:
        return self._read_inode_raw(nid)[0]

    @staticmethod
    def _decode_bits(lobits: int, lomask: int, buf: bytes, bitpos: int) -> Tuple[int, int]:
        val = struct.unpack_from("<I", buf, bitpos // 8)[0] >> (bitpos & 7)
        return val & lomask, (val >> lobits) & 3

    def _load_cluster(self, ebase: int, h_advise: int, lclusterbits: int, totalidx: int, lcn: int) -> Tuple[int, int, int, int, int]:
        lomask = (1 << lclusterbits) - 1
        big_pcluster = bool(h_advise & 2)
        comp4 = (32 - ebase % 32) // 4
        if comp4 == 8:
            comp4 = 0
        comp2 = ((totalidx - comp4) // 16) * 16 if ((h_advise & 1) and comp4 < totalidx) else 0
        rem, pos = lcn, ebase
        if rem < comp4:
            ashift = 2
        else:
            pos += comp4 * 4
            rem -= comp4
            if rem < comp2:
                ashift = 1
            else:
                pos += comp2 * 2
                rem -= comp2
                ashift = 2
        pos += rem * (1 << ashift)
        vcnt = 2 if (1 << ashift) == 4 else 16
        pack_sz = vcnt << ashift
        base = (pos // pack_sz) * pack_sz
        self.f.seek(self.base + base)
        inbuf = self.f.read(pack_sz + 4)
        idx = (pos - base) >> ashift
        encodebits = (pack_sz - 4) * 8 // vcnt
        lo, typ = self._decode_bits(lclusterbits, lomask, inbuf, encodebits * idx)
        if typ == 2:
            cblks = (lo & ~0x800) if (lo & 0x800) else 0
            return typ, 1 << lclusterbits, 1, 0, cblks
        nblk = 0 if big_pcluster else 1
        j = idx
        while j > 0:
            j -= 1
            lo_j, typ_j = self._decode_bits(lclusterbits, lomask, inbuf, encodebits * j)
            if big_pcluster:
                if typ_j == 2:
                    if lo_j & 0x800:
                        j -= 1
                        nblk += lo_j & ~0x800
                    else:
                        j -= lo_j - 2
                else:
                    nblk += 1
            else:
                if typ_j == 2:
                    j -= lo_j
                if j >= 0:
                    nblk += 1
        base_blk = struct.unpack_from("<I", inbuf, pack_sz - 4)[0]
        return typ, lo, 0, base_blk + nblk, 1

    def read_file(self, nid: int) -> bytes:
        st, ino = self._read_inode_raw(nid)
        sz = st.size
        if sz == 0:
            return b""
        layout = ino["layout"]
        if layout == 0:
            self.f.seek(self.base + ino["u"] * self.BLKSZ)
            return self.f.read(sz)
        if layout == 2:
            out = bytearray()
            nblks, rem = sz // self.BLKSZ, sz % self.BLKSZ
            if nblks > 0 and ino["u"] != 0xFFFFFFFF:
                self.f.seek(self.base + ino["u"] * self.BLKSZ)
                out.extend(self.f.read(nblks * self.BLKSZ))
            if rem > 0:
                self.f.seek(self.base + ino["data_off"])
                out.extend(self.f.read(rem))
            return bytes(out)
        if layout == 3:
            lz4 = _get_lz4()
            mh_off = ((ino["iloc"] + ino["isize"] + ino["xsize"] + 7) // 8) * 8
            self.f.seek(self.base + mh_off)
            h_frag, h_advise, _, h_cbits = struct.unpack("<IHBB", self.f.read(8))
            idata_size = (h_frag >> 16) & 0xFFFF
            lclusterbits = 12 + (h_cbits & 7)
            LCSZ = 1 << lclusterbits
            ebase = mh_off + 8
            totalidx = (sz + LCSZ - 1) >> lclusterbits
            clusters = [self._load_cluster(ebase, h_advise, lclusterbits, totalidx, l) for l in range(totalidx)]
            comp4 = (32 - ebase % 32) // 4
            if comp4 == 8:
                comp4 = 0
            comp2 = ((totalidx - comp4) // 16) * 16 if ((h_advise & 1) and comp4 < totalidx) else 0
            rem_tail = totalidx - comp4 - comp2
            idata_off = ebase + comp4 * 4 + comp2 * 2 + (((rem_tail + 1) // 2) * 8 if rem_tail > 0 else 0)
            heads = []
            for l in range(totalidx):
                typ, cofs, _, pblk, _ = clusters[l]
                if typ in (0, 1, 3):
                    cblks = (
                        clusters[l + 1][4]
                        if ((h_advise & 2) and l + 1 < totalidx and clusters[l + 1][0] == 2 and clusters[l + 1][4] > 0)
                        else 1
                    )
                    heads.append(((l << lclusterbits) | cofs, typ, pblk, cblks))
            heads.append((sz, -1, 0, 0))
            out = bytearray(sz)
            zero_pad = bool(self.fincompat & 1)
            for hi in range(len(heads) - 1):
                la, typ, pblk, cblks = heads[hi]
                olen = min(sz, heads[hi + 1][0]) - la
                if olen <= 0:
                    continue
                is_inline = (hi == len(heads) - 2) and bool(h_advise & 8) and idata_size > 0
                if is_inline:
                    self.f.seek(self.base + idata_off)
                    raw = self.f.read(idata_size)
                else:
                    self.f.seek(self.base + pblk * self.BLKSZ)
                    raw = self.f.read(cblks * self.BLKSZ)
                if typ == 0:
                    pofs = la & (self.BLKSZ - 1)
                    if (h_advise & 0x10) and not is_inline:
                        right = min(olen, self.BLKSZ - pofs)
                        out[la : la + right] = raw[pofs : pofs + right]
                        if olen > right:
                            out[la + right : la + olen] = raw[: olen - right]
                    else:
                        out[la : la + olen] = raw[:olen]
                else:
                    if zero_pad and not is_inline:
                        nz = 0
                        while nz < min(len(raw), self.BLKSZ) and raw[nz] == 0:
                            nz += 1
                        raw = raw[nz:]
                    dst = ctypes.create_string_buffer(olen)
                    ret = lz4.LZ4_decompress_safe_partial(raw, dst, len(raw), olen, olen)
                    if ret < 0:
                        raise RuntimeError(f"LZ4 decompress failed (ret={ret})")
                    out[la : la + ret] = dst.raw[:ret]
            return bytes(out)
        raise RuntimeError(f"Unsupported EROFS datalayout {layout}")

    def list_dir(self, nid: int) -> List[Tuple[str, int, FsStat]]:
        data = self.read_file(nid)
        entries: List[Tuple[str, int, FsStat]] = []
        pos = 0
        while pos < len(data):
            blk = data[pos : pos + self.BLKSZ]
            if len(blk) < 12:
                break
            _, first_nameoff = struct.unpack_from("<QH", blk, 0)
            nd = first_nameoff // 12
            for i in range(nd):
                dnid, nameoff, _ftype, _ = struct.unpack_from("<QHBB", blk, i * 12)
                endoff = struct.unpack_from("<H", blk, (i + 1) * 12 + 8)[0] if i + 1 < nd else len(blk)
                name = blk[nameoff:endoff].split(b"\x00", 1)[0].decode("utf-8", "replace")
                if name not in (".", ".."):
                    entries.append((name, dnid, self.stat(dnid)))
            pos += self.BLKSZ
        return entries

    def lookup(self, path: str, follow_symlinks: bool = True, depth: int = 0) -> Optional[Tuple[int, FsStat]]:
        if depth > 16:
            return None
        cur = self.root_nid
        cur_st = self.stat(cur)
        parts = [p for p in path.split("/") if p and p != "."]
        for idx, seg in enumerate(parts):
            if not cur_st.is_dir:
                return None
            found: Optional[Tuple[int, FsStat]] = None
            for name, dnid, dst in self.list_dir(cur):
                if name == seg:
                    found = (dnid, dst)
                    break
            if found is None:
                return None
            dnid, dst = found
            is_last = idx == len(parts) - 1
            if dst.is_link and (follow_symlinks or not is_last):
                target = self.read_file(dnid).decode("utf-8", "replace")
                prefix = "/" + "/".join(parts[:idx]) if idx > 0 else ""
                full = target if target.startswith("/") else posixpath.join(prefix or "/", target)
                norm = posixpath.normpath("/" + full.lstrip("/"))
                rest = parts[idx + 1 :]
                joined = posixpath.join(norm, *rest) if rest else norm
                return self.lookup(joined, follow_symlinks=follow_symlinks, depth=depth + 1)
            cur, cur_st = dnid, dst
        return cur, cur_st


def open_fs_reader(f: BinaryIO, part: PartitionEntry):
    if part.fs_type == "ext4":
        return Ext4Reader(f, part.offset)
    if part.fs_type == "erofs":
        return ErofsReader(f, part.offset)
    raise RuntimeError(f"Partition '{part.name}' is '{part.fs_type}', not ext4/erofs")


# ---------------------------------------------------------------------------
# FIT / DTB inspection & extraction
# ---------------------------------------------------------------------------

def parse_fdt_root_props(blob: bytes) -> Dict[str, str]:
    if len(blob) < 40:
        return {}
    magic, totalsize, off_struct, off_strings, _mem, ver = struct.unpack_from(">IIIIII", blob, 0)
    if magic != 0xD00DFEED or ver != 17 or totalsize > len(blob):
        return {}
    props: Dict[str, str] = {}
    pos = off_struct
    depth = 0
    while pos + 4 <= len(blob):
        tok = struct.unpack_from(">I", blob, pos)[0]
        pos += 4
        if tok == 1:  # FDT_BEGIN_NODE
            end = blob.find(b"\x00", pos)
            if end < 0:
                break
            depth += 1
            pos = (end + 4) & ~3
        elif tok == 2:  # FDT_END_NODE
            depth -= 1
            if depth <= 0:
                break
        elif tok == 3:  # FDT_PROP
            if pos + 8 > len(blob):
                break
            plen, nameoff = struct.unpack_from(">II", blob, pos)
            pos += 8
            val = blob[pos : pos + plen]
            pos = (pos + plen + 3) & ~3
            if depth == 1:
                send = blob.find(b"\x00", off_strings + nameoff)
                pname = blob[off_strings + nameoff : send].decode("utf-8", "replace") if send >= 0 else ""
                if pname in ("model", "description", "compatible"):
                    strs = [s.decode("utf-8", "replace") for s in val.split(b"\x00") if s]
                    props[pname] = ", ".join(strs)
        elif tok == 4:  # FDT_NOP
            continue
        elif tok == 9:  # FDT_END
            break
        else:
            break
    return props


def scan_fdts(blob: bytes) -> List[Tuple[int, bytes, Dict[str, str]]]:
    found: List[Tuple[int, bytes, Dict[str, str]]] = []
    pos = 0
    while True:
        idx = blob.find(b"\xd0\x0d\xfe\xed", pos)
        if idx < 0:
            break
        if idx % 4 == 0 and idx + 40 <= len(blob):
            _m, tsz, off_st, off_str, _mr, ver, _lc, _bi, sz_str, sz_st = struct.unpack_from(">10I", blob, idx)
            if ver == 17 and 64 <= tsz <= len(blob) - idx and off_st < tsz and off_str < tsz:
                sub = blob[idx : idx + tsz]
                props = parse_fdt_root_props(sub)
                found.append((idx, sub, props))
        pos = idx + 4
    return found


# ---------------------------------------------------------------------------
# CLI commands
# ---------------------------------------------------------------------------

def fmt_size(sz: int) -> str:
    if sz >= 1024 * 1024 * 1024:
        return f"{sz / (1024**3):.2f} GiB"
    if sz >= 1024 * 1024:
        return f"{sz / (1024**2):.2f} MiB"
    if sz >= 1024:
        return f"{sz / 1024:.1f} KiB"
    return f"{sz} B"


_RKCRC32_TABLES = None


def _get_rkcrc32_tables():
    global _RKCRC32_TABLES
    if _RKCRC32_TABLES is None:
        t0: List[int] = []
        for i in range(256):
            c = i << 24
            for _ in range(8):
                c = ((c << 1) ^ 0x04C10DB7) & 0xFFFFFFFF if (c & 0x80000000) else ((c << 1) & 0xFFFFFFFF)
            t0.append(c)
        t1 = [((x << 8) ^ t0[x >> 24]) & 0xFFFFFFFF for x in t0]
        t2 = [((x << 8) ^ t0[x >> 24]) & 0xFFFFFFFF for x in t1]
        t3 = [((x << 8) ^ t0[x >> 24]) & 0xFFFFFFFF for x in t2]
        _RKCRC32_TABLES = (t0, t1, t2, t3)
    return _RKCRC32_TABLES


def rkcrc32_update(crc: int, data: bytes) -> int:
    t0, t1, t2, t3 = _get_rkcrc32_tables()
    n = len(data)
    limit = n - (n & 3)
    mv = memoryview(data)[:limit]
    for (w,) in struct.iter_unpack(">I", mv):
        c = crc ^ w
        crc = t3[c >> 24] ^ t2[(c >> 16) & 0xFF] ^ t1[(c >> 8) & 0xFF] ^ t0[c & 0xFF]
    for j in range(limit, n):
        crc = ((crc << 8) ^ t0[(crc >> 24) ^ data[j]]) & 0xFFFFFFFF
    return crc


def verify_partition_crc(f: BinaryIO, p: PartitionEntry) -> Optional[bool]:
    if p.crc32 is None:
        return None
    crc = 0
    f.seek(p.offset)
    rem = p.size
    while rem > 0:
        chunk = f.read(min(1024 * 1024, rem))
        if not chunk:
            break
        crc = rkcrc32_update(crc, chunk)
        rem -= len(chunk)
    return crc == p.crc32


def cmd_info(args: argparse.Namespace) -> int:
    img = Path(args.image)
    fsize = img.stat().st_size
    with img.open("rb") as f:
        info = inspect_container(f, fsize)
        crc_results: Dict[str, Optional[bool]] = {}
        if args.verify_crc:
            for p in info.partitions:
                crc_results[p.name] = verify_partition_crc(f, p)

    if args.json:
        payload = {
            "kind": info.kind,
            "file_size": info.file_size,
            "timestamp": info.timestamp,
            "metadata": info.metadata,
            "partitions": [
                {
                    **asdict(p),
                    "crc_ok": crc_results.get(p.name),
                }
                for p in info.partitions
            ],
        }
        print(json.dumps(payload, indent=2, ensure_ascii=False))
        return 0 if all(v is not False for v in crc_results.values()) else 2

    print(f"Image:     {img} ({fmt_size(info.file_size)}, {info.file_size} bytes)")
    print(f"Container: {info.kind}" + (f"  [built {info.timestamp}]" if info.timestamp else ""))
    if info.metadata:
        print("Metadata:  " + ", ".join(f"{k}={v}" for k, v in info.metadata.items()))
    print()
    print(f"{'Partition':16s} {'File':24s} {'Offset':>12s} {'Size':>12s} {'Type':10s} {'CRC32':10s}")
    print("-" * 92)
    any_bad = False
    for p in info.partitions:
        crc_s = f"0x{p.crc32:08x}" if p.crc32 is not None else "-"
        if args.verify_crc and p.name in crc_results and crc_results[p.name] is not None:
            ok = crc_results[p.name]
            crc_s += " OK" if ok else " BAD"
            if not ok:
                any_bad = True
        print(f"{p.name:16s} {p.file_name:24s} 0x{p.offset:010x} {p.size:12d} {p.fs_type:10s} {crc_s}")
    return 2 if any_bad else 0


def cmd_extract_part(args: argparse.Namespace) -> int:
    img = Path(args.image)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    with img.open("rb") as f:
        info = inspect_container(f, img.stat().st_size)
        targets = info.partitions if args.all else [select_partition(info, args.part, tuple())]
        for p in targets:
            out_name = p.file_name or f"{p.name}.bin"
            # sanitize basename in case RKAF path includes directories
            out_path = out_dir / os.path.basename(out_name)
            f.seek(p.offset)
            rem = p.size
            with out_path.open("wb") as wf:
                while rem > 0:
                    chunk = f.read(min(4 * 1024 * 1024, rem))
                    if not chunk:
                        break
                    wf.write(chunk)
                    rem -= len(chunk)
            print(f"[+] Extracted {p.name} -> {out_path} ({p.size} bytes, {p.fs_type})")
    return 0


def _fmt_mtime(mtime: int) -> str:
    if mtime <= 0 or mtime > 32503680000:
        return "1970-01-01 00:00"
    return datetime.datetime.fromtimestamp(mtime, datetime.timezone.utc).strftime("%Y-%m-%d %H:%M")


def cmd_ls(args: argparse.Namespace) -> int:
    img = Path(args.image)
    with img.open("rb") as f:
        info = inspect_container(f, img.stat().st_size)
        part = select_partition(info, args.part, ("ext4", "erofs"))
        fs = open_fs_reader(f, part)
        hit = fs.lookup(args.path or "/", follow_symlinks=True)
        if hit is None:
            print(f"ls: cannot access '{args.path}': No such file or directory", file=sys.stderr)
            return 1
        nid, st = hit
        if not st.is_dir:
            if args.long:
                print(f"{mode_to_str(st.mode)} {st.size:10d} {_fmt_mtime(st.mtime)} {args.path}")
            else:
                print(args.path)
            return 0
        for name, dnid, dst in sorted(fs.list_dir(nid), key=lambda x: x[0]):
            if args.long:
                suffix = f" -> {fs.read_file(dnid).decode('utf-8', 'replace')}" if dst.is_link else ""
                print(f"{mode_to_str(dst.mode)} {dst.size:10d} {_fmt_mtime(dst.mtime)} {name}{suffix}")
            else:
                print(name)
    return 0


def cmd_cat(args: argparse.Namespace) -> int:
    img = Path(args.image)
    with img.open("rb") as f:
        info = inspect_container(f, img.stat().st_size)
        part = select_partition(info, args.part, ("ext4", "erofs"))
        fs = open_fs_reader(f, part)
        hit = fs.lookup(args.path, follow_symlinks=True)
        if hit is None:
            print(f"cat: '{args.path}': No such file or directory", file=sys.stderr)
            return 1
        nid, st = hit
        if st.is_dir:
            print(f"cat: '{args.path}': Is a directory", file=sys.stderr)
            return 1
        sys.stdout.buffer.write(fs.read_file(nid))
    return 0


def _write_extracted_node(fs, guest_path: str, nid: int, st: FsStat, out_dir: Path, flat: bool, deref: bool) -> int:
    rel = os.path.basename(guest_path.rstrip("/")) if flat else guest_path.lstrip("/")
    if not rel:
        rel = "root"
    dest = out_dir / rel
    if st.is_dir:
        if flat:
            count = 0
            for name, dnid, _dst in sorted(fs.list_dir(nid), key=lambda x: x[0]):
                sub_path = posixpath.join(guest_path.rstrip("/"), name)
                hit = fs.lookup(sub_path, follow_symlinks=deref)
                if hit is not None:
                    count += _write_extracted_node(fs, sub_path, hit[0], hit[1], out_dir, flat=True, deref=deref)
            return count
        dest.mkdir(parents=True, exist_ok=True)
        count = 0
        for name, dnid, dst in sorted(fs.list_dir(nid), key=lambda x: x[0]):
            sub_path = posixpath.join(guest_path.rstrip("/"), name)
            sub_hit = fs.lookup(sub_path, follow_symlinks=True) if (deref and dst.is_link) else (dnid, dst)
            if sub_hit is not None:
                count += _write_extracted_node(fs, sub_path, sub_hit[0], sub_hit[1], out_dir, flat=False, deref=deref)
        return count

    if st.is_link and not deref:
        dest.parent.mkdir(parents=True, exist_ok=True)
        target = fs.read_file(nid).decode("utf-8", "replace")
        if dest.is_symlink() or dest.exists():
            dest.unlink()
        os.symlink(target, dest)
        return 1

    if st.is_reg or (st.is_link and deref):
        if st.is_link and deref:
            resolved = fs.lookup(guest_path, follow_symlinks=True)
            if resolved is None:
                return 0
            nid, st = resolved
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(fs.read_file(nid))
        os.chmod(dest, (st.mode & 0o777) or 0o644)
        return 1
    return 0


def _resolve_glob_paths(fs, pattern: str, follow_symlinks: bool) -> List[str]:
    if not any(ch in pattern for ch in "*?["):
        return [pattern]
    parent = posixpath.dirname(pattern.rstrip("/")) or "/"
    base_pat = posixpath.basename(pattern.rstrip("/"))
    if any(ch in parent for ch in "*?["):
        raise ValueError(f"Wildcards only supported in the final path segment: {pattern}")
    hit = fs.lookup(parent, follow_symlinks=True)
    if hit is None or not hit[1].is_dir:
        return []
    matched = []
    for name, _dnid, _dst in sorted(fs.list_dir(hit[0]), key=lambda x: x[0]):
        if fnmatch.fnmatch(name, base_pat):
            matched.append(posixpath.join(parent, name))
    return matched


def cmd_extract(args: argparse.Namespace) -> int:
    img = Path(args.image)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    total = 0
    with img.open("rb") as f:
        info = inspect_container(f, img.stat().st_size)
        part = select_partition(info, args.part, ("ext4", "erofs"))
        fs = open_fs_reader(f, part)
        for pat in args.paths:
            targets = _resolve_glob_paths(fs, pat, follow_symlinks=args.dereference)
            if not targets:
                print(f"extract: '{pat}': No match", file=sys.stderr)
                return 1
            for gp in targets:
                hit = fs.lookup(gp, follow_symlinks=args.dereference)
                if hit is None:
                    print(f"extract: '{gp}': No such file or directory", file=sys.stderr)
                    return 1
                total += _write_extracted_node(
                    fs, gp, hit[0], hit[1], out_dir, flat=args.flat, deref=args.dereference
                )
    print(f"[+] Extracted {total} file(s) from {img.name}:{part.name} -> {out_dir}")
    return 0


def _slugify(text: str) -> str:
    out = []
    for ch in text:
        if ch.isalnum() or ch in ("-", "_"):
            out.append(ch)
        else:
            out.append("_")
    res = "".join(out).strip("_")
    while "__" in res:
        res = res.replace("__", "_")
    return res[:64] or "fdt"


def cmd_extract_dtb(args: argparse.Namespace) -> int:
    img = Path(args.image)
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    with img.open("rb") as f:
        info = inspect_container(f, img.stat().st_size)
        part = select_partition(info, args.part, ("fit/dtb",))
        f.seek(part.offset)
        blob = f.read(part.size)

    fdts = scan_fdts(blob)
    if not fdts:
        print(f"extract-dtb: no FDT/DTB found in partition '{part.name}'", file=sys.stderr)
        return 1

    saved = 0
    for idx, (rel_off, sub, props) in enumerate(fdts):
        is_fit_container = "description" in props and "model" not in props
        if is_fit_container and not args.include_fit:
            print(f"  [FIT] @ +0x{rel_off:x} ({len(sub)} B): {props.get('description', '')}")
            continue
        label = props.get("model") or props.get("description") or f"fdt_{idx}"
        slug = _slugify(label)
        ext = ".itb" if is_fit_container else ".dtb"
        out_path = out_dir / f"{idx:02d}_{slug}{ext}"
        out_path.write_bytes(sub)
        saved += 1
        compat = props.get("compatible", "")
        print(f"  [DTB] @ +0x{rel_off:x} -> {out_path.name} ({len(sub)} B) model={label!r} compat={compat!r}")
        if args.dts and not is_fit_container:
            dts_path = out_path.with_suffix(".dts")
            r = subprocess.run(["dtc", "-q", "-I", "dtb", "-O", "dts", "-o", str(dts_path), str(out_path)])
            if r.returncode != 0:
                print(f"    [!] dtc failed for {out_path.name}", file=sys.stderr)
    print(f"[+] Extracted {saved} DTB file(s) from {img.name}:{part.name} -> {out_dir}")
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description="Inspect and extract files/partitions/DTBs from Youdao/Rockchip OTA & filesystem images without mounting."
    )
    sub = p.add_subparsers(dest="cmd", required=True)

    sp_info = sub.add_parser("info", help="List container header and partition table")
    sp_info.add_argument("image", help="Path to OTA or partition image")
    sp_info.add_argument("--verify-crc", action="store_true", help="Verify partition CRC32 checksums (YDIH)")
    sp_info.add_argument("--json", action="store_true", help="Output JSON")
    sp_info.set_defaults(func=cmd_info)

    sp_part = sub.add_parser("extract-part", help="Extract raw partition image(s)")
    sp_part.add_argument("image", help="Path to OTA image")
    sp_part.add_argument("part", nargs="?", help="Partition name (required unless --all)")
    sp_part.add_argument("--all", action="store_true", help="Extract all partitions")
    sp_part.add_argument("-o", "--out-dir", required=True, help="Output directory")
    sp_part.set_defaults(func=cmd_extract_part)

    sp_ls = sub.add_parser("ls", help="List directory or file in rootfs partition (ext4/erofs)")
    sp_ls.add_argument("image", help="Path to OTA or filesystem image")
    sp_ls.add_argument("path", nargs="?", default="/", help="Guest path (default: /)")
    sp_ls.add_argument("-l", "--long", action="store_true", help="Long listing with mode, size, and symlink target")
    sp_ls.add_argument("--part", help="Partition name override (default: auto-detect system_a/rootfs)")
    sp_ls.set_defaults(func=cmd_ls)

    sp_cat = sub.add_parser("cat", help="Write guest file contents to stdout")
    sp_cat.add_argument("image", help="Path to OTA or filesystem image")
    sp_cat.add_argument("path", help="Guest file path")
    sp_cat.add_argument("--part", help="Partition name override")
    sp_cat.set_defaults(func=cmd_cat)

    sp_ext = sub.add_parser("extract", help="Extract file(s), directories, or trailing globs from ext4/erofs")
    sp_ext.add_argument("image", help="Path to OTA or filesystem image")
    sp_ext.add_argument("paths", nargs="+", help="Guest path(s) or trailing glob(s), e.g. /lib/libc.so*")
    sp_ext.add_argument("-o", "--out-dir", required=True, help="Output directory")
    sp_ext.add_argument("--part", help="Partition name override")
    sp_ext.add_argument("--flat", action="store_true", help="Write files directly into -o without recreating guest dirs")
    sp_ext.add_argument("-L", "--dereference", action="store_true", help="Dereference symlinks and copy target file data")
    sp_ext.set_defaults(func=cmd_extract)

    sp_dtb = sub.add_parser("extract-dtb", help="Extract embedded DTBs from FIT boot/recovery partitions")
    sp_dtb.add_argument("image", help="Path to OTA or boot FIT image")
    sp_dtb.add_argument("-o", "--out-dir", required=True, help="Output directory")
    sp_dtb.add_argument("--part", help="Partition name override (default: boot_a/boot)")
    sp_dtb.add_argument("--dts", action="store_true", help="Also decompile .dtb -> .dts using dtc")
    sp_dtb.add_argument("--include-fit", action="store_true", help="Also write outer FIT .itb wrapper")
    sp_dtb.set_defaults(func=cmd_extract_dtb)

    return p


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    if args.cmd == "extract-part" and not args.all and not args.part:
        parser.error("extract-part requires a partition name or --all")
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main())
