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

abort_super_error() {
    status="${1:-1}"
    ui_print "Error: Exit status $status detected. There may be an issue with your super partition. Flash the stock super.img first, then retry. Exiting..."
    exit 1
}

check_exit() {
    status=$?
    if [ "$status" -ne 0 ]; then
        abort_super_error "$status"
    fi
}

format_size_info() {
    bytes="$1"
    if [ "$bytes" -ge 1048576 ]; then
        printf '%s MB (%s bytes)' "$((bytes / 1048576))" "$bytes"
    else
        printf '%s bytes' "$bytes"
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
# Pre-flight checks (read-only on device partitions — before any write)
# ---------------------------------------------------------------------------
check_block_devices_ab() {
    for base_name in "$@"; do
        dest_a="/dev/block/by-name/${base_name}_a"
        dest_b="/dev/block/by-name/${base_name}_b"
        if [ ! -b "$dest_a" ] || [ ! -b "$dest_b" ]; then
            ui_print "Error: Target A/B block devices for ${base_name} not found (${dest_a}, ${dest_b})"
            exit 1
        fi
    done
}

read_le_hex() {
    dd if="$1" bs=1 skip="$2" count="$3" 2>/dev/null \
        | od -An -tx1 2>/dev/null \
        | awk -v cnt="$3" '{
            for (i = 1; i <= NF; i++) b[++n] = $i
        } END {
            if (n != cnt) exit 1
            out = ""
            for (i = n; i >= 1; i--) out = out b[i]
            printf "%s\n", out
        }'
}

read_lp_super_info_raw() {
    raw_dev="$1"
    raw_slot="$2"

    geom_magic=$(read_le_hex "$raw_dev" 4096 4) || return 1
    [ "$geom_magic" = "616c4467" ] || return 1

    max_size_hex=$(read_le_hex "$raw_dev" 4136 4) || return 1
    slot_cnt_hex=$(read_le_hex "$raw_dev" 4140 4) || return 1
    lp_max_size=$((0x${max_size_hex}))
    lp_slot_cnt=$((0x${slot_cnt_hex}))

    hdr_off=12288
    if [ "$raw_slot" = "_b" ] && [ "$lp_slot_cnt" -ge 2 ] && [ "$lp_max_size" -gt 0 ]; then
        alt_off=$((12288 + lp_max_size))
        alt_magic=$(read_le_hex "$raw_dev" "$alt_off" 4 2>/dev/null || echo "")
        if [ "$alt_magic" = "414c5030" ]; then
            hdr_off="$alt_off"
        fi
    fi

    hdr_magic=$(read_le_hex "$raw_dev" "$hdr_off" 4) || return 1
    [ "$hdr_magic" = "414c5030" ] || return 1

    hdr_size_hex=$(read_le_hex "$raw_dev" $((hdr_off + 8)) 4) || return 1
    bdev_off_hex=$(read_le_hex "$raw_dev" $((hdr_off + 116)) 4) || return 1
    bdev_cnt_hex=$(read_le_hex "$raw_dev" $((hdr_off + 120)) 4) || return 1
    lp_hdr_size=$((0x${hdr_size_hex}))
    lp_bdev_off=$((0x${bdev_off_hex}))
    lp_bdev_cnt=$((0x${bdev_cnt_hex}))
    [ "$lp_bdev_cnt" -ge 1 ] || return 1

    bdev0=$((hdr_off + lp_hdr_size + lp_bdev_off))
    first_sec_hex=$(read_le_hex "$raw_dev" "$bdev0" 8) || return 1
    bdev_size_hex=$(read_le_hex "$raw_dev" $((bdev0 + 16)) 8) || return 1
    printf '%s %s\n' "$((0x${bdev_size_hex}))" "$((0x${first_sec_hex}))"
}

inspect_super_via_lpdump() {
    dump_dev="$1"
    dump_slot="${2:-_a}"
    dump_slot_idx=0
    [ "$dump_slot" = "_b" ] && dump_slot_idx=1
    lpdump_out=$(lpdump -s "$dump_slot_idx" "$dump_dev" 2>/dev/null || lpdump "$dump_dev" 2>/dev/null) || return 1
    printf '%s\n' "$lpdump_out" | awk '
        function flush_rec() {
            if (sec == "part" && cur_name != "") {
                printf "PART %s %.0f\n", cur_name, cur_sectors * 512
            } else if (sec == "bdev" && bdev_size > 0 && !bdev_emitted) {
                if (bdev_name == "super" || bdev_name == "") {
                    printf "BDEV %.0f %.0f\n", bdev_size, bdev_first
                    bdev_emitted = 1
                }
            } else if (sec == "group" && grp_name != "") {
                printf "GROUP %s %.0f\n", grp_name, grp_max
            }
            cur_name = ""; cur_sectors = 0
            bdev_name = ""; bdev_first = 0; bdev_size = 0
            grp_name = ""; grp_max = 0
        }
        /^Partition table:/       { flush_rec(); sec = "part";   next }
        /^Super partition layout:/ { flush_rec(); sec = "layout"; next }
        /^Block device table:/    { flush_rec(); sec = "bdev";   next }
        /^Group table:/           { flush_rec(); sec = "group";  next }
        /^----/                   { flush_rec(); next }
        sec == "part" {
            if ($1 == "Name:") {
                cur_name = $2
                cur_sectors = 0
            } else if ($2 == ".." && $4 == "linear") {
                cur_sectors += ($3 - $1 + 1)
            }
            next
        }
        sec == "bdev" {
            if ($1 == "Partition" && $2 == "name:") {
                bdev_name = $3
            } else if ($1 == "First" && $2 == "sector:") {
                bdev_first = $3
            } else if ($1 == "Size:") {
                bdev_size = $2
            }
            next
        }
        sec == "group" {
            if ($1 == "Name:") {
                grp_name = $2
            } else if ($1 == "Maximum" && $2 == "size:") {
                grp_max = $3
            }
            next
        }
        END { flush_rec() }
    '
}

inspect_mapper_partitions() {
    command -v blockdev >/dev/null 2>&1 || return 0
    for mdev in /dev/block/mapper/*; do
        [ -b "$mdev" ] || continue
        mname="${mdev##*/}"
        case "$mname" in
            control|userdata|metadata|scratch|dm-*|*-verity|*_verity) continue ;;
        esac
        msize=$(blockdev --getsize64 "$mdev" 2>/dev/null || echo "")
        case "$msize" in
            ''|*[!0-9]*) continue ;;
        esac
        printf 'PART %s %s\n' "$mname" "$msize"
    done
}

check_super_partition() {
    chk_slot="$1"
    chk_other_slot="$2"
    required_bytes="$3"
    shift 3
    target_parts="$*"

    EXTRA_SUPER_PARTITIONS=""
    NEED_UNLIMITED_GROUP=0

    ui_print "Checking super partition..."

    if ! command -v lptools >/dev/null 2>&1; then
        ui_print "Error: lptools not found in recovery. Exiting..."
        exit 1
    fi

    super_dev="/dev/block/by-name/super"
    if [ ! -b "$super_dev" ]; then
        ui_print "Error: Super block device $super_dev not found"
        abort_super_error 1
    fi

    # Read-only lptools check: immediately aborts before any write if LP metadata is broken
    lp_free_out=$(lptools free 2>&1)
    check_exit
    lp_free_bytes=$(printf '%s\n' "$lp_free_out" | sed -n 's/.*[Ff]ree space:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -n 1)
    case "$lp_free_bytes" in
        ''|*[!0-9]*) lp_free_bytes="" ;;
    esac

    raw_super_bytes=""
    if command -v blockdev >/dev/null 2>&1; then
        raw_super_bytes=$(blockdev --getsize64 "$super_dev" 2>/dev/null || echo "")
        case "$raw_super_bytes" in
            ''|*[!0-9]*) raw_super_bytes="" ;;
        esac
    fi

    lp_super_bytes=""
    lp_first_sector=""
    lp_group_max_bytes=""
    lp_group_fallback_max=""
    have_lpdump_parts=0
    target_reclaim=0
    extra_reclaim=0
    extra_parts=""
    extra_summary=""

    part_records=""
    if command -v lpdump >/dev/null 2>&1; then
        lpdump_parsed=$(inspect_super_via_lpdump "$super_dev" "$chk_slot" 2>/dev/null || echo "")
        old_ifs="$IFS"
        IFS='
'
        for rec in $lpdump_parsed; do
            IFS="$old_ifs"
            # shellcheck disable=SC2086
            set -- $rec
            case "$1" in
                BDEV)
                    lp_super_bytes="$2"
                    lp_first_sector="$3"
                    ;;
                GROUP)
                    case "$2" in
                        default|cow) ;;
                        *"$chk_slot")
                            lp_group_max_bytes="$3"
                            ;;
                        *"$chk_other_slot") ;;
                        *)
                            [ -z "$lp_group_fallback_max" ] && lp_group_fallback_max="$3"
                            ;;
                    esac
                    ;;
                PART)
                    have_lpdump_parts=1
                    part_records="${part_records}${part_records:+
}${2} ${3}"
                    ;;
            esac
            IFS='
'
        done
        IFS="$old_ifs"
        if [ -z "$lp_group_max_bytes" ] && [ -n "$lp_group_fallback_max" ]; then
            lp_group_max_bytes="$lp_group_fallback_max"
        fi
    fi

    if [ -z "$lp_super_bytes" ]; then
        raw_lp_info=$(read_lp_super_info_raw "$super_dev" "$chk_slot" 2>/dev/null || echo "")
        if [ -n "$raw_lp_info" ]; then
            lp_super_bytes="${raw_lp_info%% *}"
            lp_first_sector="${raw_lp_info#* }"
        fi
    fi

    if [ "$have_lpdump_parts" -eq 0 ]; then
        mapper_parsed=$(inspect_mapper_partitions)
        old_ifs="$IFS"
        IFS='
'
        for rec in $mapper_parsed; do
            IFS="$old_ifs"
            # shellcheck disable=SC2086
            set -- $rec
            if [ "$1" = "PART" ]; then
                part_records="${part_records}${part_records:+
}${2} ${3}"
            fi
            IFS='
'
        done
        IFS="$old_ifs"
    fi

    if [ -n "$part_records" ]; then
        old_ifs="$IFS"
        IFS='
'
        for prec in $part_records; do
            IFS="$old_ifs"
            # shellcheck disable=SC2086
            set -- $prec
            pname="$1"
            psize="$2"
            case "$pname" in
                *-cow|*_cow)
                    target_reclaim=$((target_reclaim + psize))
                    IFS='
'
                    continue
                    ;;
                *_a) pbase="${pname%_a}" ;;
                *_b) pbase="${pname%_b}" ;;
                *)   pbase="$pname" ;;
            esac

            case " $target_parts " in
                *" $pbase "*)
                    target_reclaim=$((target_reclaim + psize))
                    ;;
                *)
                    if [ "$psize" -gt 0 ]; then
                        extra_parts="${extra_parts}${extra_parts:+ }${pname}"
                        extra_reclaim=$((extra_reclaim + psize))
                        extra_summary="${extra_summary}${extra_summary:+, }${pname} ($(format_size_info "$psize"))"
                    fi
                    ;;
            esac
            IFS='
'
        done
        IFS="$old_ifs"
    fi

    lp_allocatable=""
    if [ -n "$lp_super_bytes" ]; then
        lp_overhead=0
        if [ -n "$lp_first_sector" ] && [ "$lp_first_sector" -gt 0 ]; then
            lp_overhead=$((lp_first_sector * 512 * 2))
        fi
        if [ "$lp_super_bytes" -gt "$lp_overhead" ]; then
            lp_allocatable=$((lp_super_bytes - lp_overhead))
        else
            lp_allocatable=0
        fi
    fi

    if [ -n "$raw_super_bytes" ] && [ "$raw_super_bytes" -lt "$required_bytes" ]; then
        ui_print "- Raw super partition ($(format_size_info "$raw_super_bytes")) is smaller than required size ($(format_size_info "$required_bytes"))."
        abort_super_error 1
    fi

    if [ -n "$lp_allocatable" ]; then
        if [ "$lp_allocatable" -lt "$required_bytes" ]; then
            if [ -n "$raw_super_bytes" ] && [ "$lp_super_bytes" -lt "$raw_super_bytes" ]; then
                ui_print "- Dynamic super LP size ($(format_size_info "$lp_super_bytes")) is smaller than raw super ($(format_size_info "$raw_super_bytes")) and cannot fit required size ($(format_size_info "$required_bytes"))."
            else
                ui_print "- Dynamic super allocatable size ($(format_size_info "$lp_allocatable")) is smaller than required size ($(format_size_info "$required_bytes"))."
            fi
            abort_super_error 1
        elif [ -n "$raw_super_bytes" ] && [ $((lp_super_bytes + 4194304)) -lt "$raw_super_bytes" ]; then
            ui_print "- Warning: Dynamic super LP size ($(format_size_info "$lp_super_bytes")) is smaller than raw super ($(format_size_info "$raw_super_bytes")), continuing because package fits ($(format_size_info "$required_bytes"))."
        fi
    fi

    avail_without_extra=""
    if [ "$have_lpdump_parts" -eq 1 ] && [ -n "$lp_allocatable" ]; then
        if [ "$lp_allocatable" -gt "$extra_reclaim" ]; then
            avail_without_extra=$((lp_allocatable - extra_reclaim))
        else
            avail_without_extra=0
        fi
    elif [ -n "$lp_free_bytes" ]; then
        avail_without_extra=$((lp_free_bytes + target_reclaim))
    fi

    if [ -n "$avail_without_extra" ] && [ "$avail_without_extra" -lt "$required_bytes" ]; then
        if [ -n "$extra_parts" ] && [ $((avail_without_extra + extra_reclaim)) -ge "$required_bytes" ]; then
            ui_print "- Insufficient free space in super without removing extra/custom logical partitions."
            ui_print "  Required : $(format_size_info "$required_bytes")"
            ui_print "  Available: $(format_size_info "$avail_without_extra") (+$(format_size_info "$extra_reclaim") in extra partitions)"
            ui_print "  Extra    : $extra_summary"
            ui_print "- Remove these extra logical partitions to free space and continue flashing?"
            if ! get_volume_key; then
                ui_print "- You chose to abort flashing."
                exit 1
            fi
            ui_print "- You chose to remove extra logical partitions and continue flashing."
            EXTRA_SUPER_PARTITIONS="$extra_parts"
        else
            ui_print "- Insufficient free space in super: available $(format_size_info "$avail_without_extra"), required $(format_size_info "$required_bytes")."
            abort_super_error 1
        fi
    fi

    remaining_extra="$extra_reclaim"
    [ -n "$EXTRA_SUPER_PARTITIONS" ] && remaining_extra=0
    if [ -n "$lp_group_max_bytes" ] && [ "$lp_group_max_bytes" -gt 0 ]; then
        if [ "$lp_group_max_bytes" -lt "$required_bytes" ]; then
            ui_print "- Dynamic partition group limit ($(format_size_info "$lp_group_max_bytes")) is smaller than required ($(format_size_info "$required_bytes")); will unlock group limit."
            NEED_UNLIMITED_GROUP=1
        elif [ "$lp_group_max_bytes" -lt $((required_bytes + remaining_extra)) ]; then
            ui_print "- Dynamic partition group headroom is tight with existing partitions; will unlock group limit."
            NEED_UNLIMITED_GROUP=1
        fi
    fi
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

prepare_super_partitions() {
    lptools clear-cow || check_exit

    if [ "${NEED_UNLIMITED_GROUP:-0}" = "1" ]; then
        ui_print "- Removing dynamic partition group size limit"
        lptools unlimited-group || check_exit
    fi

    if [ -n "${EXTRA_SUPER_PARTITIONS:-}" ]; then
        ui_print "- Removing extra/custom logical partitions to free space..."
        for extra_part in $EXTRA_SUPER_PARTITIONS; do
            ui_print "  - Removing $extra_part"
            case "$extra_part" in
                *_a) extra_mp="/${extra_part%_a}" ;;
                *_b) extra_mp="/${extra_part%_b}" ;;
                *)   extra_mp="/${extra_part}" ;;
            esac
            umount "$extra_mp" 2>/dev/null || true
            unmap_logical_partition "$extra_part"
            lptools remove "$extra_part" || check_exit
        done
    fi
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
