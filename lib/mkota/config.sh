# shellcheck shell=bash
# ---------------------------------------------------------------------------
# lib/mkota/config.sh — CLI option parsing & configuration resolution
#
# Configuration precedence (highest → lowest):
#   CLI flag > MKOTA_* env var > config file
# ---------------------------------------------------------------------------

CONFIG_FILE="${MKOTA_CONFIG:-}"
CONFIG_FILE_EXPLICIT=0
ACTIVE_CONFIG_FILE=""

DEVICE=""
FIRMWARE=""
CODENAME=""
VERIFY=""
FULL_SUPER=""
SUPER_GROUP=""
PRINT_UPDATE_BINARY=0

declare -A CLI_OVERRIDE=()
declare -a POSITIONAL_ARGS=()

usage() {
    cat <<EOF
Usage: ${SCRIPT_NAME} [options] <work_dir> <tmp_dir>

Options:
  --config <path>    Path to a configuration file defining DEVICE, FIRMWARE, CODENAME.
  --device <value>   Override device name for this invocation.
  --firmware <value> Override firmware version for this invocation.
  --codename <value> Override device codename for this invocation.
  --verify <mode>    Post-flash verification mode: critical (default), all, or none.
  --full-super       Full ROM mode: auto-remove extra/custom logical partitions when
                     space is tight and auto-recreate super via lpmake if needed.
  --super-group <name>
                     Fallback dynamic partition group name when recreating corrupt
                     super metadata with --full-super (default: main).
  --print-update-binary [work_dir] [tmp_dir]
                     Print the generated update-binary script to stdout.
  -h, --help         Show this message.

Environment overrides:
  MKOTA_DEVICE       Override device name.
  MKOTA_FIRMWARE     Override firmware version.
  MKOTA_CODENAME     Override device codename.
  MKOTA_VERIFY       Override verification mode (critical, all, none).
  MKOTA_FULL_SUPER   Set to 1 to enable --full-super mode (default: 0).
  MKOTA_SUPER_GROUP  Fallback dynamic partition group name (default: main).
  MKOTA_CONFIG       Default configuration file path.
EOF
}

parse_options() {
    POSITIONAL_ARGS=()

    while [[ $# -gt 0 ]]; do
        local opt="$1"
        local val=""
        local has_inline_val=0

        if [[ "$opt" == --*=* ]]; then
            val="${opt#*=}"
            opt="${opt%%=*}"
            has_inline_val=1
        fi

        case "$opt" in
            --config|--device|--firmware|--codename|--verify|--super-group)
                if (( ! has_inline_val )); then
                    [[ $# -ge 2 ]] || die "${opt} requires a non-empty value"
                    val="$2"
                    shift 2
                else
                    shift
                fi
                [[ -n "$val" ]] || die "${opt} requires a non-empty value"

                case "$opt" in
                    --config)      CONFIG_FILE="$val"; CONFIG_FILE_EXPLICIT=1 ;;
                    --device)      CLI_OVERRIDE[device]="$val" ;;
                    --firmware)    CLI_OVERRIDE[firmware]="$val" ;;
                    --codename)    CLI_OVERRIDE[codename]="$val" ;;
                    --verify)      CLI_OVERRIDE[verify]="$val" ;;
                    --super-group) CLI_OVERRIDE[super_group]="$val" ;;
                esac
                ;;
            --full-super)
                (( ! has_inline_val )) || die "--full-super does not take a value"
                CLI_OVERRIDE[full_super]="1"
                shift
                ;;
            --print-update-binary)
                (( ! has_inline_val )) || die "--print-update-binary does not take a value"
                PRINT_UPDATE_BINARY=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            --)
                shift
                POSITIONAL_ARGS+=("$@")
                return
                ;;
            -*)
                die "Unknown option: $1"
                ;;
            *)
                POSITIONAL_ARGS+=("$1")
                shift
                ;;
        esac
    done
}

load_configuration_file() {
    DEVICE=""
    FIRMWARE=""
    CODENAME=""
    VERIFY=""
    FULL_SUPER=""
    SUPER_GROUP=""
    ACTIVE_CONFIG_FILE=""

    if [[ -n "$CONFIG_FILE" ]] || (( CONFIG_FILE_EXPLICIT )); then
        [[ -f "$CONFIG_FILE" ]] || die "Configuration file not found: $CONFIG_FILE"
        ACTIVE_CONFIG_FILE="$CONFIG_FILE"
        # shellcheck disable=SC1090
        source "$CONFIG_FILE"
        return
    fi

    local -a search_paths=(
        "$PWD/mkota.conf"
        "$SCRIPT_DIR/mkota.conf"
    )
    if [[ -n "${XDG_CONFIG_HOME:-}" ]]; then
        search_paths+=("${XDG_CONFIG_HOME}/mkota/config")
    elif [[ -n "${HOME:-}" ]]; then
        search_paths+=("${HOME}/.config/mkota/config")
    fi

    local candidate
    for candidate in "${search_paths[@]}"; do
        [[ -n "$candidate" && -f "$candidate" ]] || continue
        ACTIVE_CONFIG_FILE="$candidate"
        # shellcheck disable=SC1090
        source "$candidate"
        break
    done
}

resolve_configuration() {
    # Snapshot caller's env overrides before sourcing any config file.
    local -A env_override=(
        [device]="${MKOTA_DEVICE:-}"
        [firmware]="${MKOTA_FIRMWARE:-}"
        [codename]="${MKOTA_CODENAME:-}"
        [verify]="${MKOTA_VERIFY:-}"
        [full_super]="${MKOTA_FULL_SUPER:-}"
        [super_group]="${MKOTA_SUPER_GROUP:-}"
    )

    load_configuration_file

    # Apply precedence: CLI flag > MKOTA_* env var > config file
    DEVICE="${CLI_OVERRIDE[device]:-${env_override[device]:-${DEVICE}}}"
    FIRMWARE="${CLI_OVERRIDE[firmware]:-${env_override[firmware]:-${FIRMWARE}}}"
    CODENAME="${CLI_OVERRIDE[codename]:-${env_override[codename]:-${CODENAME}}}"
    VERIFY="${CLI_OVERRIDE[verify]:-${env_override[verify]:-${VERIFY:-critical}}}"
    FULL_SUPER="${CLI_OVERRIDE[full_super]:-${env_override[full_super]:-${FULL_SUPER:-0}}}"
    SUPER_GROUP="${CLI_OVERRIDE[super_group]:-${env_override[super_group]:-${SUPER_GROUP:-main}}}"

    case "$VERIFY" in
        critical|all|none) ;;
        *) die "Invalid VERIFY mode '$VERIFY'. Expected one of: critical, all, none." ;;
    esac

    case "$FULL_SUPER" in
        0|1) ;;
        *) die "Invalid FULL_SUPER value '$FULL_SUPER'. Expected 0 or 1." ;;
    esac

    [[ "$SUPER_GROUP" != *[[:space:]]* ]] \
        || die "SUPER_GROUP must not contain whitespace: $SUPER_GROUP"

    if [[ -n "$ACTIVE_CONFIG_FILE" ]] && (( ! PRINT_UPDATE_BINARY )); then
        log "INFO" "Loaded configuration from $ACTIVE_CONFIG_FILE"
    fi

    [[ -n "$DEVICE" ]]   || die "DEVICE is not configured. Use --device, environment variables, or a config file."
    [[ -n "$FIRMWARE" ]] || die "FIRMWARE is not configured. Use --firmware, environment variables, or a config file."
    [[ -n "$CODENAME" ]] || die "CODENAME is not configured. Use --codename, environment variables, or a config file."
}
