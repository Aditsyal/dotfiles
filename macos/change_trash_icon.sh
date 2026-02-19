#!/usr/bin/env bash
# =============================================================================
# macOS Trash Customizer v2.0.0
#
# Technical Summary:
#   Utility for programmatic replacement of system Trash icons in Dock and Finder.
#   On Apple Silicon, it modifies the APFS system volume and blesses a new 
#   snapshot to persist changes across reboots (SSV bypass).
#
# Requirements:
#   - macOS 10.13+ (High Sierra)
#   - SIP and SSV must be disabled for system-level persistence.
#   - Root privileges (via sudo)
#
# Security Note:
#   Disabling SIP (System Integrity Protection) and SSV (Signed System Volume)
#   is necessary because macOS protects system-owned applications (Dock, Finder)
#   from any modification. Disabling these allows the script to mount the 
#   underlying APFS system volume as read-write and "bless" a new bootable 
#   snapshot containing your custom icons.
#
#   To disable: Boot into Recovery Mode (Cmd+R or hold Power) -> Terminal:
#     csrutil disable
#     csrutil authenticated-root disable
#
# MIT License | Copyright (c) 2026 Sense
# =============================================================================

set -Eeuo pipefail
IFS=$'\n\t'

if [[ -n "${BASH_VERSINFO:-}" ]] && (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )); then
    shopt -s inherit_errexit 2>/dev/null || true
fi

readonly VERSION="2.0.0"
readonly BACKUP_ROOT="/Users/Shared/MacOSCustomBackups"
readonly SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly SCRIPT_NAME="$(basename -- "${BASH_SOURCE[0]}")"
readonly SCRIPT_PATH="$SCRIPT_DIR/$SCRIPT_NAME"

readonly E_SUCCESS=0
readonly E_GENERAL=1
readonly E_NOROOT=65
readonly E_BADIMAGE=66
readonly E_DEPENDENCY=67
readonly E_VERSION=68

if [[ -t 1 ]]; then
    readonly RED=$'\e[0;31m'
    readonly GREEN=$'\e[0;32m'
    readonly YELLOW=$'\e[1;33m'
    readonly CYAN=$'\e[0;36m'
    readonly BOLD=$'\e[1m'
    readonly NC=$'\e[0m'
else
    readonly RED='' GREEN='' YELLOW='' CYAN='' BOLD='' NC=''
fi

DRY_RUN=false
VERBOSE=false
TRACE=false
MNT_POINT=""
WORKDIR=""
EMPTY_IMG_PATH=""
FULL_IMG_PATH=""

info()  { printf "${GREEN}[%s] INFO:${NC}  %s\n" "$(date +'%H:%M:%S')" "$*"; }
warn()  { printf "${YELLOW}[%s] WARN:${NC}  %s\n" "$(date +'%H:%M:%S')" "$*"; }
error() { printf "${RED}[%s] ERROR:${NC} %s\n" "$(date +'%H:%M:%S')" "$*" >&2; exit "$E_GENERAL"; }
step()  { printf "\n${CYAN}${BOLD}═══ %s ═══${NC}\n" "$*"; }

cleanup() {
    local -r exit_code=$?
    if [[ -n "${MNT_POINT:-}" ]]; then
        [[ "$VERBOSE" == "true" ]] && info "Cleaning up mount point: $MNT_POINT"
        sudo diskutil unmount force "$MNT_POINT" &>/dev/null || true
        rm -rf -- "$MNT_POINT"
    fi
    if [[ -d "${WORKDIR:-}" ]]; then
        [[ "$VERBOSE" == "true" ]] && info "Removing workspace: $WORKDIR"
        rm -rf -- "$WORKDIR"
    fi
    exit "$exit_code"
}

handle_error() {
    local -r line_no=$1
    local -r exit_code=$2
    [[ "$exit_code" -eq 0 ]] && return
    printf "\n${RED}${BOLD}FATAL ERROR at line %d (Exit Code: %d)${NC}\n" "$line_no" "$exit_code" >&2
}

trap 'handle_error $LINENO $?' ERR
trap cleanup EXIT SIGINT SIGTERM

check_root() {
    if [[ "$EUID" -ne 0 ]] && [[ "$DRY_RUN" == "false" ]]; then
        printf "${RED}Error: Root privileges required. Re-run with 'sudo'.${NC}\n" >&2
        exit "$E_NOROOT"
    fi
}

check_prerequisites() {
    step "Validating Environment"
    [[ "$(uname)" == "Darwin" ]] || error "macOS required."
    local -a deps=("sips" "iconutil" "diskutil" "bless" "shasum" "awk" "sed" "file" "bc")
    local missing_deps=()
    for dep in "${deps[@]}"; do
        command -v "$dep" &>/dev/null || missing_deps+=("$dep")
    done
    [[ ${#missing_deps[@]} -gt 0 ]] && { printf "${RED}Error: Missing dependencies: %s${NC}\n" "${missing_deps[*]}" >&2; exit "$E_DEPENDENCY"; }
    local version=$(sw_vers -productVersion)
    local major=$(echo "$version" | cut -d. -f1)
    local minor=$(echo "$version" | cut -d. -f2)
    [[ "$major" -lt 11 ]] && [[ "$minor" -lt 13 ]] && { printf "${RED}Error: macOS 10.13+ required. Found: %s${NC}\n" "$version" >&2; exit "$E_VERSION"; }
    info "Environment validated."
}

validate_image() {
    local -r img_path="$1"
    local -r label="$2"
    [[ ! -f "$img_path" ]] && { printf "${RED}Error: %s image not found: %s${NC}\n" "$label" "$img_path" >&2; exit "$E_BADIMAGE"; }
    if ! file -b --mime-type "$img_path" | grep -qiE "image/"; then
        printf "${RED}Error: %s file is not a supported image: %s${NC}\n" "$label" "$img_path" >&2
        exit "$E_BADIMAGE"
    fi
}

is_sip_disabled() { csrutil status 2>/dev/null | grep "disabled" >/dev/null; }
is_ssv_disabled() { csrutil authenticated-root status 2>/dev/null | grep "disabled" >/dev/null; }
is_apple_silicon() { [[ "$(uname -m)" == "arm64" ]]; }

png_to_icns() {
    local -r src="$1" 
    local -r out="$2"
    local -r iconset="${out%.icns}.iconset"
    mkdir -p "$iconset"
    [[ "$VERBOSE" == "true" ]] && info "Compiling .icns: $(basename "$src")"
    local -a sizes=(16 32 64 128 256 512)
    for sz in "${sizes[@]}"; do
        sips -z "$sz" "$sz" "$src" --out "$iconset/icon_${sz}x${sz}.png" &>/dev/null
        sips -z "$((sz*2))" "$((sz*2))" "$src" --out "$iconset/icon_${sz}x${sz}@2x.png" &>/dev/null
    done
    iconutil -c icns "$iconset" -o "$out"
    rm -rf -- "$iconset"
}

clear_icon_cache() {
    step "Clearing Icon Caches"
    check_root
    info "Stopping UI services..."
    local -a procs=("iconservicesd" "iconservicesagent" "Dock" "Finder")
    for proc in "${procs[@]}"; do
        if pgrep -x "$proc" &>/dev/null; then
            sudo killall "$proc" 2>/dev/null || true
            sleep 0.5
            sudo killall -9 "$proc" 2>/dev/null || true
        fi
    done
    info "Purging cache directories..."
    sudo rm -rf /Library/Caches/com.apple.iconservices.store &>/dev/null || true
    rm -rf "$HOME/Library/Caches/com.apple.dock.extra" &>/dev/null || true
    rm -f "$HOME/Library/Application Support/Dock/"*.db &>/dev/null || true
    info "Cache purge complete. Restarting UI."
}

mount_system_volume() {
    local snap_dev=$(diskutil info / | awk '/Device Node/ {print $NF}')
    local base_dev=$(echo "$snap_dev" | sed 's/s[0-9]*$//')
    MNT_POINT=$(mktemp -d)
    info "Mounting Base Volume: $base_dev"
    [[ "$DRY_RUN" == "false" ]] && { sudo mount -o nobrowse -t apfs "$base_dev" "$MNT_POINT" || error "Mount failed."; }
}

apply_via_system_patch() {
    step "Executing System Patch"
    check_root
    mount_system_volume
    local -r mnt="$MNT_POINT"
    local -r f_res="$mnt/System/Library/CoreServices/Finder.app/Contents/Resources"
    local -r d_res="$mnt/System/Library/CoreServices/Dock.app/Contents/Resources"
    [[ -d "$f_res" ]] || error "System resources missing."
    sudo mkdir -p "$BACKUP_ROOT"
    info "Backing up stock assets..."
    sudo cp -n "$f_res/Trash Empty.icns" "$BACKUP_ROOT/" 2>/dev/null || true
    sudo cp -n "$f_res/Trash Full.icns"  "$BACKUP_ROOT/" 2>/dev/null || true
    if [[ "$DRY_RUN" == "true" ]]; then
        info "[Dry Run] Patch phase skipped."
    else
        info "Replacing assets..."
        sudo cp -f "$EMPTY_ICNS" "$f_res/Trash Empty.icns"
        sudo cp -f "$FULL_ICNS" "$f_res/Trash Full.icns"
        local -a variants=("trashempty" "trashfull")
        for var in "${variants[@]}"; do
            local img="$([[ "$var" == "trashempty" ]] && echo "$EMPTY_IMG_PATH" || echo "$FULL_IMG_PATH")"
            sips -z 128 128 "$img" --out "$WORKDIR/${var}.png" &>/dev/null
            sips -z 256 256 "$img" --out "$WORKDIR/${var}@2x.png" &>/dev/null
            sudo cp -f "$WORKDIR/${var}.png" "$d_res/${var}.png"
            sudo cp -f "$WORKDIR/${var}.png" "$d_res/${var}2.png"
            sudo cp -f "$WORKDIR/${var}@2x.png" "$d_res/${var}@2x.png"
            sudo cp -f "$WORKDIR/${var}@2x.png" "$d_res/${var}2@2x.png"
        done
        step "Persisting Changes"
        if is_apple_silicon; then
            sudo bless --mount "$mnt" --bootefi --create-snapshot || warn "Bless failed."
        else
            sudo bless --folder "$mnt/System/Library/CoreServices" --bootefi --create-snapshot || warn "Bless failed."
        fi
    fi
}

restore_original() {
    step "Restoring Stock Icons"
    check_root
    [[ -d "$BACKUP_ROOT" ]] || error "No backup available."
    if is_sip_disabled && is_ssv_disabled; then
        mount_system_volume
        local -r mnt="$MNT_POINT"
        local -r f_res="$mnt/System/Library/CoreServices/Finder.app/Contents/Resources"
        local -r d_res="$mnt/System/Library/CoreServices/Dock.app/Contents/Resources"
        info "Restoring stock assets..."
        if [[ "$DRY_RUN" == "false" ]]; then
            sudo cp -f "$BACKUP_ROOT/Trash Empty.icns" "$f_res/" 2>/dev/null || true
            sudo cp -f "$BACKUP_ROOT/Trash Full.icns"  "$f_res/" 2>/dev/null || true
            sudo cp -f "$BACKUP_ROOT"/*.png "$d_res/" 2>/dev/null || true
            if is_apple_silicon; then
                sudo bless --mount "$mnt" --bootefi --create-snapshot || warn "Bless failed."
            else
                sudo bless --folder "$mnt/System/Library/CoreServices" --bootefi --create-snapshot || warn "Bless failed."
            fi
            info "Restore complete. Reboot required."
        else
            info "[Dry Run] Restore skipped."
        fi
    else
        error "SIP/SSV must be disabled for restoration."
    fi
}

show_help() {
    printf "%b" "${BOLD}macOS Trash Customizer v$VERSION${NC}\n"
    printf "Professional macOS icon customization utility.\n\n"
    printf "%b" "${BOLD}USAGE:${NC}\n"
    printf "  sudo ./%s [OPTIONS]\n\n" "$SCRIPT_NAME"
    printf "%b" "${BOLD}OPTIONS:${NC}\n"
    printf "  -e, --empty FILE  Path to image for Empty Trash\n"
    printf "  -f, --full FILE   Path to image for Full Trash\n"
    printf "  -h, --help        Show this documentation\n"
    printf "  -v, --version     Show script version\n"
    printf "  -n, --dry-run     Preview operations without execution\n"
    printf "  -V, --verbose     Enable debug logging\n"
    printf "  -x, --trace       Enable Bash execution trace\n"
    printf "  --clear-cache     Flush system icon caches (post-reboot)\n"
    printf "  --restore         Revert system icons from backup\n\n"
    printf "%b" "${BOLD}EXAMPLES:${NC}\n"
    printf "  sudo %s -e empty.png -f full.png\n" "$SCRIPT_PATH"
    printf "  sudo %s --clear-cache\n" "$SCRIPT_PATH"
    exit "$E_SUCCESS"
}

get_interactive_path() {
    local prompt="$1"
    local result=""
    while [[ -z "$result" ]]; do
        printf "%s: " "$prompt" >&2
        read -r result
        result=$(echo "$result" | xargs)
        [[ -z "$result" ]] && printf "${YELLOW}Path required.${NC}\n" >&2
    done
    echo "${result/#\~/$HOME}"
}

process_install() {
    check_prerequisites
    [[ -z "$EMPTY_IMG_PATH" ]] && EMPTY_IMG_PATH=$(get_interactive_path "EMPTY Trash image path")
    validate_image "$EMPTY_IMG_PATH" "Empty"
    [[ -z "$FULL_IMG_PATH" ]] && FULL_IMG_PATH=$(get_interactive_path "FULL Trash image path")
    validate_image "$FULL_IMG_PATH" "Full"
    WORKDIR=$(mktemp -d)
    readonly EMPTY_ICNS="$WORKDIR/trash_empty.icns"
    readonly FULL_ICNS="$WORKDIR/trash_full.icns"
    step "Processing Graphics"
    png_to_icns "$EMPTY_IMG_PATH" "$EMPTY_ICNS"
    png_to_icns "$FULL_IMG_PATH" "$FULL_ICNS"
    step "Installation Strategy"
    if is_sip_disabled && is_ssv_disabled; then
        info "Security clearance granted. Executing patch..."
        apply_via_system_patch
        printf "\n${GREEN}${BOLD}✔ PATCH STAGED${NC}\n"
        printf "1. Reboot Mac to activate new system snapshot.\n"
        printf "2. Post-reboot, run: ${BOLD}sudo %s --clear-cache${NC}\n" "$SCRIPT_PATH"
    elif is_sip_disabled; then
        warn "SSV active. Modification blocked."
        info "Disable SSV in Recovery: 'csrutil authenticated-root disable'"
    else
        warn "SIP active. Access denied."
        info "System modifications require Recovery Mode disabling of SIP/SSV."
    fi
}

if [[ $# -eq 0 ]]; then
    clear
    printf "${CYAN}${BOLD}==============================================${NC}\n"
    printf "${CYAN}${BOLD}      🗑️  macOS TRASH CUSTOMIZER v$VERSION${NC}\n"
    printf "${CYAN}${BOLD}==============================================${NC}\n"
    printf " 1) Customize Trash Icons (Interactive)\n"
    printf " 2) Restore Original Icons (from Backup)\n"
    printf " 3) Clear Icon Cache (Run after reboot)\n"
    printf " 4) Exit\n\n"
    printf "Selection [1-4]: "
    read -r choice
    case "${choice:-4}" in
        1) process_install ;;
        2) restore_original ;;
        3) clear_icon_cache ;;
        4) exit "$E_SUCCESS" ;;
        *) printf "${RED}Invalid choice.${NC}\n" >&2; exit "$E_GENERAL" ;;
    esac
    exit "$E_SUCCESS"
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)    show_help ;;
        -v|--version) printf "v%s\n" "$VERSION"; exit "$E_SUCCESS" ;;
        -n|--dry-run) DRY_RUN=true; shift ;;
        -V|--verbose) VERBOSE=true; shift ;;
        -x|--trace)   TRACE=true; set -x; shift ;;
        -e|--empty)   EMPTY_IMG_PATH="${2/#\~/$HOME}"; shift 2 ;;
        -f|--full)    FULL_IMG_PATH="${2/#\~/$HOME}"; shift 2 ;;
        --clear-cache) clear_icon_cache; exit "$E_SUCCESS" ;;
        --restore)    restore_original; exit "$E_SUCCESS" ;;
        *) printf "${RED}Unknown option: %s${NC}\n" "$1" >&2; exit "$E_GENERAL" ;;
    esac
done

process_install
