# The `ddm` SSID-table ABI patch

This is the detailed version of failure layer 3. It explains the data layout,
how the four patch offsets were found, how to apply them safely, and how to
roll back.

> Applies to the `ddm` and `libnal.so` pair shipped on the tested `AAP321NK`
> firmware. A different firmware build may use different offsets — re-derive
> them (see [Re-deriving the patch](#re-deriving-the-patch)).

---

## The data layout

`ddm` builds an SSID table on the stack; the buffer is at `fp-0x410`.

Each entry is `0x55` bytes:

| Entry offset | Size | Field |
|---|---|---|
| `+0x00` | 1 | radio id |
| `+0x01` | 1 | index |
| `+0x12` | 32 | SSID name |
| `+0x33` | 16 | field A |
| `+0x44` | 16 | field B |

The layouts diverge at the **count**:

```text
                buffer+0x2A8            buffer+0x3FC
libnal.so  ->   count (8-entry)         (unused)
ddm        ->   (unused)                count (12-entry, product max)
```

`ddm_getProductMaxSSIDs()` returns **12**, so `ddm` clamps and reads from
`buffer+0x3FC`. `libnal` only ever fills **8** entries and writes the count at
`buffer+0x2A8`, so `ddm` reads `0`.

### What that does downstream

```text
total_ssids = 0
  -> interface type = 0 (invalid)
  -> ddm_createDeviceInfo: active = 0, interface = ""
  -> app filters the device out of "Connected"
```

---

## The four instructions

With `buffer = fp-0x410`:

- count `libnal` writes at `buffer+0x2A8` = `fp-0x410+0x2A8` = **`fp-0x168`**
- count `ddm` reads at `buffer+0x3FC` = `fp-0x410+0x3FC` = **`fp-0x14`**

So the fix is to change every `ldr <reg>,[fp,#-0x14]` that loads the count into
`ldr <reg>,[fp,#-0x168]`.

| Offset | Original word | Patched word | Decoded |
|---|---|---|---|
| `0x225e4` | `E51B5014` | `E51B5168` | `ldr r5, [fp, #-0x14]` → `ldr r5, [fp, #-0x168]` |
| `0x22600` | `E51B3014` | `E51B3168` | `ldr r3, [fp, #-0x14]` → `ldr r3, [fp, #-0x168]` |
| `0x227a0` | `E51B3014` | `E51B3168` | `ldr r3, [fp, #-0x14]` → `ldr r3, [fp, #-0x168]` |
| `0x227b0` | `E51B2014` | `E51B2168` | `ldr r2, [fp, #-0x14]` → `ldr r2, [fp, #-0x168]` |

All four live in `getAllSSIDInfo` (`0x224cc`). Nothing else is changed.

### Hashes

```text
original ddm           : eecae9adc8185a86e0b291b68253c305
patched  ddm (ssid)    : 6a522bd39000d8640d0d88da7ed2ecf8
patched  ddm (default) : cb8c9de269b5557ada155ad8d1daa3ae
```

### Second build: `353a36d8…`

A newer AAP321NK 6.4 unit shipped a `ddm` of the same size (`801004` bytes) with
the same `getAllSSIDInfo` function moved by `+0x40`. Disassembly and the four
instruction words match the table above exactly at the shifted offsets:

| Offset | Original word | Patched word | Decoded |
|---|---|---|---|
| `0x22624` | `E51B5014` | `E51B5168` | `ldr r5, [fp, #-0x14]` → `ldr r5, [fp, #-0x168]` |
| `0x22640` | `E51B3014` | `E51B3168` | `ldr r3, [fp, #-0x14]` → `ldr r3, [fp, #-0x168]` |
| `0x227e0` | `E51B3014` | `E51B3168` | `ldr r3, [fp, #-0x14]` → `ldr r3, [fp, #-0x168]` |
| `0x227f0` | `E51B2014` | `E51B2168` | `ldr r2, [fp, #-0x14]` → `ldr r2, [fp, #-0x168]` |

```text
original ddm           : 353a36d8f1e9662be8800bea7bf72598
patched  ddm (ssid)    : 8d31ad2a0a481bd007c77901f571bd17
```

No model-name offsets were derived for this build, so it gets the SSID fix only.
Both `scripts/apply-ddm-patch.py` and the one-click tool verify the original
words before writing and refuse any other build.

### Beacon 3.1 model-icon extension (`meshctl_getModelName` @ `0x77324`)

`scripts/apply-ddm-patch.py` also includes a PC-relative (`ET_DYN`-safe) patch
for `meshctl_getModelName` (`0x77324`) unless `--ssid-only` is passed:

- Stores `"Beacon 3.1\0"` in an unused `.rodata` zero gap at `0x0a2be8`.
- Gateway path (`0x773e4..0x77424`) returns `"Beacon 3.1"` in `MeshNetwork` /
  `MeshNodeAdded` JSON frames (`meshctl_info` itself is left untouched).
- Extender path (`0x7771c..0x777a0`) returns `"Beacon 3.1"` when the extender
  model is `""`, starts with `"AAP"`, or is offline/not found, while keeping
  any non-AAP model name intact.

---

## Apply it

### 1. Get the original binary

```sh
# on the router
scp root@<ROUTER_IP>:/usr/bin/ddm ./ddm.orig
md5sum ddm.orig        # expect eecae9adc8185a86e0b291b68253c305
```

### 2. Patch a copy (on your PC)

```sh
python scripts/apply-ddm-patch.py ddm.orig ddm.patched
```

The script:

- verifies all four original words are present at the expected offsets,
- refuses (non-zero exit) if the binary is not the expected build,
- writes the patched copy and prints old/new MD5.

### 3. Install on the router

```sh
scp ddm.patched root@<ROUTER_IP>:/configs/wsfix/ddm.patched
scp ddm.orig    root@<ROUTER_IP>:/configs/wsfix/ddm.orig     # keep for rollback

# on the router: apply now and restart ddm
cp /configs/wsfix/ddm.patched /usr/bin/ddm
chmod 755 /usr/bin/ddm
md5sum /usr/bin/ddm        # expect 6a522bd39000d8640d0d88da7ed2ecf8
kill $(pidof ddm) 2>/dev/null
start-stop-daemon -S -b -x /usr/bin/ddm
```

The persistent boot hook does steps 3 automatically on every boot — see
[`04-PERSISTENCE.md`](04-PERSISTENCE.md).

---

## Verify

```sh
# count is now 8, with real names
ddmcli show config info | grep -aE "total_ssids|ssidName"

# clients are typed and active
ddmcli get btree dump | grep -aiE "InterfaTy|OperSt|L2State" | head
```

Expect `total_ssids: 8`, `InterfaTy=802.11g`/`802.11ax`, `OperSt=L2C`/`L3C`,
`L2State=Authorized`.

---

## Why not patch `libnal.so`

`/lib/libnal.so` is linked by several vendor binaries. Changing its SSID entry
stride/count would fix `ddm` but could break any other consumer that expects the
shipped 8-entry layout. Patching `ddm` is local and reversible.

---

## Re-deriving the patch (different firmware)

If a firmware update ships a new `ddm`/`libnal.so` pair:

1. Confirm the mismatch still exists:
   - find `getAllSSIDInfo` and the offsets it reads (`ldr ... [fp,#-0x14]` near
     the count use),
   - find `nal_getSsidList` in `libnal.so` and the offset where it stores the
     count.
2. Compute `count_offset - buffer_offset` for both, and retarget the four loads.
3. Recompute the MD5s and update `scripts/apply-ddm-patch.py` and the hook's
   expected hash.

Tooling used originally: `capstone` (ARM disassembly) and `pyelftools` to map
`.rodata` string references and symbol addresses. A minimal disassembly harness
is in the shell history of the original session; the offsets and words above
are the important artifact.

---

## Rollback

```sh
cp /configs/wsfix/ddm.orig /usr/bin/ddm
md5sum /usr/bin/ddm        # expect eecae9adc8185a86e0b291b68253c305
kill $(pidof ddm) 2>/dev/null
start-stop-daemon -S -b -x /usr/bin/ddm
```

Or run `scripts/99-rollback.sh`.

---

## Caveats

- The patch is **build-specific**. Always verify the original hash first.
- A firmware upgrade may replace `/usr/bin/ddm`; the boot hook re-checks the MD5
  and re-applies the stored patch, but the stored patch is only valid for the
  matching build.
- Residual log lines such as `opermode update ,unable to get root node` and
  `SSID name is null` can still appear; they are cosmetic as long as client
  rows carry a real `interface` and `ssid`.
