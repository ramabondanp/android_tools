# shellcheck shell=sh
# ---------------------------------------------------------------------------
# Recovery runtime helpers (embedded verbatim into META-INF/.../update-binary)
#
# Expected globals defined by the generated header:
#   OUTFD, ZIPFILE, ROM_DEVICE, ROM_FIRMWARE, ROM_CODENAME, UNMOUNT_POINTS
# ---------------------------------------------------------------------------

trap 'rm -f /tmp/META-INF/zstd' EXIT

ui_print() {
    printf 'ui_print %s\nui_print\n' "$1" >>"$OUTFD"
}

check_exit() {
    status=$?
    if [ "$status" -ne 0 ]; then
        ui_print "Error: Exit status $status detected. There may be an issue with your super partition. Flash the stock super.img first, then retry. Exiting..."
        exit 1
    fi
}

wait_for_block_device() {
    target="$1"
    retries=3
    while [ ! -b "$target" ] && [ "$retries" -gt 0 ]; do
        sleep 1
        retries=$((retries - 1))
    done
    [ -b "$target" ]
}

# ---------------------------------------------------------------------------
# UI & device checks
# ---------------------------------------------------------------------------
print_banner() {
    ui_print " "
    ui_print "============================================"
    ui_print "██████     ██████     ██████  "
    ui_print "██   ██    ██   ██    ██   ██ "
    ui_print "██████     ██████     ██████  "
    ui_print "██   ██    ██   ██    ██      "
    ui_print "██   ██ ██ ██████  ██ ██      "
    ui_print " "
    ui_print "Flashable ROM by ramabondanp"
    ui_print "Device : ${ROM_DEVICE}"
    ui_print "Version: ${ROM_FIRMWARE}"
    ui_print "============================================"
}

get_volume_key() {
    ui_print "- Listening to volume keys. Press [+] for 'Yes' and [-] for 'No'"
    while true; do
        key_info=$(getevent -qlc 1 | grep KEY_VOLUME)
        [ -z "$key_info" ] && continue
        case "$key_info" in
            *KEY_VOLUMEUP*) return 0 ;;
            *)              return 1 ;;
        esac
    done
}

check_device() {
    device_props="$(getprop ro.product.device)
$(getprop ro.build.product)
$(getprop ro.product.name)"

    if ! printf '%s\n' "$device_props" | grep -iqF -- "$ROM_CODENAME"; then
        ui_print "- Device code verification failed. Please double-check if this package matches your device model."
        ui_print "- Flashing the wrong package may cause bricking, and you will bear the consequences. Do you want to continue flashing?"
        if ! get_volume_key; then
            ui_print "- You chose to abort flashing."
            exit 1
        fi
        ui_print "- You chose to continue flashing."
    fi
}

# ---------------------------------------------------------------------------
# Recovery environment setup
# ---------------------------------------------------------------------------
extract_zstd() {
    unzip -o "$ZIPFILE" META-INF/zstd -d /tmp || {
        ui_print "Error: Failed to extract zstd binary"
        exit 1
    }
    chmod 0755 /tmp/META-INF/zstd || {
        ui_print "Error: Failed to set permissions on zstd binary"
        exit 1
    }
}

unmount_partitions() {
    for mp in $UNMOUNT_POINTS; do
        umount "$mp" 2>/dev/null || true
    done
}

detect_boot_slot() {
    ui_print " "
    SLOT=$(getprop ro.boot.slot_suffix)
    if [ -z "$SLOT" ]; then
        raw_slot=$(getprop ro.boot.slot)
        [ -n "$raw_slot" ] && SLOT="_${raw_slot#_}"
    fi
    ui_print "Checking boot slot... ${SLOT}"

    case "$SLOT" in
        "_a") OTHER_SLOT="_b" ;;
        "_b") OTHER_SLOT="_a" ;;
        *)    ui_print "- Unknown boot slot: $SLOT"; exit 1 ;;
    esac
}

# ---------------------------------------------------------------------------
# Partition flashing helpers
# ---------------------------------------------------------------------------
flash_partition() {
    src="$1"
    dest="$2"
    msg="${3:-}"

    if [ ! -b "$dest" ]; then
        ui_print "Error: Target block device $dest not found"
        exit 1
    fi

    if [ "$#" -lt 3 ]; then
        partition_name="${dest##*/}"
        ui_print "- Flashing partition $partition_name"
    elif [ -n "$msg" ]; then
        ui_print "$msg"
    fi

    unzip -p "$ZIPFILE" "$src" >"$dest" || {
        ui_print "Error: Failed to flash $src to $dest"
        exit 1
    }
}

flash_partition_both_slots() {
    img_file="$1"
    base_name="$2"
    dest_a="/dev/block/by-name/${base_name}_a"
    dest_b="/dev/block/by-name/${base_name}_b"

    if [ ! -b "$dest_a" ] || [ ! -b "$dest_b" ]; then
        ui_print "Error: Target A/B block devices for ${base_name} not found (${dest_a}, ${dest_b})"
        exit 1
    fi

    flash_partition "$img_file" "$dest_a" "- Flashing partition ${base_name} to both slots"
    flash_partition "$img_file" "$dest_b" ""
}

flash_partition_zstd() {
    src="$1"
    dest="$2"
    partition_name="${dest##*/}"

    if ! wait_for_block_device "$dest"; then
        ui_print "Error: Target block device $dest not found"
        exit 1
    fi

    ui_print "- Flashing partition $partition_name"
    unzip -p "$ZIPFILE" "$src" | /tmp/META-INF/zstd -c -d >"$dest" || {
        ui_print "Error: Failed to flash compressed $src to $dest"
        exit 1
    }
}

# ---------------------------------------------------------------------------
# Dynamic super partition management (lptools)
# ---------------------------------------------------------------------------
unmap_logical_partition() {
    target_part="$1"
    retries=3
    while [ -b "/dev/block/mapper/${target_part}" ] && [ "$retries" -gt 0 ]; do
        lptools unmap "$target_part" >/dev/null 2>&1 && return 0
        sleep 1
        retries=$((retries - 1))
    done
    lptools unmap "$target_part" >/dev/null 2>&1 || true
}

clear_logical_partitions() {
    for partition in "$@"; do
        for slot in _a _b; do
            unmap_logical_partition "${partition}${slot}"
            lptools remove "${partition}${slot}" >/dev/null 2>&1 || true
        done
    done
}

create_logical_partitions() {
    target_slot="$1"
    other_slot="$2"
    shift 2

    for spec in "$@"; do
        partition="${spec%%:*}"
        size="${spec#*:}"
        lptools create "${partition}${target_slot}" "$size" || check_exit
        if [ ! -b "/dev/block/mapper/${partition}${target_slot}" ]; then
            lptools map "${partition}${target_slot}" \
                || wait_for_block_device "/dev/block/mapper/${partition}${target_slot}" \
                || check_exit
        fi
        lptools create "${partition}${other_slot}" 0 || true
    done
}

remap_logical_partitions() {
    slot="$1"
    shift

    sync
    for partition in "$@"; do
        unmap_logical_partition "${partition}${slot}"
        lptools map "${partition}${slot}" || check_exit
    done
}
