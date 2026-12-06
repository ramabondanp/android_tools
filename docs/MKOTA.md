# `mkota` User Guide

`mkota` packages extracted Android partition images into a recovery-flashable A/B ROM ZIP (compatible with TWRP, OrangeFox, and other custom recoveries that include `lptools`).

It automatically:

- Compresses dynamic `super` partitions with `zstd` (stored without double-compression inside the ZIP).
- Bundles the prebuilt ARM64 `zstd` binary (`bin/zstd-arm64`) for fast on-device decompression.
- Generates a POSIX `/sbin/sh` `META-INF/com/google/android/update-binary` installer script tailored to the exact images present in your working directory.

---

## Requirements

### Host Machine (Linux `x86_64`)
- `bash`
- `zip`
- `stat` and `mktemp` (standard coreutils)
- `zstd` (automatically uses `zstd` from `PATH`, or falls back to the bundled `bin/zstd`)

### Target Device
- ARM64 Android A/B device with dynamic (`super`) partitions
- Custom recovery (TWRP / OrangeFox / PBRP) with `lptools` available

---

## Step-by-Step Tutorial

### 1. Add the tools to your `PATH`

From the root of this repository:

```bash
export PATH="$PWD/bin:$PATH"
```

### 2. Prepare your working directory (`work_dir`)

Create a folder containing the **raw** `.img` files you want to include in the flashable ZIP.

#### Option A: Extract from an OTA `payload.bin` or OTA `.zip`

```bash
mkdir -p ~/rom-work
payload-extract extract /path/to/ota.zip -o ~/rom-work
```

#### Option B: Unpack an existing `super.img`

If your `super.img` is an Android sparse image, convert it to raw first, then unpack its logical partitions:

```bash
mkdir -p ~/rom-work
simg2img super.img super.raw.img
lpunpack super.raw.img ~/rom-work
```

> **Important:** All dynamic partition images (`system.img`, `vendor.img`, `product.img`, etc.) must be **raw** images, not sparse images. `mkota` records each image's uncompressed byte size in `update-binary` for `lptools create`.

Verify your `work_dir` contains `.img` files directly at the top level (no nested subfolders):

```text
~/rom-work/
├── boot.img
├── dtbo.img
├── init_boot.img
├── lk.img
├── product.img
├── system.img
├── tr_mi.img
├── vbmeta.img
└── vendor.img
```

Only the `.img` files present in `work_dir` are packaged and flashed. You can build:
- A **full ROM** (firmware + boot/system + super partitions)
- A **system/super-only ROM** (e.g., `boot.img` + `system.img` + `vendor.img`)
- A **boot or firmware-only package** (e.g., `boot.img`, `dtbo.img`, `lk.img`)

### 3. Configure device metadata

`mkota` requires three metadata fields:

| Field | Purpose | Example |
| :--- | :--- | :--- |
| `DEVICE` | Display name shown in the recovery banner | `"Infinix GT 20 Pro"` |
| `FIRMWARE` | Build/version label shown in recovery and used as the output ZIP filename (`<FIRMWARE>-recovery-ab.zip`, must not contain `/`) | `"X6871-15.1.2.145SP02(OP001PF001AZ)"` |
| `CODENAME` | Device codename verified against `ro.product.device` / `ro.build.product` / `ro.product.name` before flashing | `"X6871"` |
| `VERIFY` *(optional)* | Post-flash verification mode: `critical` (default), `all`, or `none` | `"critical"` |
| `FULL_SUPER` *(optional)* | Set to `1` (or pass `--full-super`) for full ROM packages: auto-removes extra/custom logical partitions when space is tight and auto-recreates `super` via `lpmake` if shrunk/corrupt (zero prompts for end-users) | `1` |
| `SUPER_GROUP` *(optional)* | Fallback dynamic partition group name when `--full-super` recreates unreadable/corrupt `super` metadata (default: `main`) | `"transsion_dynamic_partitions"` |

You can provide these in any of three ways (precedence from highest to lowest: **CLI flags > `MKOTA_*` environment variables > config file**):

#### Using a config file (recommended for repeated builds)

Create `mkota.conf` in your current directory (or `bin/mkota.conf`, or `~/.config/mkota/config`):

```bash
cat <<'EOF' > mkota.conf
DEVICE="Infinix GT 20 Pro"
FIRMWARE="X6871-15.1.2.145SP02(OP001PF001AZ)"
CODENAME="X6871"
EOF
```

You can also point to a config file anywhere with `--config /path/to/my.conf` (or `MKOTA_CONFIG=/path/to/my.conf`).

#### Using CLI flags (one-off builds or overriding a config file)

```bash
mkota --device "Infinix GT 20 Pro" \
      --firmware "X6871-15.1.2.145SP02(OP001PF001AZ)" \
      --codename "X6871" \
      ~/rom-work /tmp/mkota
```

Both `--flag value` and `--flag=value` syntax are supported.

#### Using environment variables

```bash
MKOTA_DEVICE="Infinix GT 20 Pro" \
MKOTA_FIRMWARE="X6871-15.1.2.145SP02(OP001PF001AZ)" \
MKOTA_CODENAME="X6871" \
mkota ~/rom-work /tmp/mkota
```

#### Post-flash verification (`--verify`)

By default, `mkota` embeds post-flash verification into `update-binary`. You can choose the mode via `--verify <mode>`, `MKOTA_VERIFY`, or `VERIFY` in `mkota.conf`:

| Mode | What it verifies on-device | Speed |
| :--- | :--- | :--- |
| `critical` *(default)* | Full SHA-256 on all firmware & boot/vbmeta partitions (`_a` and `_b`), plus block-device mapping & size check (`blockdev --getsize64`) on all super partitions | Fast (~1–2s) |
| `all` | Full SHA-256 on **every** flashed partition, including all super partitions (`system`, `vendor`, `product`, `tr_*`) | Slower (~15–30s) |
| `none` | Skips post-flash verification | Instant |

Example:

```bash
mkota --verify=all ~/rom-work /tmp/mkota
```

#### Full-super mode (`--full-super`)

By default, `mkota` never deletes logical partitions outside the ZIP (safe for partial updates like `system`-only packages). When building a **full ROM** package that replaces all dynamic partitions, pass `--full-super` (or set `FULL_SUPER=1` in `mkota.conf` / `MKOTA_FULL_SUPER=1`):

```bash
mkota --full-super --super-group transsion_dynamic_partitions ~/rom-work /tmp/mkota
```

In `--full-super` mode, recovery flashing stays completely unattended (no extra volume-key prompts):
- Automatically removes leftover/custom logical partitions from previous ROMs if space is tight.
- Automatically recreates `super` LP metadata at full raw `super` capacity using `lpmake` (either from recovery `$PATH` or automatically bundled from `bin/lpmake-arm64` if present) when `super` is corrupted or was previously flashed with a smaller `super.img` that cannot fit the ROM. If `lpmake` is unavailable, it still aborts cleanly before any writes.

### 4. Preview the generated `update-binary` (optional)

Before spending time compressing gigabytes of images, you can inspect the exact installer script `mkota` will generate:

```bash
mkota --print-update-binary ~/rom-work
```

Check that all expected partitions, sizes, and metadata appear in the output.

### 5. Build the flashable ROM ZIP

Run `mkota` with your `work_dir` and a temporary staging directory (`tmp_dir`):

```bash
mkota ~/rom-work /tmp/mkota
```

> **Tip:** `mkota` creates a private `mkota.XXXXXX` staging directory inside `tmp_dir` and cleans it up automatically on exit or `Ctrl+C`, so passing an existing directory like `/tmp` is safe—pre-existing files will not be touched or zipped. Make sure `tmp_dir` has enough free space to hold the compressed `.img.zst` files (if `/tmp` is a small RAM-backed `tmpfs`, pass a directory on disk such as `~/mkota-tmp` instead).

When complete, the flashable package is written atomically to:

```text
<work_dir>/<FIRMWARE>-recovery-ab.zip
```

Inside the ZIP:

```text
<FIRMWARE>-recovery-ab.zip
├── META-INF/
│   ├── com/google/android/update-binary
│   ├── zstd
│   └── lpmake              (optional, bundled with --full-super if bin/lpmake-arm64 exists)
├── firmware/
│   └── <firmware>.img
├── <boot/system>.img
└── <super_partition>.img.zst
```

### 6. Flash on your device

1. Copy `<FIRMWARE>-recovery-ab.zip` to your device (internal storage, SD card, USB OTG, or ADB sideload).
2. Boot into TWRP / OrangeFox recovery.
3. Install the ZIP as usual.

#### What happens during installation on the device

```mermaid
flowchart TD
    Start(["Start recovery ZIP install"]) --> Banner["print_banner"]
    Banner --> DevCheck{"check_device: CODENAME matches?"}
    DevCheck -- "No: Vol-" --> Abort0(["Abort (0 writes)"])
    DevCheck -- "No: Vol+ override" --> Slot
    DevCheck -- "Yes" --> Slot{"detect_boot_slot: _a or _b?"}
    Slot -- "Unknown" --> Abort0
    Slot -- "Valid (_a / _b)" --> PreflightAB

    subgraph Preflight ["1. Read-Only Pre-Flight Checks (0 writes to device)"]
        PreflightAB{"check_block_devices_ab: all _a and _b targets exist?"}
        PreflightAB -- "Missing" --> AbortPF(["Abort (0 writes)"])
        PreflightAB -- "OK" --> HasSuper{"ZIP contains super partitions?"}
        HasSuper -- "Yes" --> RawCheck{"Raw super >= required size?"}
        RawCheck -- "No" --> AbortPF
        RawCheck -- "Yes" --> LPCheck{"LP metadata readable and fits?"}
        LPCheck -- "Fits (or shrunk but fits with warning)" --> SpaceCheck{"Free space >= required?"}
        LPCheck -- "Corrupt or shrunk and does not fit" --> FullRecreate{"--full-super and lpmake available?"}
        FullRecreate -- "Yes" --> MarkRecreate["Schedule lpmake super recreate"]
        FullRecreate -- "No" --> AbortPF
        SpaceCheck -- "Yes" --> GroupCheck["Check group max size (schedule unlimited-group if tight)"]
        SpaceCheck -- "No: insufficient free space" --> FullExtra{"--full-super enabled?"}
        FullExtra -- "Yes: extra LP reclaimable" --> MarkExtra["Schedule auto-remove extra/custom partitions"]
        FullExtra -- "Yes: lpmake fallback" --> MarkRecreate
        FullExtra -- "No" --> AbortPF
        MarkExtra --> GroupCheck
    end

    HasSuper -- "No (firmware/boot only)" --> FlashFW
    MarkRecreate --> Setup
    GroupCheck --> Setup

    subgraph SuperAlloc ["2. Super Preparation & Allocation (before firmware/boot)"]
        Setup["extract_zstd + unmount_partitions"] --> PrepMode{"Recreate super scheduled?"}
        PrepMode -- "Yes" --> Recreate["lpmake super_empty.img -> write super"]
        PrepMode -- "No" --> ClearCow["lptools clear-cow (+ optional unlimited-group and extra LP removal)"]
        Recreate --> ClearTarget["clear_logical_partitions (_a and _b)"]
        ClearCow --> ClearTarget
        ClearTarget --> CreateLP["create_logical_partitions ($SLOT full size, $OTHER_SLOT 0 B)"]
    end

    CreateLP --> FlashFW

    subgraph FlashVerify ["3. Partition Flashing & Verification"]
        FlashFW["Flash firmware/*.img to both _a and _b (if present)"] --> FlashSys["Flash boot/system/*.img to both _a and _b (if present)"]
        FlashSys --> FlashSuper["Stream *.img.zst to /dev/block/mapper/*$SLOT + remap (if super)"]
        FlashSuper --> Verify{"--verify mode"}
        Verify -- "critical" --> VerCrit["SHA-256 on firmware/boot (_a and _b) + super size check"]
        Verify -- "all" --> VerAll["SHA-256 on all flashed partitions (including super)"]
        Verify -- "none" --> Cleanup
        VerCrit --> Cleanup["sync + EXIT trap cleanup (/tmp/META-INF/*)"]
        VerAll --> Cleanup
    end

    Cleanup --> Done(["Install Complete"])
```

1. **Device verification (`check_device`)**: Checks `CODENAME` against the device's build properties. If it does not match, recovery pauses and asks you to confirm with the hardware volume keys (**Volume `+`** = continue, **Volume `-`** = abort).
2. **Slot detection**: Detects the active A/B boot slot (`_a` or `_b`) and validates it before touching any partition.
3. **Read-only pre-flight checks** *(before any write operation)*:
   - Verifies all target A/B physical block devices (`_a` and `_b`) exist.
   - When super partitions are included, checks `lptools` / LP metadata health (`lptools free`), compares dynamic LP `super` capacity against raw `/dev/block/by-name/super` and the package's required size (warning if a smaller `super.img` still fits), detects tight dynamic partition group limits, and checks free space against extra/custom logical partitions.
   - In default mode, any unrecoverable space or metadata error aborts immediately before any writes (no confusing prompts). In `--full-super` mode, it automatically schedules removal of extra/custom logical partitions or `lpmake` super recreation (when `lpmake` is available).
4. **Super preparation & allocation** *(when super partitions are included — before flashing firmware/boot)*: Extracts `META-INF/zstd` to `/tmp`, unmounts logical partitions, and either recreates `super` LP metadata (`--full-super` when needed) or runs `lptools clear-cow`, optional `lptools unlimited-group`, and automatic removal of extra logical partitions (`--full-super`), then clears old target logical partitions on both slots, creates full-size partitions on `$SLOT`, and creates zero-size placeholder partitions on `$OTHER_SLOT`.
5. **Firmware flashing**: Flashes any included `firmware/*.img` files to **both** `_a` and `_b` slots.
6. **System & super flashing**: Flashes boot/system images (`boot`, `dtbo`, `vbmeta`, etc.) to both slots, streams zstd-compressed super partitions to `/dev/block/mapper/<partition>$SLOT`, and remaps the target slot for clean mounting.
7. **Post-flash verification** *(when `--verify` is `critical` or `all`)*: Flushes caches (`sync`, `drop_caches`, `blockdev --flushbufs`) and verifies flashed partitions against the exact byte size and SHA-256 hashes computed at build time.
8. **Sync & cleanup**: Flushes write buffers (`sync`) and removes `/tmp/META-INF/zstd` via an `EXIT` trap.

---

## Supported Partitions

`mkota` recognizes the following `.img` filenames inside `work_dir` (any other `.img` files are ignored):

- **Super partitions (zstd-compressed, flashed to active `$SLOT`):**
  `system`, `vendor`, `product`, `system_dlkm`, `system_ext`, `vendor_dlkm`, `odm_dlkm`, `odm`
- **Transsion / vendor-extension super partitions (zstd-compressed, flashed to active `$SLOT`):**
  `tr_carrier`, `tr_company`, `tr_mi`, `tr_overlayfs`, `tr_preload`, `tr_product`, `tr_region`, `tr_theme`, `tr_manifest`, `tr_misc`
- **System / boot partitions (uncompressed, flashed to both `_a` and `_b`):**
  `boot`, `dtbo`, `init_boot`, `vendor_boot`, `vbmeta`, `vbmeta_system`, `vbmeta_vendor`
- **Firmware partitions (uncompressed, stored in `firmware/`, flashed to both `_a` and `_b`):**
  `apusys`, `cam_vpu1`, `cam_vpu2`, `cam_vpu3`, `ccu`, `connsys_bt`, `dpm`, `gpueb`, `gz`, `lk`, `logo`, `mcf_ota`, `mcupm`, `md1img`, `mvpu_algo`, `pi_img`, `preloader_raw`, `scp`, `spmfw`, `sspm`, `tee`, `tkv`, `vcp`

---

## Troubleshooting

| Symptom | Likely Cause & Fix |
| :--- | :--- |
| `zip is required but not installed` | Install `zip` on your Linux host (e.g., `sudo apt install zip` or `sudo pacman -S zip`). |
| `No flashable partition images found` | Ensure `.img` files are directly inside `work_dir` (not inside a subdirectory) and match the supported partition names above. |
| Out of space during build when using `/tmp` | `/tmp` is often a RAM-backed `tmpfs`. Pass a disk directory for `tmp_dir` instead (e.g., `mkota ~/rom-work ~/mkota-tmp`). |
| `Target A/B block devices for <name> not found` in recovery | One of the firmware/system images in `work_dir` does not have both `_a` and `_b` block devices on your target device. Remove that `.img` from `work_dir` and rebuild. |
| `Error: Exit status ... There may be an issue with your super partition` in recovery | Caught during pre-flight before any writes: your `super` partition either has corrupted LP metadata, was previously flashed with a smaller `super.img` that cannot fit this package, or lacks enough space due to extra/custom logical partitions from another ROM. Flash stock `super.img` first and retry (or rebuild a full ROM ZIP with `--full-super`). |
| Device bootloops after flashing super partitions | Verify that your input `.img` files were **raw** images, not Android sparse images. Run `file system.img` on the host—if it says `Android sparse image`, convert it with `simg2img` before running `mkota`. |
