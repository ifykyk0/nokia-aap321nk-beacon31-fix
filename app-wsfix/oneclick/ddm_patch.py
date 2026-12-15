#!/usr/bin/env python3
"""In-memory `ddm` patcher for the Nokia AAP321NK app-sync fix.

The one-click installer downloads the router's own /usr/bin/ddm, patches the
copy here on the PC, verifies the result against a known MD5, and only then
uploads it.  Refusing to patch an unknown build is the safety property that
matters: a wrong `ddm` would stop the app backend (and, in the worst case, the
web UI) from starting.

Supported builds are listed in :data:`BUILDS`.  Each entry carries the exact
instruction patch sites for that build, so a new firmware only needs its own
verified offsets instead of a guessed pattern.

Patch 1 — SSID-table ABI fix (getAllSSIDInfo).  Retargets four loads from
``[fp,#-0x14]`` (buffer+0x3FC, 12-entry layout) to ``[fp,#-0x168]``
(buffer+0x2A8, the 8-entry layout that the shipped libnal.so fills).

Patch 2 — Beacon 3.1 model-name fix (meshctl_getModelName), available only on
the tested build.  Makes the app show the Beacon tower icon instead of a
generic device.  Builds without verified model-name offsets get the SSID fix
only, which is what Connected/Map need.
"""

from __future__ import annotations

import hashlib
import struct

# -- tested build -----------------------------------------------------------
ORIGINAL_MD5 = "eecae9adc8185a86e0b291b68253c305"
SSID_ONLY_MD5 = "6a522bd39000d8640d0d88da7ed2ecf8"
PATCHED_MD5 = "cb8c9de269b5557ada155ad8d1daa3ae"

# SSID-table ABI patch: offset -> (original_word, patched_word)
SSID_PATCHES = {
    0x225E4: (0xE51B5014, 0xE51B5168),  # ldr r5,[fp,#-0x14] -> [fp,#-0x168]
    0x22600: (0xE51B3014, 0xE51B3168),  # ldr r3,[fp,#-0x14] -> [fp,#-0x168]
    0x227A0: (0xE51B3014, 0xE51B3168),  # ldr r3,[fp,#-0x14] -> [fp,#-0x168]
    0x227B0: (0xE51B2014, 0xE51B2168),  # ldr r2,[fp,#-0x14] -> [fp,#-0x168]
}

# Beacon 3.1 string in an unused .rodata zero gap.
BEACON_STR_VA = 0x0A2BE8
BEACON_STR_BYTES = b"Beacon 3.1\x00"

# meshctl_getModelName (0x77324) patch: offset -> (original_word, patched_word)
MODEL_PATCHES = {
    # Gateway path: skip nalLogDebug, load PC-relative "Beacon 3.1"
    0x773E4: (0xE59F33D0, 0xEA000009),  # b 0x77410
    0x77408: (0xE08F0000, 0x0002B7C0),  # lit: 0x0a2be8 - (0x77420 + 8)
    0x7741C: (0xE59F3398, 0xE51F101C),  # ldr r1, [pc, #-0x1c] (@ 0x77408)
    0x77420: (0xE7943003, 0xE08F1001),  # add r1, pc, r1
    0x77424: (0xE28310DB, 0xE1A00000),  # nop

    # Extender path: skip nalLogDebug, check for "" or "AAP*" -> jump to 0x77784
    0x776A8: (0xE51B3014, 0xEA00000F),  # b 0x776ec
    0x776E4: (0xE08F0000, 0x0002B454),  # lit: 0x0a2be8 - (0x7778c + 8)
    0x7771C: (0xE51B3014, 0xE51B001C),  # ldr r0, [fp, #-0x1c]
    0x77720: (0xE3A02F96, 0xE5D03000),  # ldrb r3, [r0]
    0x77724: (0xE0030392, 0xE3530000),  # cmp r3, #0
    0x77728: (0xE2833E1D, 0x0A000015),  # beq 0x77784
    0x7772C: (0xE59F209C, 0xE3530041),  # cmp r3, #'A'
    0x77730: (0xE7942002, 0x1A000008),  # bne 0x77758
    0x77734: (0xE0833002, 0xE5D03001),  # ldrb r3, [r0, #1]
    0x77738: (0xE58D3000, 0xE3530041),  # cmp r3, #'A'
    0x7773C: (0xE51B301C, 0x1A000005),  # bne 0x77758
    0x77740: (0xE59F20B4, 0xE5D03002),  # ldrb r3, [r0, #2]
    0x77744: (0xE08F2002, 0xE3530050),  # cmp r3, #'P'
    0x77748: (0xE30019DF, 0x0A00000D),  # beq 0x77784
    0x7774C: (0xE59F00AC, 0xE1A00000),  # nop
    0x77750: (0xE08F0000, 0xE1A00000),  # nop
    0x77754: (0xEBFE63C3, 0xE1A00000),  # nop

    # Not-found / AAP rewrite target: strncpy(output, "Beacon 3.1", outlen-1)
    0x77784: (0xE51B3018, 0xE51B001C),  # ldr r0, [fp, #-0x1c]
    0x77788: (0xE59F2078, 0xE51F10AC),  # ldr r1, [pc, #-0xac] (@ 0x776e4)
    0x7778C: (0xE08F2002, 0xE08F1001),  # add r1, pc, r1
    0x77790: (0xE30019E8, 0xE51B2020),  # ldr r2, [fp, #-0x20]
    0x77794: (0xE59F0070, 0xE2422001),  # sub r2, r2, #1
    0x77798: (0xE08F0000, 0xEBFE63B8),  # bl 0x10680 (strncpy)
    0x7779C: (0xEBFE65EE, 0xE3A03000),  # mov r3, #0
    0x777A0: (0xE3E03000, 0xE1A00000),  # nop
}

# -- second verified build: AAP321NK 6.4, ddm 353a36d8... -------------------
# Same getAllSSIDInfo function, shifted +0x40.  Words and surrounding code were
# checked instruction-for-instruction against the tested build before adding.
NEW_ORIGINAL_MD5 = "353a36d8f1e9662be8800bea7bf72598"
NEW_PATCHED_MD5 = "8d31ad2a0a481bd007c77901f571bd17"
NEW_SSID_PATCHES = {
    0x22624: (0xE51B5014, 0xE51B5168),  # ldr r5,[fp,#-0x14] -> [fp,#-0x168]
    0x22640: (0xE51B3014, 0xE51B3168),  # ldr r3,[fp,#-0x14] -> [fp,#-0x168]
    0x227E0: (0xE51B3014, 0xE51B3168),  # ldr r3,[fp,#-0x14] -> [fp,#-0x168]
    0x227F0: (0xE51B2014, 0xE51B2168),  # ldr r2,[fp,#-0x14] -> [fp,#-0x168]
}

BUILDS = {
    ORIGINAL_MD5: {
        "label": "AAP321NK 6.4 (tested build)",
        "ssid": SSID_PATCHES,
        "model": MODEL_PATCHES,
        "ssid_only_md5": SSID_ONLY_MD5,
        "full_md5": PATCHED_MD5,
    },
    NEW_ORIGINAL_MD5: {
        "label": "AAP321NK 6.4 (build 353a36d8)",
        "ssid": NEW_SSID_PATCHES,
        "model": None,
        "ssid_only_md5": NEW_PATCHED_MD5,
        "full_md5": NEW_PATCHED_MD5,
    },
}

SUPPORTED_ORIGINALS = tuple(BUILDS)
PATCHED_MD5S = frozenset(
    {b["ssid_only_md5"] for b in BUILDS.values()}
    | {b["full_md5"] for b in BUILDS.values()}
)


class PatchError(Exception):
    """The input is not a supported AAP321NK ddm build (or is corrupt)."""


def _md5(data: bytes) -> str:
    return hashlib.md5(data).hexdigest()


def is_original(digest: str) -> bool:
    return digest in BUILDS


def is_patched(digest: str) -> bool:
    return digest in PATCHED_MD5S


def describe_supported() -> str:
    return ", ".join("%s (%s)" % (md5, BUILDS[md5]["label"])
                     for md5 in SUPPORTED_ORIGINALS)


def _verify_and_apply(data: bytearray, patches: dict, label: str) -> None:
    for off, (orig, new) in patches.items():
        if off + 4 > len(data):
            raise PatchError("file too small for %s offset 0x%x" % (label, off))
        word = struct.unpack_from("<I", data, off)[0]
        if word not in (orig, new):
            raise PatchError(
                "%s offset 0x%x: expected 0x%08X, found 0x%08X -- this is "
                "not the expected ddm build" % (label, off, orig, word))
    for off, (_orig, new) in patches.items():
        struct.pack_into("<I", data, off, new)


def patch_bytes(data: bytes, ssid_only: bool = False) -> tuple[bytes, str]:
    """Return (patched_bytes, status).

    status is one of:
      ``already-patched`` - input already has the requested patch(es)
      ``patched-ssid``    - SSID-only patch applied
      ``patched-full``    - SSID + Beacon 3.1 patch applied

    Raises :class:`PatchError` for an unknown or corrupt build.
    """
    digest = _md5(data)
    if digest in PATCHED_MD5S:
        return data, "already-patched"
    if digest not in BUILDS:
        raise PatchError(
            "unknown ddm build %s; supported originals: %s"
            % (digest, describe_supported()))

    build = BUILDS[digest]
    apply_model = (not ssid_only) and build["model"] is not None
    want_md5 = build["full_md5"] if apply_model else build["ssid_only_md5"]

    buf = bytearray(data)
    _verify_and_apply(buf, build["ssid"], "ssid-abi")

    if apply_model:
        cur = bytes(buf[BEACON_STR_VA:BEACON_STR_VA + len(BEACON_STR_BYTES)])
        if cur not in (b"\x00" * len(BEACON_STR_BYTES), BEACON_STR_BYTES):
            raise PatchError(
                ".rodata gap at 0x%x is not empty: %r"
                % (BEACON_STR_VA, cur))
        _verify_and_apply(buf, build["model"], "beacon-3.1")
        buf[BEACON_STR_VA:BEACON_STR_VA + len(BEACON_STR_BYTES)] = \
            BEACON_STR_BYTES

    out = bytes(buf)
    out_md5 = _md5(out)
    if out_md5 != want_md5:
        raise PatchError(
            "patched md5 %s != known %s (offsets matched but the build "
            "differs elsewhere); refusing to install" % (out_md5, want_md5))
    if apply_model:
        return out, "patched-full"
    return out, "patched-ssid"
