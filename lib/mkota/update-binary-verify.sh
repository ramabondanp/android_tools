# shellcheck shell=sh
# ---------------------------------------------------------------------------
# Post-flash verification helpers (embedded when VERIFY != none)
# ---------------------------------------------------------------------------

hash_device_bytes() {
    target="$1"
    size="$2"

    if head -c 1 /dev/zero >/dev/null 2>&1; then
        head -c "$size" "$target" | sha256sum | cut -d ' ' -f 1
        return
    fi

    # Fallback for minimal BusyBox builds without head -c
    bs=1048576
    full=$((size / bs))
    rem=$((size % bs))
    k4=$((rem / 4096))
    tail_bytes=$((rem % 4096))
    {
        [ "$full" -gt 0 ] && dd if="$target" bs="$bs" count="$full" 2>/dev/null
        [ "$k4" -gt 0 ] && dd if="$target" bs=4096 skip=$((full * 256)) count="$k4" 2>/dev/null
        [ "$tail_bytes" -gt 0 ] && dd if="$target" bs=1 skip=$((full * bs + k4 * 4096)) count="$tail_bytes" 2>/dev/null
    } | sha256sum | cut -d ' ' -f 1
}

verify_partition_sha256() {
    dest="$1"
    size="$2"
    expected="$3"
    partition_name="${dest##*/}"

    if ! wait_for_block_device "$dest"; then
        ui_print "Error: Target block device $dest not found during verification"
        exit 1
    fi

    if ! command -v sha256sum >/dev/null 2>&1; then
        ui_print "- Warning: sha256sum not found in recovery, skipping hash check for $partition_name"
        return 0
    fi

    if command -v blockdev >/dev/null 2>&1; then
        blockdev --flushbufs "$dest" 2>/dev/null || true
    fi

    actual=$(hash_device_bytes "$dest" "$size")
    if [ "$actual" != "$expected" ]; then
        ui_print "Error: Post-flash SHA-256 mismatch on $partition_name"
        ui_print "  Expected: $expected"
        ui_print "  Actual  : $actual"
        exit 1
    fi
    ui_print "- Verified $partition_name (SHA-256 OK)"
}

verify_partition_both_slots() {
    base_name="$1"
    size="$2"
    expected="$3"

    verify_partition_sha256 "/dev/block/by-name/${base_name}_a" "$size" "$expected"
    verify_partition_sha256 "/dev/block/by-name/${base_name}_b" "$size" "$expected"
}

verify_super_sanity() {
    dest="$1"
    expected_size="$2"
    partition_name="${dest##*/}"

    if ! wait_for_block_device "$dest"; then
        ui_print "Error: Logical partition $partition_name not mapped after flashing ($dest)"
        exit 1
    fi

    if command -v blockdev >/dev/null 2>&1; then
        actual_size=$(blockdev --getsize64 "$dest" 2>/dev/null || echo "")
        if [ -n "$actual_size" ] && [ "$actual_size" -lt "$expected_size" ]; then
            ui_print "Error: Logical partition $partition_name size mismatch (device: $actual_size < image: $expected_size)"
            exit 1
        fi
    fi
    ui_print "- Verified $partition_name (mapped, size OK)"
}

verify_sha256_task() {
    spec="$1"
    kind="${spec%%:*}"
    rest="${spec#*:}"
    vname="${rest%%:*}"
    rest="${rest#*:}"
    vsize="${rest%%:*}"
    vsha="${rest#*:}"

    case "$kind" in
        ab)      verify_partition_both_slots "$vname" "$vsize" "$vsha" ;;
        logical) verify_partition_sha256 "/dev/block/mapper/${vname}${SLOT}" "$vsize" "$vsha" ;;
        *)       ui_print "Error: Unknown verification task kind: $kind"; exit 1 ;;
    esac
}
