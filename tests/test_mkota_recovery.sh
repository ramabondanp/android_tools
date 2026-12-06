#!/usr/bin/env bash
set -euo pipefail

# ---------------------------------------------------------------------------
# tests/test_mkota_recovery.sh
#
# End-to-end simulated recovery installation test suite for mkota.
# Builds real flashable ZIPs with bin/mkota, extracts the generated
# META-INF/com/google/android/update-binary, and executes it under POSIX
# sh/dash with mocked recovery tools (lptools, getprop, getevent, blockdev,
# umount, sync) and virtual block devices.
# ---------------------------------------------------------------------------

readonly REPO_ROOT="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
readonly MKOTA_BIN="${REPO_ROOT}/bin/mkota"
readonly REAL_UNZIP="$(command -v unzip)"
readonly HOST_ZSTD="$(command -v zstd || printf '%s' "${REPO_ROOT}/bin/zstd")"
readonly POSIX_SH="$(command -v dash || command -v sh)"

[[ -x "$MKOTA_BIN" ]]  || { echo "mkota not found at $MKOTA_BIN" >&2; exit 1; }
[[ -x "$REAL_UNZIP" ]] || { echo "unzip is required to run tests" >&2; exit 1; }
[[ -x "$HOST_ZSTD" ]]  || { echo "zstd is required to run tests" >&2; exit 1; }

TEST_ROOT="$(mktemp -d)"
trap 'rm -rf -- "$TEST_ROOT"' EXIT

WORK_DIR="${TEST_ROOT}/work"
ZIP_CRITICAL=""
ZIP_ALL=""
ZIP_NONE=""
ZIP_FULL_SUPER=""

PASS_COUNT=0
FAIL_COUNT=0

# ---------------------------------------------------------------------------
# Assertions & test runner helpers
# ---------------------------------------------------------------------------
sha256_of() {
    sha256sum -- "$1" | awk '{print $1}'
}

assert_eq() {
    local expected="$1"
    local actual="$2"
    local msg="$3"
    if [[ "$expected" != "$actual" ]]; then
        printf '    FAIL: %s\n      expected: %s\n      actual  : %s\n' \
            "$msg" "$expected" "$actual" >&2
        exit 1
    fi
}

assert_file_contains() {
    local file="$1"
    local pattern="$2"
    local msg="$3"
    if ! grep -Fq -- "$pattern" "$file"; then
        printf '    FAIL: %s (pattern not found: %s)\n' "$msg" "$pattern" >&2
        exit 1
    fi
}

assert_file_not_contains() {
    local file="$1"
    local pattern="$2"
    local msg="$3"
    if grep -Fq -- "$pattern" "$file"; then
        printf '    FAIL: %s (unexpected pattern found: %s)\n' "$msg" "$pattern" >&2
        exit 1
    fi
}

assert_files_identical() {
    local expected_file="$1"
    local actual_file="$2"
    local msg="$3"
    if [[ ! -f "$actual_file" ]]; then
        printf '    FAIL: %s (missing file: %s)\n' "$msg" "$actual_file" >&2
        exit 1
    fi
    assert_eq "$(sha256_of "$expected_file")" "$(sha256_of "$actual_file")" "$msg"
}

run_test() {
    local name="$1"
    printf '==> %s ... ' "$name"
    set +e
    ( set -euo pipefail; "$name" )
    local rc=$?
    set -e
    if (( rc == 0 )); then
        printf 'PASS\n'
        PASS_COUNT=$((PASS_COUNT + 1))
    else
        printf 'FAIL\n'
        FAIL_COUNT=$((FAIL_COUNT + 1))
    fi
}

# ---------------------------------------------------------------------------
# Build fixture images and real mkota ZIP archives once
# ---------------------------------------------------------------------------
build_fixtures() {
    mkdir -p "$WORK_DIR"

    # Non-aligned sizes intentionally exercise all chunk paths (1 MiB, 4 KiB, tail)
    # in update-binary's BusyBox dd fallback of hash_device_bytes().
    #   lk.img     : 1,337 bytes      (tail only)
    #   boot.img   : 8,705 bytes      (2*4 KiB + 513 B)
    #   system.img : 1,056,785 bytes  (1 MiB + 2*4 KiB + 17 B)
    #   tr_mi.img  : 4,096 bytes      (exact 4 KiB)
    dd if=/dev/urandom of="${WORK_DIR}/lk.img"     bs=1 count=1337      status=none
    dd if=/dev/urandom of="${WORK_DIR}/boot.img"   bs=1 count=8705      status=none
    dd if=/dev/urandom of="${WORK_DIR}/system.img" bs=1024 count=1032   status=none
    printf '0123456789abcdef!' >> "${WORK_DIR}/system.img"
    dd if=/dev/urandom of="${WORK_DIR}/tr_mi.img"  bs=4096 count=1      status=none

    local mode fw
    for mode in critical all none; do
        fw="SIM-${mode}"
        "$MKOTA_BIN" \
            --device "Simulated Phone Pro" \
            --firmware "$fw" \
            --codename "SIM6871" \
            --verify "$mode" \
            "$WORK_DIR" "${TEST_ROOT}/stage-${mode}" >/dev/null 2>&1
    done

    "$MKOTA_BIN" \
        --device "Simulated Phone Pro" \
        --firmware "SIM-fullsuper" \
        --codename "SIM6871" \
        --verify critical \
        --full-super \
        --super-group "transsion_dynamic_partitions" \
        "$WORK_DIR" "${TEST_ROOT}/stage-fullsuper" >/dev/null 2>&1

    ZIP_CRITICAL="${WORK_DIR}/SIM-critical-recovery-ab.zip"
    ZIP_ALL="${WORK_DIR}/SIM-all-recovery-ab.zip"
    ZIP_NONE="${WORK_DIR}/SIM-none-recovery-ab.zip"
    ZIP_FULL_SUPER="${WORK_DIR}/SIM-fullsuper-recovery-ab.zip"
}

# ---------------------------------------------------------------------------
# Recovery sandbox creation & execution
# ---------------------------------------------------------------------------
create_recovery_sandbox() {
    local sim_dir="$1"

    mkdir -p \
        "${sim_dir}/dev/block/by-name" \
        "${sim_dir}/dev/block/mapper" \
        "${sim_dir}/lp_backing" \
        "${sim_dir}/tmp" \
        "${sim_dir}/bin" \
        "${sim_dir}/logs"

    # Pre-create A/B firmware & boot block devices with stale contents
    local part slot
    for part in lk boot; do
        for slot in _a _b; do
            printf 'STALE_%s%s' "$part" "$slot" > "${sim_dir}/dev/block/by-name/${part}${slot}"
        done
    done

    # Pre-create virtual raw super block device (16 MiB default)
    truncate -s 16777216 "${sim_dir}/dev/block/by-name/super"

    # Pre-create stale logical partitions to verify lptools clear removes them
    for part in system tr_mi; do
        for slot in _a _b; do
            printf 'STALE_LP' > "${sim_dir}/lp_backing/${part}${slot}"
            ln -sf "${sim_dir}/lp_backing/${part}${slot}" "${sim_dir}/dev/block/mapper/${part}${slot}"
        done
    done

    install_mock_tools "$sim_dir"
}

# Write a minimal valid AOSP LpMetadataGeometry + LpMetadataHeader + LpMetadataBlockDevice[0]
# into a mock super file to test the pure-POSIX binary fallback when lpdump is absent.
write_mock_lp_header() {
    local target="$1"
    local lp_size="$2"
    local first_sector="${3:-2048}"

    python3 - "$target" "$lp_size" "$first_sector" <<'PY'
import struct, sys
path, lp_size, first_sec = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, "r+b") as f:
    # LpMetadataGeometry at offset 4096
    f.seek(4096)
    f.write(struct.pack("<II", 0x616c4467, 52))
    f.seek(4096 + 40)
    f.write(struct.pack("<III", 65536, 2, 4096))
    # LpMetadataHeader (v10.0, header_size=128) at offset 12288
    f.seek(12288)
    f.write(struct.pack("<IHHI", 0x414c5030, 10, 0, 128))
    # block_devices descriptor at +116: offset=0, num_entries=1, entry_size=64
    f.seek(12288 + 116)
    f.write(struct.pack("<III", 0, 1, 64))
    # LpMetadataBlockDevice[0] at 12288 + 128
    f.seek(12288 + 128)
    f.write(struct.pack("<QIIQ36sI", first_sec, 1048576, 0, lp_size, b"super", 0))
PY
}

install_mock_tools() {
    local sim_dir="$1"
    local mock_bin="${sim_dir}/bin"

    # Mock getprop
    cat > "${mock_bin}/getprop" <<'EOF'
#!/usr/bin/env sh
case "$1" in
    ro.product.device)   printf '%s\n' "${SIM_PROP_DEVICE:-SIM6871}" ;;
    ro.build.product)    printf '%s\n' "${SIM_PROP_BUILD_PRODUCT:-}" ;;
    ro.product.name)     printf '%s\n' "${SIM_PROP_PRODUCT_NAME:-}" ;;
    ro.boot.slot_suffix) printf '%s\n' "${SIM_PROP_SLOT_SUFFIX-_a}" ;;
    ro.boot.slot)        printf '%s\n' "${SIM_PROP_SLOT:-}" ;;
    *)                   printf '\n' ;;
esac
EOF

    # Mock getevent (volume key confirmation)
    cat > "${mock_bin}/getevent" <<'EOF'
#!/usr/bin/env sh
case "${SIM_VOLUME_KEY:-down}" in
    up)   printf '/dev/input/event0: EV_KEY KEY_VOLUMEUP DOWN\n' ;;
    down) printf '/dev/input/event0: EV_KEY KEY_VOLUMEDOWN DOWN\n' ;;
esac
EOF

    # Mock lptools (models dm-linear backing store + mapper symlinks)
    cat > "${mock_bin}/lptools" <<'EOF'
#!/usr/bin/env sh
set -eu
printf '%s\n' "$*" >> "${SIM_ROOT}/logs/lptools.log"

cmd="${1:-}"
part="${2:-}"
size="${3:-0}"

if [ -n "${SIM_LPTOOLS_FAIL:-}" ] && [ "$cmd" = "$SIM_LPTOOLS_FAIL" ]; then
    exit 42
fi

backing="${SIM_ROOT}/lp_backing/${part}"
mapper="${SIM_ROOT}/dev/block/mapper/${part}"

case "$cmd" in
    free)
        if [ -n "${SIM_LPTOOLS_FREE_OVERRIDE:-}" ]; then
            printf 'Free space: %s\n' "$SIM_LPTOOLS_FREE_OVERRIDE"
            exit 0
        fi
        lp_size="${SIM_LP_SUPER_SIZE:-16777216}"
        first_sec="${SIM_LP_FIRST_SECTOR:-2048}"
        overhead=$((first_sec * 512 * 2))
        alloc=$((lp_size - overhead))
        [ "$alloc" -lt 0 ] && alloc=0
        used=0
        for f in "${SIM_ROOT}/lp_backing/"*; do
            [ -f "$f" ] || continue
            fsize=$(stat -c %s "$f")
            used=$((used + fsize))
        done
        free_space=$((alloc - used))
        [ "$free_space" -lt 0 ] && free_space=0
        if [ -n "${SIM_LP_GROUP_MAX:-}" ] && [ "$SIM_LP_GROUP_MAX" -gt 0 ] && [ ! -f "${SIM_ROOT}/logs/unlimited_group" ]; then
            grp_free=$((SIM_LP_GROUP_MAX - used))
            [ "$grp_free" -lt 0 ] && grp_free=0
            [ "$grp_free" -lt "$free_space" ] && free_space="$grp_free"
        fi
        printf 'Free space: %s\n' "$free_space"
        exit 0
        ;;
    unlimited-group)
        : > "${SIM_ROOT}/logs/unlimited_group"
        exit 0
        ;;
    clear-cow)
        exit 0
        ;;
    unmap)
        if [ "${SIM_LPTOOLS_UNMAP_FAIL_ONCE:-0}" = "1" ] && [ ! -f "${SIM_ROOT}/logs/unmap_failed_once" ]; then
            : > "${SIM_ROOT}/logs/unmap_failed_once"
            exit 16
        fi
        rm -f "$mapper"
        ;;
    remove)
        rm -f "$mapper" "$backing"
        ;;
    create)
        truncate -s "$size" "$backing"
        if [ "${SIM_LPTOOLS_DEFER_MAP:-0}" != "1" ] && [ "$size" -gt 0 ]; then
            ln -sf "$backing" "$mapper"
        fi
        ;;
    map)
        [ -f "$backing" ] || exit 1
        ln -sf "$backing" "$mapper"
        ;;
    *)
        exit 1
        ;;
esac
EOF

    # Mock lpdump (models AOSP lpdump output from lp_backing + SIM_LP_* vars)
    cat > "${mock_bin}/lpdump" <<'EOF'
#!/usr/bin/env sh
set -eu
printf '%s\n' "$*" >> "${SIM_ROOT}/logs/lpdump.log"

if [ "${SIM_LPDUMP_FAIL:-0}" = "1" ]; then
    exit 1
fi

lp_size="${SIM_LP_SUPER_SIZE:-16777216}"
first_sec="${SIM_LP_FIRST_SECTOR:-2048}"
grp_max="${SIM_LP_GROUP_MAX:-14680064}"

printf 'Metadata version: 10.2\n'
printf 'Metadata max size: 65536 bytes\n'
printf 'Metadata slot count: 3\n'
printf 'Header flags: virtual_ab_device\n'
printf 'Partition table:\n'
printf -- '------------------------\n'
phys_sec="$first_sec"
for f in "${SIM_ROOT}/lp_backing/"*; do
    [ -f "$f" ] || continue
    pname="${f##*/}"
    fsize=$(stat -c %s "$f")
    printf '  Name: %s\n' "$pname"
    case "$pname" in
        *-cow|*_cow) printf '  Group: cow\n' ;;
        *_b)         printf '  Group: main_b\n' ;;
        *)           printf '  Group: main_a\n' ;;
    esac
    printf '  Attributes: readonly\n'
    printf '  Extents:\n'
    if [ "$fsize" -gt 0 ]; then
        sectors=$(((fsize + 511) / 512))
        last_sec=$((sectors - 1))
        printf '    0 .. %s linear super %s\n' "$last_sec" "$phys_sec"
        phys_sec=$((phys_sec + sectors))
    fi
    printf -- '------------------------\n'
done

printf 'Block device table:\n'
printf -- '------------------------\n'
printf '  Partition name: super\n'
printf '  First sector: %s\n' "$first_sec"
printf '  Size: %s bytes\n' "$lp_size"
printf '  Flags: none\n'
printf -- '------------------------\n'

printf 'Group table:\n'
printf -- '------------------------\n'
printf '  Name: default\n'
printf '  Maximum size: 0 bytes\n'
printf '  Flags: none\n'
printf -- '------------------------\n'
printf '  Name: main_a\n'
printf '  Maximum size: %s bytes\n' "$grp_max"
printf '  Flags: none\n'
printf -- '------------------------\n'
printf '  Name: main_b\n'
printf '  Maximum size: %s bytes\n' "$grp_max"
printf '  Flags: none\n'
printf -- '------------------------\n'
printf '  Name: cow\n'
printf '  Maximum size: 0 bytes\n'
printf '  Flags: none\n'
printf -- '------------------------\n'
EOF

    # Mock lpmake (records invocation, generates minimal super_empty image, clears lp_backing)
    cat > "${mock_bin}/lpmake" <<'EOF'
#!/usr/bin/env sh
set -eu
printf '%s\n' "$*" >> "${SIM_ROOT}/logs/lpmake.log"

if [ "${SIM_LPMAKE_FAIL:-0}" = "1" ]; then
    exit 1
fi

out_path=""
while [ $# -gt 0 ]; do
    case "$1" in
        --output)
            out_path="$2"
            shift 2
            ;;
        *)
            shift
            ;;
    esac
done

[ -n "$out_path" ] || exit 1
printf 'MOCK_SUPER_EMPTY' > "$out_path"
rm -f "${SIM_ROOT}/lp_backing/"* "${SIM_ROOT}/dev/block/mapper/"*
exit 0
EOF

    # Mock blockdev
    cat > "${mock_bin}/blockdev" <<'EOF'
#!/usr/bin/env sh
printf '%s\n' "$*" >> "${SIM_ROOT}/logs/blockdev.log"
case "$1" in
    --flushbufs)
        exit 0
        ;;
    --getsize64)
        case "$2" in
            */by-name/super)
                if [ -n "${SIM_RAW_SUPER_SIZE:-}" ]; then
                    printf '%s\n' "$SIM_RAW_SUPER_SIZE"
                else
                    stat -L -c %s "$2"
                fi
                ;;
            */mapper/*)
                if [ -n "${SIM_BLOCKDEV_SIZE_OVERRIDE:-}" ]; then
                    printf '%s\n' "$SIM_BLOCKDEV_SIZE_OVERRIDE"
                else
                    stat -L -c %s "$2"
                fi
                ;;
            *)
                stat -L -c %s "$2"
                ;;
        esac
        ;;
    *)
        exit 1
        ;;
esac
EOF

    # Mock umount
    cat > "${mock_bin}/umount" <<'EOF'
#!/usr/bin/env sh
printf '%s\n' "$*" >> "${SIM_ROOT}/logs/umount.log"
exit 0
EOF

    # Mock sync (avoid flushing host disks during tests)
    cat > "${mock_bin}/sync" <<'EOF'
#!/usr/bin/env sh
printf 'sync\n' >> "${SIM_ROOT}/logs/sync.log"
exit 0
EOF

    # Wrapper unzip:
    # - Validates real extraction of META-INF/zstd, then swaps in host x86_64 zstd
    #   so decompression executes natively on the test host.
    # - Supports SIM_CORRUPT_ENTRY to simulate a corrupted flash write.
    cat > "${mock_bin}/unzip" <<EOF
#!/usr/bin/env sh
set -eu
if [ "\${1:-}" = "-o" ] && [ "\${3:-}" = "META-INF/zstd" ] && [ "\${4:-}" = "-d" ]; then
    "${REAL_UNZIP}" "\$@" >/dev/null
    extracted="\${5}/META-INF/zstd"
    [ -s "\$extracted" ] || exit 1
    cp -- "${HOST_ZSTD}" "\$extracted"
    exit 0
fi

if [ "\${1:-}" = "-p" ] && [ -n "\${SIM_CORRUPT_ENTRY:-}" ] && [ "\${3:-}" = "\$SIM_CORRUPT_ENTRY" ]; then
    tmp_corrupt="\${SIM_ROOT}/tmp/corrupt.bin"
    "${REAL_UNZIP}" "\$@" > "\$tmp_corrupt"
    printf 'CORRUPTED_FLASH!' | dd of="\$tmp_corrupt" bs=1 conv=notrunc 2>/dev/null
    cat "\$tmp_corrupt"
    rm -f "\$tmp_corrupt"
    exit 0
fi

exec "${REAL_UNZIP}" "\$@"
EOF

    # Wrapper head (can fail on `head -c` to exercise BusyBox dd fallback)
    cat > "${mock_bin}/head" <<'EOF'
#!/usr/bin/env sh
if [ "${SIM_DISABLE_HEAD_C:-0}" = "1" ] && [ "${1:-}" = "-c" ]; then
    exit 1
fi
exec /usr/bin/head "$@"
EOF

    chmod 0755 "${mock_bin}"/*
}

# Extract update-binary from a built ZIP, remap hardcoded device paths into the
# sandbox, and invoke it with real recovery positional args ($1=3, $2=fd, $3=zip).
run_recovery_install() {
    local sim_dir="$1"
    local zip_path="$2"
    local ui_log="${sim_dir}/logs/ui.log"
    local raw_script="${sim_dir}/update-binary.raw"
    local sim_script="${sim_dir}/update-binary.sim"

    "$REAL_UNZIP" -p "$zip_path" META-INF/com/google/android/update-binary > "$raw_script"
    "$POSIX_SH" -n "$raw_script"

    sed \
        -e "s|/dev/block/by-name|${sim_dir}/dev/block/by-name|g" \
        -e "s|/dev/block/mapper|${sim_dir}/dev/block/mapper|g" \
        -e "s|/tmp/META-INF/zstd|${sim_dir}/tmp/META-INF/zstd|g" \
        -e "s|/tmp/META-INF/lpmake|${sim_dir}/tmp/META-INF/lpmake|g" \
        -e "s|/tmp/super_empty.img|${sim_dir}/tmp/super_empty.img|g" \
        -e "s|-d /tmp|-d ${sim_dir}/tmp|g" \
        -e 's|\[ -b |[ -f |g' \
        -e 's|\[ ! -b |[ ! -f |g' \
        "$raw_script" > "$sim_script"

    : > "$ui_log"
    local stderr_log="${sim_dir}/logs/stderr.log"
    : > "$stderr_log"
    local rc=0
    exec 9>"$ui_log"
    SIM_ROOT="$sim_dir" PATH="${sim_dir}/bin:${PATH}" \
        "$POSIX_SH" "$sim_script" 3 9 "$zip_path" >/dev/null 2>"$stderr_log" || rc=$?
    exec 9>&-
    return "$rc"
}

# ---------------------------------------------------------------------------
# Test cases
# ---------------------------------------------------------------------------
test_full_install_verify_critical_slot_a() {
    local sim="${TEST_ROOT}/t_critical_a"
    create_recovery_sandbox "$sim"

    run_recovery_install "$sim" "$ZIP_CRITICAL"

    # Flashed images must match source byte-for-byte
    assert_files_identical "${WORK_DIR}/lk.img"     "${sim}/dev/block/by-name/lk_a"   "lk_a matches"
    assert_files_identical "${WORK_DIR}/lk.img"     "${sim}/dev/block/by-name/lk_b"   "lk_b matches"
    assert_files_identical "${WORK_DIR}/boot.img"   "${sim}/dev/block/by-name/boot_a" "boot_a matches"
    assert_files_identical "${WORK_DIR}/boot.img"   "${sim}/dev/block/by-name/boot_b" "boot_b matches"
    assert_files_identical "${WORK_DIR}/system.img" "${sim}/dev/block/mapper/system_a" "system_a matches"
    assert_files_identical "${WORK_DIR}/tr_mi.img"  "${sim}/dev/block/mapper/tr_mi_a"  "tr_mi_a matches"

    # Inactive slot placeholders must be 0 bytes
    assert_eq "0" "$(stat -c %s "${sim}/lp_backing/system_b")" "system_b placeholder size is 0"
    assert_eq "0" "$(stat -c %s "${sim}/lp_backing/tr_mi_b")"  "tr_mi_b placeholder size is 0"

    # Check recovery UI output
    assert_file_contains "${sim}/logs/ui.log" "Device : Simulated Phone Pro" "banner device"
    assert_file_contains "${sim}/logs/ui.log" "Checking boot slot... _a" "slot _a detected"
    assert_file_contains "${sim}/logs/ui.log" "- Verified lk_a (SHA-256 OK)" "lk_a verified"
    assert_file_contains "${sim}/logs/ui.log" "- Verified lk_b (SHA-256 OK)" "lk_b verified"
    assert_file_contains "${sim}/logs/ui.log" "- Verified boot_a (SHA-256 OK)" "boot_a verified"
    assert_file_contains "${sim}/logs/ui.log" "- Verified boot_b (SHA-256 OK)" "boot_b verified"
    assert_file_contains "${sim}/logs/ui.log" "- Verified system_a (mapped, size OK)" "system_a sanity verified"
    assert_file_contains "${sim}/logs/ui.log" "- Verified tr_mi_a (mapped, size OK)" "tr_mi_a sanity verified"

    # Check lptools sequence & umount
    assert_file_contains "${sim}/logs/lptools.log" "clear-cow" "lptools clear-cow called"
    assert_file_contains "${sim}/logs/lptools.log" "remove system_a" "lptools removed old system_a"
    assert_file_contains "${sim}/logs/lptools.log" "create system_a 1056785" "lptools created system_a"
    assert_file_contains "${sim}/logs/lptools.log" "create system_b 0" "lptools created 0-byte system_b"
    assert_file_contains "${sim}/logs/lptools.log" "map system_a" "lptools remapped system_a"
    assert_file_contains "${sim}/logs/umount.log"  "/system_root" "unmounted /system_root"
    assert_file_contains "${sim}/logs/umount.log"  "/tr_mi" "unmounted /tr_mi"

    # EXIT trap must remove extracted zstd and drop_caches must not leak stderr
    [[ ! -e "${sim}/tmp/META-INF/zstd" ]] || { echo "    FAIL: zstd not cleaned up on EXIT" >&2; return 1; }
    assert_file_not_contains "${sim}/logs/stderr.log" "drop_caches" "no drop_caches stderr leak"
}

test_full_install_verify_all_slot_b_fallback_prop() {
    local sim="${TEST_ROOT}/t_all_b"
    create_recovery_sandbox "$sim"

    # Empty ro.boot.slot_suffix forces fallback to ro.boot.slot="b" (no leading _)
    SIM_PROP_SLOT_SUFFIX="" SIM_PROP_SLOT="b" \
        run_recovery_install "$sim" "$ZIP_ALL"

    assert_files_identical "${WORK_DIR}/system.img" "${sim}/dev/block/mapper/system_b" "system_b matches"
    assert_files_identical "${WORK_DIR}/tr_mi.img"  "${sim}/dev/block/mapper/tr_mi_b"  "tr_mi_b matches"
    assert_eq "0" "$(stat -c %s "${sim}/lp_backing/system_a")" "system_a placeholder size is 0"

    assert_file_contains "${sim}/logs/ui.log" "Checking boot slot... _b" "slot _b detected via fallback"
    assert_file_contains "${sim}/logs/ui.log" "- Verified system_b (SHA-256 OK)" "system_b SHA-256 verified"
    assert_file_contains "${sim}/logs/ui.log" "- Verified tr_mi_b (SHA-256 OK)"  "tr_mi_b SHA-256 verified"
}

test_full_install_verify_none() {
    local sim="${TEST_ROOT}/t_none"
    create_recovery_sandbox "$sim"

    run_recovery_install "$sim" "$ZIP_NONE"

    assert_files_identical "${WORK_DIR}/boot.img"   "${sim}/dev/block/by-name/boot_a"  "boot_a flashed"
    assert_files_identical "${WORK_DIR}/system.img" "${sim}/dev/block/mapper/system_a" "system_a flashed"
    assert_file_not_contains "${sim}/logs/ui.log" "Verifying flashed partitions" "verification skipped"
}

test_lptools_deferred_map_before_flash() {
    local sim="${TEST_ROOT}/t_defer_map"
    create_recovery_sandbox "$sim"

    # lptools create won't auto-create mapper node; update-binary must call `lptools map`
    SIM_LPTOOLS_DEFER_MAP=1 \
        run_recovery_install "$sim" "$ZIP_CRITICAL"

    assert_files_identical "${WORK_DIR}/system.img" "${sim}/dev/block/mapper/system_a" "system_a flashed after explicit map"
    local map_count
    map_count="$(grep -Fxc "map system_a" "${sim}/logs/lptools.log")"
    assert_eq "2" "$map_count" "lptools map called both on create and on final remap"
}

test_device_mismatch_abort_vol_down() {
    local sim="${TEST_ROOT}/t_mismatch_abort"
    create_recovery_sandbox "$sim"

    local rc=0
    SIM_PROP_DEVICE="WRONG_DEVICE" SIM_VOLUME_KEY="down" \
        run_recovery_install "$sim" "$ZIP_CRITICAL" || rc=$?

    assert_eq "1" "$rc" "aborted with exit code 1"
    assert_file_contains "${sim}/logs/ui.log" "You chose to abort flashing." "abort message logged"
    [[ ! -f "${sim}/logs/lptools.log" ]] || { echo "    FAIL: lptools ran despite abort" >&2; return 1; }
    assert_eq "STALE_boot_a" "$(cat "${sim}/dev/block/by-name/boot_a")" "boot_a untouched on abort"
}

test_device_mismatch_continue_vol_up() {
    local sim="${TEST_ROOT}/t_mismatch_continue"
    create_recovery_sandbox "$sim"

    SIM_PROP_DEVICE="WRONG_DEVICE" SIM_VOLUME_KEY="up" \
        run_recovery_install "$sim" "$ZIP_CRITICAL"

    assert_file_contains "${sim}/logs/ui.log" "You chose to continue flashing." "continue message logged"
    assert_files_identical "${WORK_DIR}/boot.img" "${sim}/dev/block/by-name/boot_a" "boot_a flashed after override"
}

test_unknown_boot_slot_aborts_before_lptools() {
    local sim="${TEST_ROOT}/t_unknown_slot"
    create_recovery_sandbox "$sim"

    local rc=0
    SIM_PROP_SLOT_SUFFIX="" SIM_PROP_SLOT="" \
        run_recovery_install "$sim" "$ZIP_CRITICAL" || rc=$?

    assert_eq "1" "$rc" "aborted with exit code 1"
    assert_file_contains "${sim}/logs/ui.log" "Unknown boot slot" "unknown slot reported"
    [[ ! -f "${sim}/logs/lptools.log" ]] || { echo "    FAIL: lptools ran despite unknown slot" >&2; return 1; }
}

test_missing_slot_b_device_aborts() {
    local sim="${TEST_ROOT}/t_missing_dev"
    create_recovery_sandbox "$sim"
    rm -f "${sim}/dev/block/by-name/lk_b"

    local rc=0
    run_recovery_install "$sim" "$ZIP_CRITICAL" || rc=$?

    assert_eq "1" "$rc" "aborted when lk_b missing"
    assert_file_contains "${sim}/logs/ui.log" "Target A/B block devices for lk not found" "missing device error logged"
}

test_sha256_mismatch_detected() {
    local sim="${TEST_ROOT}/t_corrupt_boot"
    create_recovery_sandbox "$sim"

    local rc=0
    SIM_CORRUPT_ENTRY="boot.img" \
        run_recovery_install "$sim" "$ZIP_CRITICAL" || rc=$?

    assert_eq "1" "$rc" "aborted on SHA-256 mismatch"
    assert_file_contains "${sim}/logs/ui.log" "Post-flash SHA-256 mismatch on boot_a" "mismatch message logged"
}

test_super_size_mismatch_detected() {
    local sim="${TEST_ROOT}/t_super_size"
    create_recovery_sandbox "$sim"

    local rc=0
    SIM_BLOCKDEV_SIZE_OVERRIDE="512" \
        run_recovery_install "$sim" "$ZIP_CRITICAL" || rc=$?

    assert_eq "1" "$rc" "aborted on undersized super partition"
    assert_file_contains "${sim}/logs/ui.log" "Super partition system_a size mismatch" "size mismatch logged"
}

test_lptools_failure_triggers_check_exit() {
    local sim="${TEST_ROOT}/t_lptools_fail"
    create_recovery_sandbox "$sim"

    local rc=0
    SIM_LPTOOLS_FAIL="create" \
        run_recovery_install "$sim" "$ZIP_CRITICAL" || rc=$?

    assert_eq "1" "$rc" "aborted on lptools create failure"
    assert_file_contains "${sim}/logs/ui.log" "Exit status 42 detected" "check_exit reported exit status"
}

test_busybox_dd_hash_fallback() {
    local sim="${TEST_ROOT}/t_dd_fallback"
    create_recovery_sandbox "$sim"

    # Disabling `head -c` forces hash_device_bytes() to hash via 1 MiB / 4 KiB / 1 B dd chunks
    SIM_DISABLE_HEAD_C=1 \
        run_recovery_install "$sim" "$ZIP_ALL"

    assert_file_contains "${sim}/logs/ui.log" "- Verified lk_a (SHA-256 OK)"     "dd fallback verified tail-only lk_a"
    assert_file_contains "${sim}/logs/ui.log" "- Verified boot_a (SHA-256 OK)"   "dd fallback verified 4K+tail boot_a"
    assert_file_contains "${sim}/logs/ui.log" "- Verified system_a (SHA-256 OK)" "dd fallback verified 1M+4K+tail system_a"
    assert_file_contains "${sim}/logs/ui.log" "- Verified tr_mi_a (SHA-256 OK)"  "dd fallback verified exact-4K tr_mi_a"
}

test_device_match_via_fallback_prop_when_device_differs() {
    local sim="${TEST_ROOT}/t_prop_fallback"
    create_recovery_sandbox "$sim"

    # Even with non-matching ro.product.device and Vol-, ro.product.name match must succeed
    SIM_PROP_DEVICE="GENERIC_DEVICE" SIM_PROP_PRODUCT_NAME="SIM6871-OP" SIM_VOLUME_KEY="down" \
        run_recovery_install "$sim" "$ZIP_CRITICAL"

    assert_file_not_contains "${sim}/logs/ui.log" "Device code verification failed" "matched via ro.product.name"
    assert_files_identical "${WORK_DIR}/boot.img" "${sim}/dev/block/by-name/boot_a" "boot_a flashed"
}

test_lptools_transient_unmap_busy_retries() {
    local sim="${TEST_ROOT}/t_unmap_retry"
    create_recovery_sandbox "$sim"

    SIM_LPTOOLS_UNMAP_FAIL_ONCE=1 \
        run_recovery_install "$sim" "$ZIP_CRITICAL"

    assert_files_identical "${WORK_DIR}/system.img" "${sim}/dev/block/mapper/system_a" "system_a flashed after unmap retry"
    local unmap_count
    unmap_count="$(grep -Fxc "unmap system_a" "${sim}/logs/lptools.log")"
    assert_eq "3" "$unmap_count" "lptools unmap retried once on clear + succeeded on remap"
}

test_sparse_image_rejected() {
    local sparse_dir="${TEST_ROOT}/t_sparse"
    local out_log="${TEST_ROOT}/t_sparse.log"
    mkdir -p "$sparse_dir"
    printf '\x3a\xff\x26\xed\x01\x00\x00\x00' > "${sparse_dir}/system.img"

    local rc=0
    "$MKOTA_BIN" \
        --device "Simulated Phone Pro" \
        --firmware "SIM-sparse" \
        --codename "SIM6871" \
        "$sparse_dir" "${TEST_ROOT}/stage-sparse" >"$out_log" 2>&1 || rc=$?

    assert_eq "1" "$rc" "mkota rejected sparse image"
    assert_file_contains "$out_log" "Android sparse image detected" "sparse image error logged"
}

test_super_corrupt_aborts_before_any_write() {
    local sim="${TEST_ROOT}/t_super_corrupt"
    create_recovery_sandbox "$sim"

    local rc=0
    SIM_LPTOOLS_FAIL="free" \
        run_recovery_install "$sim" "$ZIP_CRITICAL" || rc=$?

    assert_eq "1" "$rc" "aborted on corrupt super metadata"
    assert_file_contains "${sim}/logs/ui.log" "There may be an issue with your super partition" "super error reported"
    assert_file_not_contains "${sim}/logs/lptools.log" "clear-cow" "clear-cow did not run"
    assert_file_not_contains "${sim}/logs/lptools.log" "remove" "existing logical partitions were not removed"
    assert_eq "STALE_lk_a"   "$(cat "${sim}/dev/block/by-name/lk_a")"   "lk_a untouched"
    assert_eq "STALE_boot_a" "$(cat "${sim}/dev/block/by-name/boot_a")" "boot_a untouched"
    assert_eq "STALE_LP"     "$(cat "${sim}/lp_backing/system_a")"      "system_a untouched"
}

test_shrunk_super_does_not_fit_aborts_before_write() {
    local sim="${TEST_ROOT}/t_shrunk_too_small"
    create_recovery_sandbox "$sim"

    # Raw super is 16 MiB, LP super is shrunk to 2.5 MiB (allocatable ~0.5 MiB < ~1.01 MiB required)
    local rc=0
    SIM_LP_SUPER_SIZE=2621440 \
        run_recovery_install "$sim" "$ZIP_CRITICAL" || rc=$?

    assert_eq "1" "$rc" "aborted when shrunk super cannot fit package"
    assert_file_contains "${sim}/logs/ui.log" "smaller than raw super" "shrunk super mismatch reported"
    assert_file_contains "${sim}/logs/ui.log" "Flash the stock super.img first" "stock super guidance logged"
    assert_file_not_contains "${sim}/logs/lptools.log" "clear-cow" "no write operations executed"
    assert_eq "STALE_lk_a" "$(cat "${sim}/dev/block/by-name/lk_a")" "lk_a untouched"
    assert_eq "STALE_LP"   "$(cat "${sim}/lp_backing/system_a")"    "system_a untouched"
}

test_shrunk_super_still_fits_warns_and_succeeds() {
    local sim="${TEST_ROOT}/t_shrunk_fits"
    create_recovery_sandbox "$sim"

    # Raw super is 16 MiB, LP super is shrunk to 8 MiB (allocatable 6 MiB >= ~1.01 MiB required)
    SIM_LP_SUPER_SIZE=8388608 SIM_LP_GROUP_MAX=6291456 \
        run_recovery_install "$sim" "$ZIP_CRITICAL"

    assert_file_contains "${sim}/logs/ui.log" "continuing because package fits" "non-fatal shrunk super warning logged"
    assert_files_identical "${WORK_DIR}/lk.img"     "${sim}/dev/block/by-name/lk_a"   "lk_a flashed"
    assert_files_identical "${WORK_DIR}/system.img" "${sim}/dev/block/mapper/system_a" "system_a flashed"
}

test_default_mode_aborts_on_custom_partition_without_prompt() {
    local sim="${TEST_ROOT}/t_default_custom_abort"
    create_recovery_sandbox "$sim"

    # Total LP super = 16 MiB (allocatable 14 MiB), custom partition consumes 13.5 MiB -> only 0.5 MiB left
    truncate -s 14155776 "${sim}/lp_backing/my_product_a"
    ln -sf "${sim}/lp_backing/my_product_a" "${sim}/dev/block/mapper/my_product_a"

    local rc=0
    SIM_VOLUME_KEY="up" \
        run_recovery_install "$sim" "$ZIP_CRITICAL" || rc=$?

    assert_eq "1" "$rc" "default mode aborted without prompting on custom partition"
    assert_file_contains "${sim}/logs/ui.log" "my_product_a" "custom partition name logged"
    assert_file_not_contains "${sim}/logs/ui.log" "Listening to volume keys" "no volume key prompt in default mode"
    assert_file_not_contains "${sim}/logs/lptools.log" "clear-cow" "no write operations executed"
    assert_file_not_contains "${sim}/logs/lptools.log" "remove" "no partitions removed"
    [[ -f "${sim}/lp_backing/my_product_a" ]] || { echo "    FAIL: my_product_a was deleted in default mode" >&2; return 1; }
    assert_eq "STALE_lk_a" "$(cat "${sim}/dev/block/by-name/lk_a")" "lk_a untouched on abort"
    assert_eq "STALE_LP"   "$(cat "${sim}/lp_backing/system_a")"    "system_a untouched on abort"
}

test_full_super_auto_removes_custom_partition_without_prompt() {
    local sim="${TEST_ROOT}/t_fullsuper_custom_auto"
    create_recovery_sandbox "$sim"

    truncate -s 14155776 "${sim}/lp_backing/my_product_a"
    ln -sf "${sim}/lp_backing/my_product_a" "${sim}/dev/block/mapper/my_product_a"

    # Even with Vol-, --full-super removes custom partitions automatically without prompting
    SIM_VOLUME_KEY="down" \
        run_recovery_install "$sim" "$ZIP_FULL_SUPER"

    assert_file_contains "${sim}/logs/ui.log" "Full-super mode: will remove extra/custom logical partitions" "auto-remove logged"
    assert_file_contains "${sim}/logs/ui.log" "my_product_a" "custom partition name shown"
    assert_file_not_contains "${sim}/logs/ui.log" "Listening to volume keys" "no volume key prompt in full-super mode"
    assert_file_contains "${sim}/logs/lptools.log" "remove my_product_a" "lptools removed my_product_a"
    assert_file_not_contains "${sim}/logs/lptools.log" "unlimited-group" "unlimited-group not called unnecessarily"
    [[ ! -e "${sim}/lp_backing/my_product_a" ]] || { echo "    FAIL: my_product_a still exists" >&2; return 1; }
    assert_files_identical "${WORK_DIR}/system.img" "${sim}/dev/block/mapper/system_a" "system_a flashed after auto-cleanup"
}

test_full_super_recreates_shrunk_super_with_lpmake() {
    local sim="${TEST_ROOT}/t_fullsuper_recreate_shrunk"
    create_recovery_sandbox "$sim"

    # Raw super is 16 MiB, LP super is shrunk to 2.5 MiB -> full-super recreates super using lpmake
    SIM_LP_SUPER_SIZE=2621440 \
        run_recovery_install "$sim" "$ZIP_FULL_SUPER"

    assert_file_contains "${sim}/logs/ui.log" "full-super mode will recreate super using full raw capacity" "recreate notice logged"
    assert_file_contains "${sim}/logs/lpmake.log" "--device super:16777216" "lpmake used full raw super size"
    assert_file_contains "${sim}/logs/lpmake.log" "--group main_a:12582912 --group main_b:12582912" "lpmake preserved groups with active slot first"
    assert_file_contains "${sim}/logs/lpmake.log" "--virtual-ab" "lpmake preserved virtual-ab flag"
    [[ ! -e "${sim}/tmp/super_empty.img" ]] || { echo "    FAIL: super_empty.img not cleaned up" >&2; return 1; }
    assert_files_identical "${WORK_DIR}/lk.img"     "${sim}/dev/block/by-name/lk_a"   "lk_a flashed after recreate"
    assert_files_identical "${WORK_DIR}/system.img" "${sim}/dev/block/mapper/system_a" "system_a flashed after recreate"
}

test_full_super_recreates_corrupt_super_with_fallback_group() {
    local sim="${TEST_ROOT}/t_fullsuper_recreate_corrupt"
    create_recovery_sandbox "$sim"

    # Corrupt super LP metadata (lptools free fails) -> full-super recreates using --super-group fallback
    SIM_LPTOOLS_FAIL="free" \
        run_recovery_install "$sim" "$ZIP_FULL_SUPER"

    assert_file_contains "${sim}/logs/ui.log" "full-super mode will recreate super layout" "corrupt recreate logged"
    assert_file_contains "${sim}/logs/lpmake.log" "--device super:16777216" "lpmake used full raw super size"
    assert_file_contains "${sim}/logs/lpmake.log" "--group transsion_dynamic_partitions_a:12582912 --group transsion_dynamic_partitions_b:12582912" "lpmake used --super-group fallback with active slot first"
    assert_files_identical "${WORK_DIR}/system.img" "${sim}/dev/block/mapper/system_a" "system_a flashed after corrupt recreate"
}

test_full_super_aborts_before_write_when_lpmake_missing() {
    local sim="${TEST_ROOT}/t_fullsuper_no_lpmake"
    create_recovery_sandbox "$sim"
    rm -f "${sim}/bin/lpmake"

    local rc=0
    SIM_LP_SUPER_SIZE=2621440 \
        run_recovery_install "$sim" "$ZIP_FULL_SUPER" || rc=$?

    assert_eq "1" "$rc" "aborted cleanly when lpmake is unavailable"
    assert_file_contains "${sim}/logs/ui.log" "Flash the stock super.img first" "stock super guidance logged"
    assert_file_not_contains "${sim}/logs/lptools.log" "clear-cow" "no write operations executed"
    assert_eq "STALE_lk_a" "$(cat "${sim}/dev/block/by-name/lk_a")" "lk_a untouched"
}

test_group_max_size_unlocks_with_unlimited_group() {
    local sim="${TEST_ROOT}/t_group_unlock"
    create_recovery_sandbox "$sim"

    # Total LP super = 16 MiB (enough), but group max size = 512 KiB (< ~1.01 MiB required)
    SIM_LP_GROUP_MAX=524288 \
        run_recovery_install "$sim" "$ZIP_CRITICAL"

    assert_file_contains "${sim}/logs/ui.log" "will unlock group limit" "group unlock notice logged"
    assert_file_contains "${sim}/logs/lptools.log" "unlimited-group" "lptools unlimited-group called"
    assert_files_identical "${WORK_DIR}/system.img" "${sim}/dev/block/mapper/system_a" "system_a flashed after group unlock"
}

test_preflight_fallback_without_lpdump() {
    local sim="${TEST_ROOT}/t_no_lpdump"
    create_recovery_sandbox "$sim"
    rm -f "${sim}/bin/lpdump"

    # Write a real binary LP header showing shrunk 2.5 MiB super on 16 MiB raw super
    write_mock_lp_header "${sim}/dev/block/by-name/super" 2621440 2048

    local rc=0
    SIM_LP_SUPER_SIZE=2621440 \
        run_recovery_install "$sim" "$ZIP_CRITICAL" || rc=$?

    assert_eq "1" "$rc" "binary LP fallback detected shrunk super without lpdump"
    assert_file_contains "${sim}/logs/ui.log" "smaller than raw super" "binary fallback reported shrunk super"
    assert_file_not_contains "${sim}/logs/lptools.log" "clear-cow" "no write operations executed"

    # Now test custom partition auto-removal via /dev/block/mapper/* without lpdump (--full-super)
    local sim2="${TEST_ROOT}/t_no_lpdump_custom"
    create_recovery_sandbox "$sim2"
    rm -f "${sim2}/bin/lpdump" "${sim2}/bin/lpmake"
    write_mock_lp_header "${sim2}/dev/block/by-name/super" 16777216 2048
    truncate -s 14155776 "${sim2}/lp_backing/custom_ext_a"
    ln -sf "${sim2}/lp_backing/custom_ext_a" "${sim2}/dev/block/mapper/custom_ext_a"

    run_recovery_install "$sim2" "$ZIP_FULL_SUPER"

    assert_file_contains "${sim2}/logs/ui.log" "custom_ext_a" "mapper fallback detected custom_ext_a"
    assert_file_contains "${sim2}/logs/lptools.log" "remove custom_ext_a" "lptools removed custom_ext_a"
    assert_files_identical "${WORK_DIR}/system.img" "${sim2}/dev/block/mapper/system_a" "system_a flashed via mapper fallback"
}

test_lptools_create_failure_leaves_firmware_untouched() {
    local sim="${TEST_ROOT}/t_create_fail_safe"
    create_recovery_sandbox "$sim"

    local rc=0
    SIM_LPTOOLS_FAIL="create" \
        run_recovery_install "$sim" "$ZIP_CRITICAL" || rc=$?

    assert_eq "1" "$rc" "aborted on lptools create failure"
    assert_file_contains "${sim}/logs/ui.log" "Exit status 42 detected" "check_exit reported exit status"
    assert_eq "STALE_lk_a"   "$(cat "${sim}/dev/block/by-name/lk_a")"   "lk_a untouched when super alloc fails"
    assert_eq "STALE_lk_b"   "$(cat "${sim}/dev/block/by-name/lk_b")"   "lk_b untouched when super alloc fails"
    assert_eq "STALE_boot_a" "$(cat "${sim}/dev/block/by-name/boot_a")" "boot_a untouched when super alloc fails"
}

test_firmware_only_zip_skips_lptools() {
    local fw_dir="${TEST_ROOT}/fw_only_work"
    mkdir -p "$fw_dir"
    cp "${WORK_DIR}/lk.img" "${WORK_DIR}/boot.img" "$fw_dir/"

    "$MKOTA_BIN" \
        --device "Simulated Phone Pro" \
        --firmware "SIM-fwonly" \
        --codename "SIM6871" \
        --verify critical \
        "$fw_dir" "${TEST_ROOT}/stage-fwonly" >/dev/null 2>&1

    local sim="${TEST_ROOT}/t_fw_only"
    create_recovery_sandbox "$sim"

    run_recovery_install "$sim" "${fw_dir}/SIM-fwonly-recovery-ab.zip"

    [[ ! -f "${sim}/logs/lptools.log" ]] || { echo "    FAIL: lptools ran for firmware/boot-only ZIP" >&2; return 1; }
    assert_files_identical "${WORK_DIR}/lk.img"   "${sim}/dev/block/by-name/lk_a"   "lk_a flashed"
    assert_files_identical "${WORK_DIR}/boot.img" "${sim}/dev/block/by-name/boot_b" "boot_b flashed"
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
main() {
    printf 'Building mkota test fixtures...\n'
    build_fixtures

    printf 'Running recovery install simulation tests (%s)...\n\n' "$POSIX_SH"
    run_test test_full_install_verify_critical_slot_a
    run_test test_full_install_verify_all_slot_b_fallback_prop
    run_test test_full_install_verify_none
    run_test test_lptools_deferred_map_before_flash
    run_test test_device_mismatch_abort_vol_down
    run_test test_device_mismatch_continue_vol_up
    run_test test_unknown_boot_slot_aborts_before_lptools
    run_test test_missing_slot_b_device_aborts
    run_test test_sha256_mismatch_detected
    run_test test_super_size_mismatch_detected
    run_test test_lptools_failure_triggers_check_exit
    run_test test_busybox_dd_hash_fallback
    run_test test_device_match_via_fallback_prop_when_device_differs
    run_test test_lptools_transient_unmap_busy_retries
    run_test test_sparse_image_rejected
    run_test test_super_corrupt_aborts_before_any_write
    run_test test_shrunk_super_does_not_fit_aborts_before_write
    run_test test_shrunk_super_still_fits_warns_and_succeeds
    run_test test_default_mode_aborts_on_custom_partition_without_prompt
    run_test test_full_super_auto_removes_custom_partition_without_prompt
    run_test test_full_super_recreates_shrunk_super_with_lpmake
    run_test test_full_super_recreates_corrupt_super_with_fallback_group
    run_test test_full_super_aborts_before_write_when_lpmake_missing
    run_test test_group_max_size_unlocks_with_unlimited_group
    run_test test_preflight_fallback_without_lpdump
    run_test test_lptools_create_failure_leaves_firmware_untouched
    run_test test_firmware_only_zip_skips_lptools

    printf '\nSummary: %d passed, %d failed\n' "$PASS_COUNT" "$FAIL_COUNT"
    (( FAIL_COUNT == 0 ))
}

main "$@"
