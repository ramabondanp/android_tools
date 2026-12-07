# Android Tools

A ready-to-use collection of prebuilt `x86_64` Linux binaries and scripts for extracting, inspecting, modifying, and repacking Android OTA payloads and partition images.

## Quick Start

Clone the repository and add `bin/` to your `PATH` so you can run any tool from anywhere:

```bash
git clone https://github.com/ramabondanp/android_tools.git
cd android_tools
export PATH="$PWD/bin:$PATH"
```

Run a tool with `-h` or `--help` (or with no arguments, for `simg2img`) to inspect its options.

## Included Tools

All native binaries are statically linked and have no external shared-library dependencies (`mkota` requires `bash` and `zip` on the host; `zstd` is bundled).

| Tool | Target | Version / Source | What it does |
| :--- | :--- | :--- | :--- |
| `payload-extract` | `x86_64` | `0.1.1` (Rust) | Extracts, lists, and verifies partitions from `payload.bin`, OTA ZIPs, or HTTP/HTTPS URLs. |
| `ota_extractor` | `x86_64` | AOSP | Extracts partition images from full or incremental Android OTA `payload.bin` files. |
| `lpunpack` | `x86_64` | AOSP | Unpacks a dynamic `super.img` into individual partition images (`system.img`, `vendor.img`, etc.). |
| `simg2img` | `x86_64` | AOSP | Converts Android sparse images into raw, mountable filesystem images. |
| `extract.erofs` | `x86_64` | `1.0.6` (`erofs-utils 1.8.4`) | Extracts files from EROFS partition images used in modern Android builds. |
| `mkfs.erofs` | `x86_64` | `erofs-utils 1.8.4` | Builds an EROFS filesystem image from a directory. |
| `brotli` | `x86_64` | `1.2.0` | Compresses and decompresses Brotli-encoded OTA blobs (`.br`). |
| `zstd` | `x86_64` | `1.5.8` | Compresses and decompresses Zstandard archives (`.zst`) on the host. |
| `zstd-arm64` | `ARM64` | `1.5.8` | Prebuilt ARM64 `zstd` binary bundled by `mkota` for on-device decompression in recovery. |
| `lptools-arm64` | `ARM64` | `phhusson/vendor_lptools` (`LPTOOLS_STATIC`) | Static ARM64 `lptools` binary bundled by `mkota` (`META-INF/bin/lptools`) for managing dynamic `super` partitions in recovery. |
| `lpdump-arm64` | `ARM64` | AOSP `android-14.0.0_r75` | Static ARM64 `lpdump` binary bundled by `mkota` (`META-INF/bin/lpdump`) for inspecting `super` LP metadata in recovery. |
| `lpmake-arm64` | `ARM64` | AOSP `android-14.0.0_r75` | Static ARM64 `lpmake` binary for building dynamic `super` partition images on ARM64 Android/recovery. |
| `mkota` | Script | Bash | Packages extracted partition and firmware images into a recovery-flashable A/B ROM ZIP. |

---

## Usage Examples

### Extract an OTA with `payload-extract`

Works with local `payload.bin` files, OTA `.zip` archives, and direct HTTP/HTTPS URLs:

```bash
# List partitions in a payload
payload-extract list /path/to/payload.bin

# Extract all partitions (defaults to ./output)
payload-extract extract /path/to/payload.bin

# Show payload metadata
payload-extract metadata /path/to/payload.bin

# Show OTA package metadata (requires an OTA ZIP or URL)
payload-extract ota-metadata /path/to/ota.zip

# Verify extracted partitions against payload hashes
payload-extract verify /path/to/payload.bin
```

### Extract a full or incremental OTA with `ota_extractor`

```bash
# Full OTA
ota_extractor --payload /path/to/payload.bin --output_dir /path/to/output

# Incremental OTA (requires base partition images)
ota_extractor --payload /path/to/payload.bin \
              --input_dir /path/to/base_images \
              --output_dir /path/to/output
```

### Unpack `super.img` with `lpunpack`

```bash
# Extract all logical partitions to the current directory
lpunpack super.img .

# Extract only the system partition
lpunpack -p system super.img ./output/
```

### Work with EROFS images (`extract.erofs` & `mkfs.erofs`)

```bash
# Extract an EROFS image
extract.erofs -i system.img -x

# Build an EROFS image from a directory
mkfs.erofs system.img /path/to/source_directory
```

### Convert sparse images with `simg2img`

```bash
simg2img system.img system.raw.img
```

### Decompress Brotli or Zstandard images (`brotli` & `zstd`)

```bash
# Decompress a Brotli-encoded OTA image
brotli -d system.new.dat.br

# Decompress a Zstandard-compressed partition image
zstd -d system.img.zst
```

### Build a flashable A/B ROM ZIP with `mkota`

`mkota` compresses logical partitions with `zstd`, bundles `zstd-arm64`, `lptools-arm64`, and `lpdump-arm64` for on-device flashing, generates the recovery `update-binary` script, and writes the final archive to `<work_dir>/<FIRMWARE>-recovery-ab.zip`.

For a complete step-by-step walkthrough (preparing images, supported partitions, recovery flashing flow, and troubleshooting), see the [**`mkota` User Guide**](docs/MKOTA.md).

Provide device metadata (`DEVICE`, `FIRMWARE`, `CODENAME`) via CLI flags, environment variables, or a config file (precedence: **CLI flags > environment variables > config file**):

```bash
# Using CLI flags
mkota --device "Infinix GT 20 Pro" \
      --firmware "X6871-15.1.2.145SP02(OP001PF001AZ)" \
      --codename "X6871" \
      /path/to/images /tmp/mkota

# Using environment variables
MKOTA_DEVICE="Infinix GT 20 Pro" \
MKOTA_FIRMWARE="X6871-15.1.2.145SP02(OP001PF001AZ)" \
MKOTA_CODENAME="X6871" \
mkota /path/to/images /tmp/mkota

# Using a config file (auto-discovered in ./mkota.conf, bin/mkota.conf, or ~/.config/mkota/config)
cat <<'EOF' > mkota.conf
DEVICE="Infinix GT 20 Pro"
FIRMWARE="X6871-15.1.2.145SP02(OP001PF001AZ)"
CODENAME="X6871"
EOF
mkota /path/to/images /tmp/mkota
```

Additional `mkota` options:

- Control post-flash verification with `--verify critical|all|none` (default: `critical`, or via `MKOTA_VERIFY`).
- Control on-device parallel flash/verify concurrency with `--jobs <N|auto>` (default: `auto`, or via `MKOTA_JOBS` / `JOBS`).
- Pass `--full-super` (or `MKOTA_FULL_SUPER=1` / `FULL_SUPER=1`) for full ROM ZIPs to automatically wipe all existing/custom logical partitions in `super` before creating the new layout.
- Point to a custom config file with `--config /path/to/mkota.conf` (or `MKOTA_CONFIG`).
- Preview the generated recovery installer without building a ZIP (using your config file, env vars, or CLI flags):
  ```bash
  mkota --print-update-binary /path/to/images
  ```
