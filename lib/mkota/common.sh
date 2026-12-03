# shellcheck shell=bash
# ---------------------------------------------------------------------------
# lib/mkota/common.sh — Partition tables, logging, cleanup, and host helpers
# ---------------------------------------------------------------------------

# Partition lists (single source of truth for discovery, staging & umount)
readonly -a SUPER_PARTITIONS=(
    "system" "vendor" "product"
    "system_dlkm" "system_ext" "vendor_dlkm" "odm_dlkm" "odm"
)
readonly -a SUPER_TR_PARTITIONS=(
    "tr_carrier" "tr_company" "tr_mi" "tr_overlayfs"
    "tr_preload" "tr_product" "tr_region" "tr_theme"
    "tr_manifest" "tr_misc"
)
readonly -a ALL_SUPER_PARTITIONS=(
    "${SUPER_PARTITIONS[@]}"
    "${SUPER_TR_PARTITIONS[@]}"
)
readonly -a SYSTEMS=(
    "boot" "dtbo" "init_boot"
    "vendor_boot" "vbmeta" "vbmeta_system" "vbmeta_vendor"
)
readonly -a FIRMWARES=(
    "apusys" "cam_vpu1" "cam_vpu2" "cam_vpu3" "ccu"
    "connsys_bt" "dpm" "gpueb" "gz" "lk" "logo" "mcf_ota"
    "mcupm" "md1img" "mvpu_algo" "pi_img" "preloader_raw"
    "scp" "spmfw" "sspm" "tee" "tkv" "vcp"
)

# ---------------------------------------------------------------------------
# Terminal colours (enabled per stream only when attached to a TTY)
# ---------------------------------------------------------------------------
STDOUT_GREEN=''
STDOUT_BLUE=''
STDOUT_NC=''
STDERR_YELLOW=''
STDERR_RED=''
STDERR_NC=''

init_colors() {
    [[ -z "${NO_COLOR:-}" ]] || return 0

    if [[ -t 1 ]]; then
        STDOUT_GREEN='\033[0;32m'
        STDOUT_BLUE='\033[0;34m'
        STDOUT_NC='\033[0m'
    fi
    if [[ -t 2 ]]; then
        STDERR_YELLOW='\033[1;33m'
        STDERR_RED='\033[0;31m'
        STDERR_NC='\033[0m'
    fi
}

# ---------------------------------------------------------------------------
# Logging & error helpers
# ---------------------------------------------------------------------------
log() {
    local level="$1"
    local message="$2"
    case "$level" in
        INFO)    printf '%b %s\n' "${STDOUT_BLUE}[INFO]${STDOUT_NC}" "$message" ;;
        SUCCESS) printf '%b %s\n' "${STDOUT_GREEN}[SUCCESS]${STDOUT_NC}" "$message" ;;
        WARNING) printf '%b %s\n' "${STDERR_YELLOW}[WARNING]${STDERR_NC}" "$message" >&2 ;;
        ERROR)   printf '%b %s\n' "${STDERR_RED}[ERROR]${STDERR_NC}" "$message" >&2 ;;
    esac
}

die() {
    log "ERROR" "$1"
    exit 1
}

# ---------------------------------------------------------------------------
# Cleanup & signal handling
# ---------------------------------------------------------------------------
declare -a BACKGROUND_PIDS=()
declare -a CLEANUP_DIRS=()
declare -a CLEANUP_EMPTY_DIRS=()
declare -a CLEANUP_FILES=()

cleanup() {
    local exit_code=$?
    local pid dir file

    for pid in "${BACKGROUND_PIDS[@]}"; do
        if kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        fi
    done

    for dir in "${CLEANUP_DIRS[@]}"; do
        if [[ -d "$dir" ]]; then
            (( PRINT_UPDATE_BINARY )) || log "INFO" "Cleaning up temporary directory: $dir"
            rm -rf -- "$dir"
        fi
    done

    for dir in "${CLEANUP_EMPTY_DIRS[@]}"; do
        [[ -d "$dir" ]] && rmdir -- "$dir" 2>/dev/null || true
    done

    for file in "${CLEANUP_FILES[@]}"; do
        [[ -f "$file" ]] && rm -f -- "$file"
    done

    return "$exit_code"
}

register_traps() {
    trap cleanup EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
}

# ---------------------------------------------------------------------------
# Filesystem, hashing & dependency helpers
# ---------------------------------------------------------------------------
resolve_directory() {
    local dir="$1"
    [[ -d "$dir" ]] || die "Directory not found: $dir"
    (cd -- "$dir" && pwd -P) || die "Failed to resolve path for: $dir"
}

get_file_size() {
    stat -c %s "$1" 2>/dev/null || stat -f %z "$1" 2>/dev/null \
        || die "Failed to determine file size for: $1"
}

is_sparse_image() {
    local file="$1"
    local magic=""
    if command -v od >/dev/null 2>&1; then
        magic="$(od -An -tx1 -N4 -- "$file" 2>/dev/null | tr -d ' \t\n\r')"
    fi
    [[ "$magic" == "3aff26ed" ]]
}

get_file_sha256() {
    local file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum -- "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 -- "$file" | awk '{print $1}'
    else
        die "sha256sum (or shasum) is required for --verify=${VERIFY}"
    fi
}

# Escape a value for safe interpolation inside a double-quoted POSIX sh string.
escape_sh_double_quoted() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    value="${value//\$/\\\$}"
    value="${value//\`/\\\`}"
    printf '%s' "$value"
}

# Copy a file via hardlink when possible, falling back to a regular copy.
fast_copy() {
    local src="$1"
    local dest="$2"
    [[ -d "$dest" ]] && dest="${dest}/$(basename -- "$src")"
    ln -- "$src" "$dest" 2>/dev/null || cp -- "$src" "$dest"
}

ZSTD_BIN=""

check_dependencies() {
    local dep
    for dep in zip stat mktemp; do
        command -v "$dep" >/dev/null 2>&1 \
            || die "$dep is required but not installed. Please install it and try again."
    done

    if [[ "$VERIFY" != "none" ]]; then
        command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1 \
            || die "sha256sum (or shasum) is required for --verify=${VERIFY}."
    fi

    if command -v zstd >/dev/null 2>&1; then
        ZSTD_BIN="zstd"
    elif [[ -x "${SCRIPT_DIR}/zstd" ]]; then
        ZSTD_BIN="${SCRIPT_DIR}/zstd"
    else
        die "zstd is required but not installed (and not found at ${SCRIPT_DIR}/zstd)."
    fi
}

# ---------------------------------------------------------------------------
# Banner formatting
# ---------------------------------------------------------------------------
print_box_banner() {
    local color="$1"
    shift
    local -a lines=("$@")
    local width=44
    local line border

    for line in "${lines[@]}"; do
        (( ${#line} + 4 > width )) && width=$(( ${#line} + 4 ))
    done

    printf -v border '%*s' "$width" ''
    border="${border// /═}"

    printf '\n%b' "$color"
    printf '╔%s╗\n' "$border"
    for line in "${lines[@]}"; do
        printf '║  %-*s  ║\n' $(( width - 4 )) "$line"
    done
    printf '╚%s╝\n' "$border"
    printf '%b\n' "$STDOUT_NC"
}
