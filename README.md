# Android Tools

A ready-to-use collection of prebuilt `x86_64` Linux binaries and scripts for extracting, inspecting, modifying, and repacking Android OTA payloads and partition images.

## Quick Start

Add the `bin/` directory to your `PATH` so you can run any tool from anywhere:

```bash
export PATH="$PWD/bin:$PATH"
```

Run any tool with `--help` (or `-h`) to see its full list of options.

## Included Tools

| Tool | Target | Linkage | Version / Source | What it does |
| :--- | :--- | :--- | :--- | :--- |
| `payload-extract` | `x86_64` | Static (PIE) | Rust | Extracts, lists, and verifies partitions from `payload.bin` (supports local files, ZIPs, and HTTP/HTTPS URLs). |
| `ota_extractor` | `x86_64` | Static | AOSP | Extracts partition images from full or incremental Android OTA `payload.bin` files. |
| `lpunpack` | `x86_64` | Static | AOSP | Unpacks a dynamic `super.img` into individual partition images (`system.img`, `vendor.img`, etc.). |
| `simg2img` | `x86_64` | Static | AOSP | Converts Android sparse images into raw, mountable filesystem images. |
| `extract.erofs` | `x86_64` | Static | `1.0.6` (`erofs-utils 1.8.4`) | Extracts files from EROFS partition images used in modern Android builds. |
| `mkfs.erofs` | `x86_64` | Static | `erofs-utils 1.8.4` | Builds an EROFS filesystem image from a directory. |
| `brotli` | `x86_64` | Static | `1.2.0` | Compresses and decompresses Brotli-encoded OTA blobs. |
| `zstd` | `x86_64` | Static | `1.5.8` | Compresses and decompresses Zstandard archives on the host. |
| `zstd-arm64` | `ARM64` | Static | `1.5.8` | Prebuilt ARM64 `zstd` binary bundled by `mkota` for on-device decompression in recovery. |
| `mkota` | Script | Bash | Included | Packages extracted partition and firmware images into a recovery-flashable A/B ROM ZIP. |

---

## Usage Examples

### Extract an OTA with `payload-extract`

Works with local `payload.bin` files, OTA `.zip` archives, and direct HTTP/HTTPS URLs:

```bash
# List partitions in a payload
payload-extract list /path/to/payload.bin

# Extract all partitions
payload-extract extract /path/to/payload.bin

# Show OTA metadata
payload-extract ota-metadata /path/to/payload.bin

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
mkfs.erofs -d /path/to/source_directory system.img
```

### Convert sparse images with `simg2img`

```bash
simg2img system.img system.raw.img
```

### Build a flashable A/B ROM ZIP with `mkota`

`mkota` compresses logical super partitions with `zstd`, bundles `zstd-arm64` for on-device flashing, and generates the recovery `update-binary` script automatically.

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

- Point to a custom config file with `--config /path/to/mkota.conf` (or `MKOTA_CONFIG`).
- Preview the generated recovery installer without building a ZIP:
  ```bash
  mkota --print-update-binary /path/to/images
  ```
