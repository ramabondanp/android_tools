# `mkota` User Guide

`mkota` packages extracted Android partition images into a recovery-flashable A/B ROM ZIP (compatible with TWRP, OrangeFox, PBRP, and other custom recoveries—no preinstalled `lptools` or `lpdump` required).

It automatically:

- Compresses logical partitions (inside `super`) with `zstd` (stored without double-compression inside the ZIP).
- Bundles prebuilt static ARM64 recovery binaries (`bin/zstd-arm64`, `bin/lptools-arm64`, and `bin/lpdump-arm64`) for self-contained on-device decompression, pre-flight inspection, and dynamic partition management.
- Generates a POSIX `/sbin/sh` `META-INF/com/google/android/update-binary` installer script tailored to the exact images present in your working directory.

---

## Requirements

### Host Machine (Linux `x86_64`)
- `bash`
- `zip`
- `stat` and `mktemp` (standard coreutils)
- `sha256sum` or `shasum` (required unless `--verify=none`)
- `zstd` (automatically uses `zstd` from `PATH`, or falls back to the bundled `bin/zstd`)

### Target Device
- ARM64 Android A/B device with dynamic (`super`) partitions
- Custom recovery (TWRP / OrangeFox / PBRP) — static ARM64 `zstd`, `lptools`, and `lpdump` are bundled inside the ZIP automatically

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

> **Important:** All partition images must be **raw** images, not Android sparse images. `mkota` automatically rejects sparse images at build time (convert them with `simg2img` first) and records each image's uncompressed byte size in `update-binary` for `lptools create` and verification.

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
- A **full ROM** (firmware + boot/system + logical partitions)
- A **system/logical-only ROM** (e.g., `boot.img` + `system.img` + `vendor.img`)
- A **boot or firmware-only package** (e.g., `boot.img`, `dtbo.img`, `lk.img`)

### 3. Configure device metadata

`mkota` requires three metadata fields:

| Field | Purpose | Example |
| :--- | :--- | :--- |
| `DEVICE` | Display name shown in the recovery banner | `"Infinix GT 20 Pro"` |
| `FIRMWARE` | Build/version label shown in recovery and used as the output ZIP filename (`<FIRMWARE>-recovery-ab.zip`, must not contain `/`) | `"X6871-15.1.2.145SP02(OP001PF001AZ)"` |
| `CODENAME` | Device codename verified against `ro.product.device` / `ro.build.product` / `ro.product.name` before flashing | `"X6871"` |
| `VERIFY` *(optional)* | Post-flash verification mode: `critical` (default), `all`, or `none` | `"critical"` |
| `FULL_SUPER` *(optional)* | Set to `1` (or pass `--full-super`) for full ROM packages: wipes all existing logical partitions in `super` (including custom/leftover ones) with zero extra prompts | `1` |
| `JOBS` *(optional)* | Parallel on-device flash/verify workers: `auto` (default: half of device CPUs, capped at 4) or a positive integer (`1` for sequential) | `"auto"` |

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
| `critical` *(default)* | Full SHA-256 on all firmware & boot/vbmeta partitions (`_a` and `_b`), plus block-device mapping & size check (`blockdev --getsize64`) on all logical partitions | Fast (~1–2s) |
| `all` | Full SHA-256 on **every** flashed partition, including all logical partitions (`system`, `vendor`, `product`, `tr_*`) | Slower (~15–30s) |
| `none` | Skips post-flash verification | Instant |

Example:

```bash
mkota --verify=all ~/rom-work /tmp/mkota
```

#### Full-super mode (`--full-super`)

By default, `mkota` only clears logical partitions included in the ZIP (safe for partial updates like `system`-only packages). When building a **full ROM** package that replaces all dynamic partitions, pass `--full-super` (or set `FULL_SUPER=1` in `mkota.conf` / `MKOTA_FULL_SUPER=1`):

```bash
mkota --full-super ~/rom-work /tmp/mkota
```

In `--full-super` mode, recovery flashing stays completely unattended (no extra prompts): all existing logical partitions inside `super` (including leftover/custom partitions from previous ROMs) are cleared automatically before creating the new layout.

#### Parallel flashing & verification (`--jobs`)

By default, `update-binary` flashes and verifies partitions in parallel (largest images first) using a bounded worker pool, and writes A/B firmware/boot partitions to `_a` and `_b` in a single `unzip` pass via `tee`. You can control concurrency via `--jobs <N|auto>`, `MKOTA_JOBS`, or `JOBS` in `mkota.conf`:

- `auto` *(default)*: uses half of the device's CPU count from `/proc/cpuinfo`, clamped to `1..4` (e.g., `4` workers on an 8-core phone, `2` on a 4-core phone).
- `<N>` (e.g. `--jobs 1` for strictly sequential flashing, or `--jobs 4`): pins the exact worker count.

```bash
mkota --jobs 4 ~/rom-work /tmp/mkota
```

#### Bundled ARM64 recovery tools

`mkota` automatically bundles prebuilt static ARM64 binaries from `bin/`:
- `bin/zstd-arm64` → `META-INF/zstd` *(always included)*
- `bin/lptools-arm64` → `META-INF/bin/lptools` *(included when logical partitions are packaged)*
- `bin/lpdump-arm64` → `META-INF/bin/lpdump` *(included when logical partitions are packaged)*

When a ZIP includes logical partitions, `update-binary` extracts them to `/tmp/META-INF/` and prepends `/tmp/META-INF/bin` to `PATH`, so flashing does not depend on recovery-specific `lptools`/`lpdump` builds. All temporary binaries are removed on exit via an `EXIT` trap.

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
│   └── bin/                (included when logical partitions are packaged)
│       ├── lpdump
│       └── lptools
├── firmware/
│   └── <firmware>.img
├── <boot/system>.img
└── <logical_partition>.img.zst
```

### 6. Flash on your device

1. Copy `<FIRMWARE>-recovery-ab.zip` to your device (internal storage, SD card, USB OTG, or ADB sideload).
2. Boot into TWRP / OrangeFox recovery.
3. Install the ZIP as usual.

#### What happens during installation on the device

```mermaid
flowchart TD
    Start(["Start recovery ZIP install"]) --> Banner["print_banner -> check_device -> detect_boot_slot"]
    Banner -- "Mismatch (Vol-) or unknown slot" --> Abort0(["Abort (0 writes)"])
    Banner -- "OK" --> Tools["Extract bundled META-INF/zstd and META-INF/bin/* to /tmp (if logical partitions)"]

    subgraph Preflight ["1. Read-Only Pre-Flight Checks (0 writes to device)"]
        Tools --> CheckAB{"All _a and _b block devices exist?"}
        CheckAB -- "No" --> AbortPF(["Abort (0 writes)"])
        CheckAB -- "Yes" --> HasLogical{"ZIP has logical partitions?"}
        HasLogical -- "Yes" --> CheckLP{"lptools free + raw/LP super size + free space OK?"}
        CheckLP -- "No (corrupt, shrunk and unfit, or insufficient space)" --> AbortPF
        CheckLP -- "Yes (warn if shrunk but fits; flag unlimited-group if tight)" --> AllocStart
    end

    HasLogical -- "No (firmware/boot only)" --> FlashFW

    subgraph SuperAlloc ["2. Logical Partition Allocation (before firmware/boot)"]
        AllocStart["unmount_partitions + lptools clear-cow"] --> GroupUnlock["Optional lptools unlimited-group"]
        GroupUnlock --> FullWipe{"--full-super?"}
        FullWipe -- "Yes" --> WipeAll["Remove all existing logical partitions"]
        FullWipe -- "No" --> ClearTarget["clear_logical_partitions (ZIP targets only)"]
        WipeAll --> ClearTarget
        ClearTarget --> CreateLP["create_logical_partitions ($SLOT full size, $OTHER_SLOT 0 B)"]
    end

    CreateLP --> FlashFW

    subgraph FlashVerify ["3. Flashing & Post-Flash Verification"]
        FlashFW["Parallel flash firmware/*.img to _a and _b (single-pass tee)"] --> FlashSys["Parallel flash boot/system/*.img to _a and _b (single-pass tee)"]
        FlashSys --> FlashLogical["Parallel stream *.img.zst to /dev/block/mapper/*$SLOT + remap"]
        FlashLogical --> Verify["Parallel post-flash verification (--verify: critical / all / none)"]
        Verify --> Cleanup["sync + EXIT trap cleanup (/tmp/META-INF/*, temp dir)"]
    end

    Cleanup --> Done(["Install Complete"])
```

1. **Device & slot verification**: Checks `CODENAME` (pausing for Volume `+`/`-` only on mismatch) and validates active slot `_a` or `_b`.
2. **Tool extraction (`/tmp` only)**: When logical partitions are included, extracts the bundled static ARM64 `META-INF/zstd` and `META-INF/bin/*` (`lptools`, `lpdump`) into `/tmp/META-INF/` and prepends `/tmp/META-INF/bin` to `PATH`.
3. **Read-only pre-flight checks** *(before any device write)*:
   - Verifies all target A/B physical block devices (`_a` and `_b`) exist.
   - When logical partitions are included, validates LP metadata (`lptools free`), compares dynamic LP `super` size vs raw `/dev/block/by-name/super` and package size (warns if shrunk but fits, aborts before any writes if unfit), checks free space (accounting for `--full-super` clean wipe vs partial preservation), and flags `lptools unlimited-group` if the active group cap is tight.
4. **Logical partition allocation** *(when logical partitions are included — before flashing firmware/boot)*: Unmounts logical partitions, runs `lptools clear-cow` (plus optional `lptools unlimited-group`), clears all existing logical partitions (`--full-super`, skipping redundant per-target clears when `lpdump` provided the full list) or only target partitions (default), creates full-size partitions on `$SLOT`, and creates 0-byte placeholders on `$OTHER_SLOT`.
5. **Firmware, boot & logical partition flashing**: Flashes `firmware/*.img` and boot/system images to both `_a` and `_b` in parallel using single-pass `tee` (falling back to 2-pass if `tee` is unavailable), streams zstd-compressed logical partitions in parallel (largest first, controlled by `--jobs`) to `/dev/block/mapper/<partition>$SLOT`, and remaps `$SLOT`.
6. **Post-flash verification & cleanup**: Verifies flashed partitions in parallel according to `--verify`, runs `sync`, and removes `/tmp/META-INF/zstd`, `/tmp/META-INF/bin`, and temporary worker directories via an `EXIT` trap.

---

## Supported Partitions

`mkota` recognizes the following `.img` filenames inside `work_dir` (any other `.img` files are ignored):

- **Logical partitions (zstd-compressed, flashed to active `$SLOT` inside `super`):**
  `system`, `vendor`, `product`, `system_dlkm`, `system_ext`, `vendor_dlkm`, `odm_dlkm`, `odm`
- **Transsion / vendor-extension logical partitions (zstd-compressed, flashed to active `$SLOT` inside `super`):**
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
| `Android sparse image detected: ...` during build | Input `.img` files must be **raw** images, not Android sparse images. Convert the sparse image with `simg2img <src>.img <raw>.img` and retry `mkota`. |
