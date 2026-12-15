#!/usr/bin/env python3
"""Patch a copy of Nokia AAP321NK `ddm` for the Nokia WiFi app.

Two independent fixes are applied by default:

1. SSID-table ABI fix (`getAllSSIDInfo` @ 0x224cc):
   The shipped `libnal.so` fills an 8-entry SSID table and writes the element
   count at buffer+0x2A8.  This `ddm` build reads it at buffer+0x3FC (a 12-entry
   layout), so it always sees 0 SSIDs and marks every Wi-Fi client inactive.
   Four ARM load instructions are retargeted from [fp,#-0x14] to [fp,#-0x168].

2. Beacon 3.1 model-icon fix (`meshctl_getModelName` @ 0x77324):
   The mobile app does not recognize `"AAP321NK"` (it renders a generic fallback
   icon instead of the Beacon tower).  Stores `"Beacon 3.1\\0"` in an unused
   `.rodata` zero gap (`0x0a2be8`) and rewrites `meshctl_getModelName` so the
   gateway and `AAP*`/empty/offline extenders return `"Beacon 3.1"` in
   `MeshNetwork` and `MeshNodeAdded` WebSocket frames (preserving any non-AAP
   model such as `"Beacon 6"`).

Usage:
    python apply-ddm-patch.py [--ssid-only] ddm.orig ddm.patched

Supported originals:
    eecae9adc8185a86e0b291b68253c305  (SSID + Beacon 3.1 model name)
    353a36d8f1e9662be8800bea7bf72598  (SSID only; offsets verified from the
                                       same function shifted +0x40)

Exit codes:
    0  patched (or already patched) and written
    2  input is not the expected build (no changes written)
    1  usage / IO error
"""

import hashlib
import struct
import sys

EXPECTED_ORIGINAL_MD5 = "eecae9adc8185a86e0b291b68253c305"
EXPECTED_SSID_ONLY_MD5 = "6a522bd39000d8640d0d88da7ed2ecf8"
EXPECTED_PATCHED_MD5 = "cb8c9de269b5557ada155ad8d1daa3ae"

# Second verified build (same function, shifted +0x40).  No model-name patch
# was derived for it, so it always gets the SSID-only fix.
NEW_ORIGINAL_MD5 = "353a36d8f1e9662be8800bea7bf72598"
NEW_PATCHED_MD5 = "8d31ad2a0a481bd007c77901f571bd17"
NEW_SSID_PATCHES = {
    0x22624: (0xE51B5014, 0xE51B5168),
    0x22640: (0xE51B3014, 0xE51B3168),
    0x227E0: (0xE51B3014, 0xE51B3168),
    0x227F0: (0xE51B2014, 0xE51B2168),
}

# SSID-table ABI patch: offset -> (original_word, patched_word)
SSID_PATCHES = {
    0x225E4: (0xE51B5014, 0xE51B5168),  # ldr r5,[fp,#-0x14] -> [fp,#-0x168]
    0x22600: (0xE51B3014, 0xE51B3168),  # ldr r3,[fp,#-0x14] -> [fp,#-0x168]
    0x227A0: (0xE51B3014, 0xE51B3168),  # ldr r3,[fp,#-0x14] -> [fp,#-0x168]
    0x227B0: (0xE51B2014, 0xE51B2168),  # ldr r2,[fp,#-0x14] -> [fp,#-0x168]
}

# Beacon 3.1 string in .rodata zero gap (between "logy\0" at 0xa2be0 and 0xa2c44)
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

    # Not-found / AAP rewrite target: strncpy(output, "Beacon 3.1", outlen-1), return 0
    0x77784: (0xE51B3018, 0xE51B001C),  # ldr r0, [fp, #-0x1c]
    0x77788: (0xE59F2078, 0xE51F10AC),  # ldr r1, [pc, #-0xac] (@ 0x776e4)
    0x7778C: (0xE08F2002, 0xE08F1001),  # add r1, pc, r1
    0x77790: (0xE30019E8, 0xE51B2020),  # ldr r2, [fp, #-0x20]
    0x77794: (0xE59F0070, 0xE2422001),  # sub r2, r2, #1
    0x77798: (0xE08F0000, 0xEBFE63B8),  # bl 0x10680 (strncpy)
    0x7779C: (0xEBFE65EE, 0xE3A03000),  # mov r3, #0
    0x777A0: (0xE3E03000, 0xE1A00000),  # nop
}

BUILDS = {
    EXPECTED_ORIGINAL_MD5: {
        "label": "AAP321NK 6.4 (tested build)",
        "ssid": SSID_PATCHES,
        "model": MODEL_PATCHES,
        "ssid_only_md5": EXPECTED_SSID_ONLY_MD5,
        "full_md5": EXPECTED_PATCHED_MD5,
    },
    NEW_ORIGINAL_MD5: {
        "label": "AAP321NK 6.4 (build 353a36d8)",
        "ssid": NEW_SSID_PATCHES,
        "model": None,
        "ssid_only_md5": NEW_PATCHED_MD5,
        "full_md5": NEW_PATCHED_MD5,
    },
}
PATCHED_MD5S = {b["ssid_only_md5"] for b in BUILDS.values()} | {
    b["full_md5"] for b in BUILDS.values()
}


def md5(data: bytes) -> str:
    return hashlib.md5(data).hexdigest()


def verify_and_apply(data: bytearray, patches: dict[int, tuple[int, int]], label: str) -> int:
    for off, (orig, new) in patches.items():
        if off + 4 > len(data):
            print(f"ERROR: file too small for {label} offset 0x{off:x}")
            return 2
        word = struct.unpack_from("<I", data, off)[0]
        if word not in (orig, new):
            print(
                f"ERROR: {label} offset 0x{off:x}: expected 0x{orig:08X}, "
                f"found 0x{word:08X} -- this is not the expected ddm build."
            )
            print("No changes written.")
            return 2

    for off, (_orig, new) in patches.items():
        struct.pack_into("<I", data, off, new)
    return 0


def main() -> int:
    args = sys.argv[1:]
    ssid_only = False
    if args and args[0] == "--ssid-only":
        ssid_only = True
        args = args[1:]

    if len(args) != 2:
        print(__doc__.strip())
        return 1

    src, dst = args
    with open(src, "rb") as f:
        data = bytearray(f.read())

    digest = md5(data)
    print(f"input : {src}")
    print(f"md5   : {digest}")

    if digest in PATCHED_MD5S:
        print("already patched; nothing to do.")
        if src != dst:
            with open(dst, "wb") as f:
                f.write(data)
            print(f"copied to {dst}")
        return 0

    if digest not in BUILDS:
        print("ERROR: unsupported ddm build; supported originals:")
        for known, info in BUILDS.items():
            print(f"  {known}  {info['label']}")
        print("No changes written.")
        return 2

    build = BUILDS[digest]
    apply_model = (not ssid_only) and build["model"] is not None
    want_md5 = build["full_md5"] if apply_model else build["ssid_only_md5"]
    if not apply_model and not ssid_only:
        print("note  : no verified Beacon model-name patch for this build;")
        print("        applying the SSID-table fix only.")

    rc = verify_and_apply(data, build["ssid"], "ssid-abi")
    if rc != 0:
        return rc

    if apply_model:
        cur_str = bytes(data[BEACON_STR_VA:BEACON_STR_VA + len(BEACON_STR_BYTES)])
        if cur_str not in (b"\x00" * len(BEACON_STR_BYTES), BEACON_STR_BYTES):
            print(f"ERROR: .rodata gap at 0x{BEACON_STR_VA:x} is not empty: {cur_str!r}")
            print("No changes written.")
            return 2
        rc = verify_and_apply(data, build["model"], "beacon-3.1")
        if rc != 0:
            return rc
        data[BEACON_STR_VA:BEACON_STR_VA + len(BEACON_STR_BYTES)] = BEACON_STR_BYTES

    out = md5(data)
    if out != want_md5:
        print(f"ERROR: patched md5 {out} != known {want_md5}")
        print("(the offsets matched but the build differs elsewhere)")
        print("No changes written.")
        return 2

    with open(dst, "wb") as f:
        f.write(data)

    print(f"output: {dst}")
    print(f"md5   : {out}")
    print("patch applied: ssid-abi (4 words)"
          + (" + beacon-3.1 (meshctl_getModelName)" if apply_model else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main())
