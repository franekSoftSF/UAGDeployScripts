#!/usr/bin/env bash
#
# uag-import.sh - import a UAG appliance on a Proxmox VE node.
#
# Runs ON THE NODE, as root, with nothing installed. No Python, no PowerShell, no
# network access of its own: only the tools Proxmox VE already has.
#
# This is the same command sequence the PowerShell orchestrator issues over SSH, in one
# auditable file. Two reasons it exists:
#
#   1. Experimental verification. When a deployment misbehaves you want to drive the
#      procedure by hand, on the node, without a second machine in the loop.
#   2. A fallback. If the workstation side is unavailable, this plus a seed file is
#      enough to bring up an appliance.
#
# It is deliberately NOT a replacement for the orchestrator: it does not build the
# cloud-init seed (that needs the Omnissa module), it does not read an INI file, and it
# does not do bulk runs. Generate the seed with New-UagUserData, copy it to the node,
# and point this script at it.
#
# EXPERIMENTAL. LAB ONLY. Proxmox VE is not a platform Omnissa lists as supported for
# Unified Access Gateway. See SECURITY.md and LICENSE-NOTICE.md.
#
set -o errexit
set -o nounset
set -o pipefail

readonly SCRIPT_NAME="${0##*/}"
readonly SCRIPT_VERSION="0.3.0"

# Defaults chosen to match the configuration verified by hand on Proxmox VE 9.2.2 with
# UAG 26.09.1. Change them only if you know why.
DEFAULT_CORES=2
DEFAULT_SOCKETS=1
DEFAULT_MEMORY=4096
DEFAULT_CPU="host"
DEFAULT_BIOS="seabios"
DEFAULT_SCSIHW="virtio-scsi-single"
DEFAULT_OSTYPE="l26"
DEFAULT_AGENT=1
DEFAULT_NIC_MODEL="virtio"
DEFAULT_SMBIOS="manufacturer=RedHat,product=OpenShift"
DEFAULT_SNIPPET_STORAGE="local"
DEFAULT_DISK_STORAGE="local-lvm"
DEFAULT_STAGING_DIR="/root/uag-images"

# ---------------------------------------------------------------------------
# Output. Everything goes to stderr except the final machine-readable summary, so the
# script can be piped without its progress text polluting the result.
# ---------------------------------------------------------------------------
if [ -t 2 ]; then
    C_RESET=$'\033[0m'; C_RED=$'\033[31m'; C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'; C_CYAN=$'\033[36m'; C_DIM=$'\033[2m'
else
    C_RESET=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_CYAN=''; C_DIM=''
fi

log()   { printf '%s\n' "$*" >&2; }
step()  { printf '%s==>%s %s\n' "$C_CYAN" "$C_RESET" "$*" >&2; }
ok()    { printf '%s  ok%s   %s\n' "$C_GREEN" "$C_RESET" "$*" >&2; }
warn()  { printf '%s  warn%s %s\n' "$C_YELLOW" "$C_RESET" "$*" >&2; }
fail()  { printf '%s  FAIL%s %s\n' "$C_RED" "$C_RESET" "$*" >&2; }
dim()   { printf '%s       %s%s\n' "$C_DIM" "$*" "$C_RESET" >&2; }

die() {
    fail "$*"
    exit 1
}

usage() {
    cat >&2 <<'__UAG_HELP__'
uag-import.sh - import a UAG appliance on a Proxmox VE node

USAGE
    uag-import.sh --vmid <id> --name <name> --image <path> --seed <path> [options]
    uag-import.sh --check
    uag-import.sh --help

REQUIRED
    --vmid <id>             Proxmox VMID. Must be free; this script never overwrites a VM.
    --name <name>           VM name, 1-32 characters of letters, digits and hyphens.
    --image <path>          The UAG QCOW2 on this node, or a .vmdk to convert.
    --seed <path>           The cloud-init seed on this node (a #cloud-config file).
                            Generate it with New-UagUserData; see docs/proxmox-guide.md.

STORAGE
    --disk-storage <id>     Storage for the appliance disk. Must allow 'images'.
                            Default: local-lvm
    --snippet-storage <id>  Directory storage for the seed. Must allow 'snippets'.
                            Default: local
    --cloudinit-storage <id>  Storage for the cloud-init drive. Default: --disk-storage
    --disk-size <GB>        Grow scsi0 after import. UNTESTED: UAG may not grow its
                            filesystem to match.

NETWORK
    --bridge <name>         Bridge for net0. Repeat for net1 and net2, in order.
    --vlan <id>             Access VLAN tag for the matching --bridge. Repeat in order.
                            Use 0 or omit for untagged. 1-4094.
    --mac <addr>            MAC for the matching --bridge. Repeat in order.

HARDWARE
    --cores <n>             Default: 2. UAG needs at least 2 vCPU in total.
    --sockets <n>           Default: 1.
    --memory <MB>           Default: 4096. UAG needs at least 4096.
    --cpu <type>            Default: host.
    --bios <type>           Default: seabios. The UAG disk boots through BIOS.
    --scsihw <type>         Default: virtio-scsi-single.
    --smbios <string>       Default: manufacturer=RedHat,product=OpenShift
                            THE KEY SETTING. Without the OpenShift identification UAG
                            takes its AWS initialisation path and never reads the seed.
    --no-smbios             Omit it. Provisioning will almost certainly fail.
    --pool <name>           Proxmox resource pool.
    --tags <a;b>            Proxmox tags.

IMAGE HANDLING
    --sha256 <digest>       Verify the image against this digest before using it.
    --convert               Convert a .vmdk to QCOW2 with qemu-img. UNTESTED.
    --staging-dir <path>    Where a converted image is written. Default: /root/uag-images

BEHAVIOUR
    --start                 Start the VM after verifying its configuration.
    --dry-run               Print every command and change nothing. Default is to apply.
    --check                 Report what this node offers, then exit.
    --force-name            Proceed even though another VM already has this name.
    --json                  Print a JSON summary on stdout.
    --help                  This text.

EXAMPLES
    # Look at the node first
    uag-import.sh --check

    # Dry run
    uag-import.sh --vmid 901 --name uag-lab \
        --image /root/uag-images/uag-26.09.1.qcow2 \
        --seed /root/uag-deploy/uag-901.yaml \
        --bridge vmbr10 --dry-run

    # Import, leaving the VM stopped so the configuration can be read back
    uag-import.sh --vmid 901 --name uag-lab \
        --image /root/uag-images/uag-26.09.1.qcow2 \
        --seed /root/uag-deploy/uag-901.yaml \
        --bridge vmbr10 --vlan 100

    # Two NICs on a trunked bridge, different VLANs, then boot
    uag-import.sh --vmid 902 --name uag-dmz-01 \
        --image /root/uag-images/uag-26.09.1.qcow2 \
        --seed /root/uag-deploy/uag-902.yaml \
        --bridge vmbr0  --vlan 100 \
        --bridge vmbr0  --vlan 200 \
        --cores 4 --memory 8192 --start

EXIT CODES
    0  success
    1  usage error, or a precondition failed and nothing was changed
    2  a change was made and then something failed. Inspect before retrying.
__UAG_HELP__
}

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
VMID=""
NAME=""
IMAGE=""
SEED=""
DISK_STORAGE="$DEFAULT_DISK_STORAGE"
SNIPPET_STORAGE="$DEFAULT_SNIPPET_STORAGE"
CLOUDINIT_STORAGE=""
DISK_SIZE=""
CORES="$DEFAULT_CORES"
SOCKETS="$DEFAULT_SOCKETS"
MEMORY="$DEFAULT_MEMORY"
CPU="$DEFAULT_CPU"
BIOS="$DEFAULT_BIOS"
SCSIHW="$DEFAULT_SCSIHW"
OSTYPE_VALUE="$DEFAULT_OSTYPE"
AGENT="$DEFAULT_AGENT"
NIC_MODEL="$DEFAULT_NIC_MODEL"
SMBIOS="$DEFAULT_SMBIOS"
USE_SMBIOS=1
POOL=""
TAGS=""
SHA256_EXPECTED=""
CONVERT=0
STAGING_DIR="$DEFAULT_STAGING_DIR"
START_VM=0
DRY_RUN=0
CHECK_ONLY=0
FORCE_NAME=0
JSON_OUTPUT=0

declare -a BRIDGES=()
declare -a VLANS=()
declare -a MACS=()

while [ $# -gt 0 ]; do
    case "$1" in
        --vmid)              VMID="${2:?--vmid needs a value}"; shift 2 ;;
        --name)              NAME="${2:?--name needs a value}"; shift 2 ;;
        --image)             IMAGE="${2:?--image needs a value}"; shift 2 ;;
        --seed)              SEED="${2:?--seed needs a value}"; shift 2 ;;
        --disk-storage)      DISK_STORAGE="${2:?}"; shift 2 ;;
        --snippet-storage)   SNIPPET_STORAGE="${2:?}"; shift 2 ;;
        --cloudinit-storage) CLOUDINIT_STORAGE="${2:?}"; shift 2 ;;
        --disk-size)         DISK_SIZE="${2:?}"; shift 2 ;;
        --bridge)            BRIDGES+=("${2:?}"); shift 2 ;;
        --vlan)              VLANS+=("${2:?}"); shift 2 ;;
        --mac)               MACS+=("${2:?}"); shift 2 ;;
        --cores)             CORES="${2:?}"; shift 2 ;;
        --sockets)           SOCKETS="${2:?}"; shift 2 ;;
        --memory)            MEMORY="${2:?}"; shift 2 ;;
        --cpu)               CPU="${2:?}"; shift 2 ;;
        --bios)              BIOS="${2:?}"; shift 2 ;;
        --scsihw)            SCSIHW="${2:?}"; shift 2 ;;
        --smbios)            SMBIOS="${2:?}"; shift 2 ;;
        --no-smbios)         USE_SMBIOS=0; shift ;;
        --pool)              POOL="${2:?}"; shift 2 ;;
        --tags)              TAGS="${2:?}"; shift 2 ;;
        --sha256)            SHA256_EXPECTED="${2:?}"; shift 2 ;;
        --convert)           CONVERT=1; shift ;;
        --staging-dir)       STAGING_DIR="${2:?}"; shift 2 ;;
        --start)             START_VM=1; shift ;;
        --dry-run)           DRY_RUN=1; shift ;;
        --check)             CHECK_ONLY=1; shift ;;
        --force-name)        FORCE_NAME=1; shift ;;
        --json)              JSON_OUTPUT=1; shift ;;
        --version)           printf '%s %s\n' "$SCRIPT_NAME" "$SCRIPT_VERSION"; exit 0 ;;
        -h|--help)           usage; exit 0 ;;
        *)                   log "Unknown option: $1"; log ''; usage; exit 1 ;;
    esac
done

# ---------------------------------------------------------------------------
# Command execution. Every mutating command goes through run(), which honours
# --dry-run, so a dry run cannot change anything by construction.
# ---------------------------------------------------------------------------
declare -a EXECUTED_COMMANDS=()
CHANGES_MADE=0

run() {
    EXECUTED_COMMANDS+=("$*")
    if [ "$DRY_RUN" -eq 1 ]; then
        printf '%s  would run:%s %s\n' "$C_DIM" "$C_RESET" "$*" >&2
        return 0
    fi
    printf '%s  run:%s %s\n' "$C_DIM" "$C_RESET" "$*" >&2
    CHANGES_MADE=1
    "$@"
}

# A read is always executed, including during a dry run: a dry run that cannot see the
# node tells you nothing useful.
read_only() {
    "$@"
}

# ---------------------------------------------------------------------------
# Node inventory
# ---------------------------------------------------------------------------
require_root() {
    if [ "$(id -u)" -ne 0 ]; then
        die "must run as root on the Proxmox node (qm and pvesm require it)"
    fi
}

require_proxmox() {
    local missing=()
    local tool
    for tool in qm pvesm qemu-img sha256sum install; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    if [ "${#missing[@]}" -gt 0 ]; then
        die "not a Proxmox VE node, or PATH is wrong: missing ${missing[*]}"
    fi
    if ! pveversion 2>/dev/null | grep -q 'pve-manager'; then
        die "pveversion did not report pve-manager; this does not look like a Proxmox VE node"
    fi
}

storage_content_types() {
    # Prints the content types of one storage, comma separated, or nothing.
    awk -v want="$1" '
        /^[a-z]+:[[:space:]]*/ { split($0, f, /:[[:space:]]*/); current = f[2]; next }
        current == want && $1 == "content" { print $2; exit }
    ' /etc/pve/storage.cfg 2>/dev/null
}

storage_path() {
    awk -v want="$1" '
        /^[a-z]+:[[:space:]]*/ { split($0, f, /:[[:space:]]*/); current = f[2]; next }
        current == want && $1 == "path" { print $2; exit }
    ' /etc/pve/storage.cfg 2>/dev/null
}

storage_exists() {
    pvesm status 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$1"
}

storage_avail_bytes() {
    pvesm status 2>/dev/null | awk -v want="$1" 'NR>1 && $1==want {print $6 * 1024; exit}'
}

bridge_exists() {
    ip -br link show type bridge 2>/dev/null | awk '{sub(/@.*/, "", $1); print $1}' | grep -qx "$1"
}

vmid_in_use() {
    if command -v pvesh >/dev/null 2>&1; then
        if pvesh get /cluster/resources --type vm --output-format json 2>/dev/null |
            grep -qE "\"vmid\"[[:space:]]*:[[:space:]]*$1[,}]"; then
            return 0
        fi
        return 1
    fi
    # No pvesh: fall back to this node only, and say so.
    warn "pvesh is unavailable; the VMID check covers this node only, not the cluster"
    qm list 2>/dev/null | awk 'NR>1 {print $1}' | grep -qx "$1"
}

vm_name_in_use() {
    qm list 2>/dev/null | awk 'NR>1 {print $2}' | grep -qx "$1"
}

show_node_inventory() {
    step "Node"
    dim "$(pveversion 2>/dev/null | head -1)"
    dim "hostname: $(hostname)"

    step "Storage"
    local line name
    pvesm status 2>/dev/null | awk 'NR>1 {print $1, $2, $3, $6}' | while read -r name type status avail; do
        local content
        content="$(storage_content_types "$name")"
        printf '  %-16s %-10s %-8s %8s MB free   content: %s\n' \
            "$name" "$type" "$status" "$((avail / 1024))" "${content:-unknown}" >&2
    done

    step "Bridges"
    ip -br link show type bridge 2>/dev/null | awk '{sub(/@.*/, "", $1); printf "  %-16s %s\n", $1, $2}' >&2

    step "Virtual machines"
    qm list 2>/dev/null | sed 's/^/  /' >&2

    step "Snippets-capable storage"
    local found=0
    for name in $(pvesm status 2>/dev/null | awk 'NR>1 {print $1}'); do
        if storage_content_types "$name" | grep -q 'snippets'; then
            printf '  %-16s -> %s\n' "$name" "$(storage_path "$name")/snippets" >&2
            found=1
        fi
    done
    if [ "$found" -eq 0 ]; then
        warn "no storage allows the 'snippets' content type"
        dim "the seed cannot be attached until one does. For a storage currently"
        dim "declaring 'iso,vztmpl,backup':"
        dim "    pvesm set local --content iso,vztmpl,backup,snippets"
        dim "    mkdir -p /var/lib/vz/snippets"
        dim "preserve the types it already has; do not copy that line blindly."
    fi
}

# ---------------------------------------------------------------------------
# --check
# ---------------------------------------------------------------------------
if [ "$CHECK_ONLY" -eq 1 ]; then
    require_root
    require_proxmox
    show_node_inventory
    exit 0
fi

# ---------------------------------------------------------------------------
# Validate the arguments before touching anything
# ---------------------------------------------------------------------------
[ -n "$VMID" ]  || { log "--vmid is required"; log ''; usage; exit 1; }
[ -n "$NAME" ]  || { log "--name is required"; log ''; usage; exit 1; }
[ -n "$IMAGE" ] || { log "--image is required"; log ''; usage; exit 1; }
[ -n "$SEED" ]  || { log "--seed is required"; log ''; usage; exit 1; }

[ -z "$CLOUDINIT_STORAGE" ] && CLOUDINIT_STORAGE="$DISK_STORAGE"
[ "${#BRIDGES[@]}" -eq 0 ] && BRIDGES=("vmbr0")

require_root
require_proxmox

step "Preflight"
PREFLIGHT_FAILED=0
check_fail() { fail "$1"; [ -n "${2:-}" ] && dim "$2"; PREFLIGHT_FAILED=1; }

# ---- identifiers ----
case "$VMID" in
    ''|*[!0-9]*) check_fail "--vmid '$VMID' is not a number" ;;
    *) if [ "$VMID" -lt 100 ] || [ "$VMID" -gt 999999999 ]; then
           check_fail "--vmid $VMID is outside the Proxmox range 100-999999999"
       else
           ok "VMID $VMID is a valid identifier"
       fi ;;
esac

if printf '%s' "$NAME" | grep -qE '^[A-Za-z0-9][A-Za-z0-9-]{0,31}$'; then
    ok "name '$NAME' is usable as a Proxmox VM name"
else
    check_fail "--name '$NAME' is not usable" \
        "use 1-32 characters: letters, digits and hyphens, starting with a letter or digit"
fi

# ---- sizing, from the Omnissa minimums ----
if [ "$((CORES * SOCKETS))" -lt 2 ]; then
    check_fail "cores x sockets = $((CORES * SOCKETS)); UAG requires at least 2 vCPU"
else
    ok "$CORES core(s) x $SOCKETS socket(s) = $((CORES * SOCKETS)) vCPU"
fi

if [ "$MEMORY" -lt 4096 ]; then
    check_fail "--memory $MEMORY MB; UAG requires at least 4096 MB"
else
    ok "$MEMORY MB memory"
fi

if [ -n "$DISK_SIZE" ]; then
    if [ "$DISK_SIZE" -lt 20 ]; then
        check_fail "--disk-size $DISK_SIZE GB; the Omnissa guide states a 20 GB minimum root disk"
    else
        warn "--disk-size $DISK_SIZE GB will resize scsi0. UNTESTED: UAG may not grow its filesystem to match."
    fi
fi

# ---- the image ----
if [ ! -f "$IMAGE" ]; then
    check_fail "--image '$IMAGE' does not exist on this node" \
        "copy it here first, or use --check to see what is in $STAGING_DIR"
else
    IMAGE_FORMAT="$(qemu-img info --output=json "$IMAGE" 2>/dev/null |
        sed -n 's/.*"format"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)"
    IMAGE_VIRTUAL="$(qemu-img info --output=json "$IMAGE" 2>/dev/null |
        sed -n 's/.*"virtual-size"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' | head -1)"
    ok "image '$IMAGE' is $IMAGE_FORMAT, $((${IMAGE_VIRTUAL:-0} / 1024 / 1024 / 1024)) GB virtual"

    if qemu-img info --output=json "$IMAGE" 2>/dev/null | grep -q '"backing-filename"'; then
        check_fail "'$IMAGE' has a backing file" \
            "only a standalone image can be imported; flatten it with qemu-img convert"
    fi

    if [ -n "$SHA256_EXPECTED" ]; then
        step "Verifying the image digest (this reads the whole file)"
        IMAGE_ACTUAL="$(sha256sum "$IMAGE" | awk '{print $1}')"
        if [ "$(printf '%s' "$IMAGE_ACTUAL" | tr 'A-F' 'a-f')" = \
             "$(printf '%s' "$SHA256_EXPECTED" | tr 'A-F' 'a-f')" ]; then
            ok "digest matches the value you supplied"
        else
            check_fail "sha256 mismatch: expected $SHA256_EXPECTED, computed $IMAGE_ACTUAL" \
                "the file is not the one you declared. Do not deploy it."
        fi
    else
        warn "no --sha256 supplied, so the image origin is unverified"
    fi

    if [ "$IMAGE_FORMAT" != "qcow2" ] && [ "$CONVERT" -eq 0 ]; then
        check_fail "'$IMAGE' is $IMAGE_FORMAT, and Proxmox needs QCOW2" \
            "pass --convert to convert it here (UNTESTED), or use the UAG QCOW2 image"
    fi
fi

# ---- the seed ----
if [ ! -f "$SEED" ]; then
    check_fail "--seed '$SEED' does not exist on this node" \
        "generate it with New-UagUserData and copy it here"
else
    if head -c 13 "$SEED" | grep -q '#cloud-config'; then
        ok "seed '$SEED' starts with #cloud-config"
    else
        check_fail "'$SEED' does not start with #cloud-config" \
            "this is not a cloud-init seed. Do not print the file: it holds the appliance passwords."
    fi

    if grep -q '/var/lib/cloud/instance' "$SEED"; then
        ok "seed writes the UAG key/value file"
    else
        check_fail "'$SEED' does not reference /var/lib/cloud/instance...user-data.txt" \
            "UAG reads its settings from that path; this seed would configure nothing"
    fi

    SEED_MODE="$(stat -c '%a' "$SEED")"
    if [ "$SEED_MODE" = "600" ] || [ "$SEED_MODE" = "400" ]; then
        ok "seed permissions are $SEED_MODE"
    else
        warn "seed permissions are $SEED_MODE; it contains the appliance passwords in clear text"
        dim "chmod 600 '$SEED'"
    fi
fi

# ---- storages ----
for pair in "disk:$DISK_STORAGE:images" "cloudinit:$CLOUDINIT_STORAGE:" "snippet:$SNIPPET_STORAGE:snippets"; do
    role="${pair%%:*}"; rest="${pair#*:}"; storage="${rest%%:*}"; needed="${rest#*:}"

    if ! storage_exists "$storage"; then
        check_fail "$role storage '$storage' does not exist" \
            "available: $(pvesm status 2>/dev/null | awk 'NR>1 {printf "%s ", $1}')"
        continue
    fi

    if [ -n "$needed" ]; then
        types="$(storage_content_types "$storage")"
        if printf '%s' "$types" | grep -q "$needed"; then
            ok "$role storage '$storage' allows '$needed' (declares: $types)"
        else
            check_fail "$role storage '$storage' does not allow '$needed' (declares: ${types:-unknown})" \
                "run, preserving the existing types: pvesm set $storage --content ${types:+$types,}$needed"
        fi
    else
        ok "$role storage '$storage' exists"
    fi
done

# ---- free space ----
if storage_exists "$DISK_STORAGE"; then
    AVAIL="$(storage_avail_bytes "$DISK_STORAGE")"
    NEEDED_GB="${DISK_SIZE:-20}"
    if [ -n "$AVAIL" ] && [ "$AVAIL" -lt "$((NEEDED_GB * 1024 * 1024 * 1024))" ]; then
        check_fail "'$DISK_STORAGE' has $((AVAIL / 1024 / 1024 / 1024)) GB free; about $NEEDED_GB GB is needed"
    else
        ok "'$DISK_STORAGE' has $((${AVAIL:-0} / 1024 / 1024 / 1024)) GB free"
    fi
fi

# ---- collisions. This script never overwrites a VM. ----
if vmid_in_use "$VMID"; then
    check_fail "VMID $VMID is already in use" \
        "this script never overwrites an existing VM. Choose a free VMID."
else
    ok "VMID $VMID is free"
fi

if vm_name_in_use "$NAME"; then
    if [ "$FORCE_NAME" -eq 1 ]; then
        warn "a VM named '$NAME' already exists; continuing because --force-name was given"
    else
        check_fail "a VM named '$NAME' already exists on this node" \
            "Proxmox allows duplicate names, which leaves two VMs you cannot tell apart. Pass --force-name to accept that."
    fi
else
    ok "VM name '$NAME' is not in use"
fi

# ---- NICs and VLANs ----
NIC_COUNT="${#BRIDGES[@]}"
if [ "$NIC_COUNT" -gt 3 ]; then
    check_fail "$NIC_COUNT bridges given; UAG supports at most three NICs"
fi

for i in $(seq 0 $((NIC_COUNT - 1))); do
    bridge="${BRIDGES[$i]}"
    vlan="${VLANS[$i]:-}"
    mac="${MACS[$i]:-}"

    if bridge_exists "$bridge"; then
        if [ -n "$vlan" ] && [ "$vlan" != "0" ]; then
            case "$vlan" in
                ''|*[!0-9]*) check_fail "--vlan '$vlan' for net$i is not a number" ;;
                *) if [ "$vlan" -lt 1 ] || [ "$vlan" -gt 4094 ]; then
                       check_fail "--vlan $vlan for net$i is outside 1-4094"
                   else
                       ok "net$i on '$bridge', access VLAN $vlan"
                       dim "VLAN $vlan must be allowed on the uplink behind '$bridge'; this script cannot check the physical switch"
                   fi ;;
            esac
        else
            ok "net$i on '$bridge', untagged"
        fi
    else
        check_fail "bridge '$bridge' for net$i does not exist" \
            "available: $(ip -br link show type bridge 2>/dev/null | awk '{sub(/@.*/,"",$1); printf "%s ", $1}')"
    fi

    if [ -n "$mac" ] && ! printf '%s' "$mac" | grep -qE '^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$'; then
        check_fail "--mac '$mac' for net$i is not a MAC address"
    fi
done

if [ "${#VLANS[@]}" -gt "$NIC_COUNT" ]; then
    check_fail "${#VLANS[@]} --vlan values but only $NIC_COUNT --bridge values" \
        "each --vlan pairs with the --bridge at the same position"
fi

# ---- SMBIOS: the setting that decides whether any of this works ----
if [ "$USE_SMBIOS" -eq 1 ]; then
    if printf '%s' "$SMBIOS" | grep -q 'product=OpenShift'; then
        ok "SMBIOS type 1: $SMBIOS"
    else
        warn "--smbios '$SMBIOS' does not contain product=OpenShift"
        dim "only the OpenShift identification was verified to make UAG read a NoCloud seed on Proxmox"
    fi
else
    warn "SMBIOS identification disabled"
    dim "a generic KVM guest takes the UAG AWS initialisation path and does NOT read the seed."
    dim "Expect provisioning to fail unless your UAG release behaves differently."
fi

if [ "$PREFLIGHT_FAILED" -eq 1 ]; then
    log ''
    die "preflight failed. Nothing was changed on this node. Fix the items marked FAIL and run again."
fi

log ''
ok "preflight passed"

# ---------------------------------------------------------------------------
# Plan
# ---------------------------------------------------------------------------
SEED_BASENAME="uag-${VMID}.yaml"
SNIPPET_PATH="$(storage_path "$SNIPPET_STORAGE")/snippets/$SEED_BASENAME"
SNIPPET_VOLUME="${SNIPPET_STORAGE}:snippets/${SEED_BASENAME}"

step "Plan"
dim "VM                $VMID '$NAME' on $(hostname)"
dim "Hardware          $CORES x $SOCKETS vCPU, $MEMORY MB, cpu=$CPU, bios=$BIOS, scsihw=$SCSIHW"
dim "SMBIOS type 1     $([ "$USE_SMBIOS" -eq 1 ] && printf '%s' "$SMBIOS" || printf '(disabled)')"
dim "Disk              scsi0 on '$DISK_STORAGE', imported from '$IMAGE'"
dim "Cloud-init        ide2 on '$CLOUDINIT_STORAGE', citype nocloud"
dim "Seed              $SNIPPET_VOLUME -> $SNIPPET_PATH"
for i in $(seq 0 $((NIC_COUNT - 1))); do
    vlan="${VLANS[$i]:-}"
    dim "net$i              $NIC_MODEL on '${BRIDGES[$i]}'$([ -n "$vlan" ] && [ "$vlan" != "0" ] && printf ', tag=%s' "$vlan" || printf ', untagged')"
done
dim "After creation    $([ "$START_VM" -eq 1 ] && printf 'started' || printf 'left stopped')"
log ''

if [ "$DRY_RUN" -eq 1 ]; then
    warn "DRY RUN: the commands below are printed, not executed"
    log ''
fi

# ---------------------------------------------------------------------------
# 1. Convert the image, if asked
# ---------------------------------------------------------------------------
FINAL_IMAGE="$IMAGE"
if [ "$CONVERT" -eq 1 ] && [ "${IMAGE_FORMAT:-}" != "qcow2" ]; then
    step "Converting '$IMAGE' to QCOW2 (UNTESTED path)"
    run install -d -m 700 "$STAGING_DIR"
    FINAL_IMAGE="${STAGING_DIR}/$(basename "${IMAGE%.*}").qcow2"
    if [ -f "$FINAL_IMAGE" ] && [ "$DRY_RUN" -eq 0 ]; then
        die "'$FINAL_IMAGE' already exists; this script will not overwrite an image it did not create"
    fi
    run qemu-img convert -p -f "${IMAGE_FORMAT}" -O qcow2 "$IMAGE" "$FINAL_IMAGE"
    run chmod 600 "$FINAL_IMAGE"
    ok "converted to '$FINAL_IMAGE'"
fi

# ---------------------------------------------------------------------------
# 2. Place the seed. This must happen BEFORE the VM is created: cloud-init is read
#    on the first boot of a never-booted disk, and 'qm set --cicustom' validates
#    that the volume exists.
# ---------------------------------------------------------------------------
step "Placing the cloud-init seed"
run install -d -m 700 "$(dirname "$SNIPPET_PATH")"

if [ "$DRY_RUN" -eq 0 ] && [ -f "$SNIPPET_PATH" ] && [ "$(readlink -f "$SEED")" != "$(readlink -f "$SNIPPET_PATH")" ]; then
    EXISTING_DIGEST="$(sha256sum "$SNIPPET_PATH" | awk '{print $1}')"
    NEW_DIGEST="$(sha256sum "$SEED" | awk '{print $1}')"
    if [ "$EXISTING_DIGEST" != "$NEW_DIGEST" ]; then
        die "'$SNIPPET_PATH' already exists with different content. Remove it deliberately, or choose another VMID."
    fi
    ok "the seed is already in place with identical content"
else
    run install -m 600 -T "$SEED" "$SNIPPET_PATH"
fi

if [ "$DRY_RUN" -eq 0 ]; then
    if [ "$(sha256sum "$SEED" | awk '{print $1}')" = "$(sha256sum "$SNIPPET_PATH" | awk '{print $1}')" ]; then
        ok "seed in place at '$SNIPPET_PATH', digest verified"
    else
        die "the placed seed does not match the source. Not continuing with an unverified seed."
    fi
    if ! pvesm path "$SNIPPET_VOLUME" >/dev/null 2>&1; then
        warn "pvesm cannot resolve '$SNIPPET_VOLUME'; 'qm set --cicustom' may reject it"
    fi
fi

# ---------------------------------------------------------------------------
# 3. Create the VM, with the platform identification and the VLAN in place from
#    the start. Nothing has booted yet.
# ---------------------------------------------------------------------------
step "Creating VM $VMID"

declare -a CREATE_ARGS=(qm create "$VMID" --name "$NAME"
    --cores "$CORES" --sockets "$SOCKETS" --memory "$MEMORY"
    --cpu "$CPU" --bios "$BIOS" --scsihw "$SCSIHW" --ostype "$OSTYPE_VALUE"
    --agent "$AGENT")

[ "$USE_SMBIOS" -eq 1 ] && CREATE_ARGS+=(--smbios1 "$SMBIOS")
[ -n "$POOL" ] && CREATE_ARGS+=(--pool "$POOL")
[ -n "$TAGS" ] && CREATE_ARGS+=(--tags "$TAGS")

for i in $(seq 0 $((NIC_COUNT - 1))); do
    spec="$NIC_MODEL"
    [ -n "${MACS[$i]:-}" ] && spec="${NIC_MODEL}=${MACS[$i]}"
    spec="${spec},bridge=${BRIDGES[$i]}"
    vlan="${VLANS[$i]:-}"
    [ -n "$vlan" ] && [ "$vlan" != "0" ] && spec="${spec},tag=${vlan}"
    CREATE_ARGS+=("--net${i}" "$spec")
done

run "${CREATE_ARGS[@]}"

step "Importing the appliance disk (this copies the image; it can take minutes)"
run qm set "$VMID" --scsi0 "${DISK_STORAGE}:0,import-from=${FINAL_IMAGE}"

if [ -n "$DISK_SIZE" ]; then
    step "Resizing scsi0 to ${DISK_SIZE} GB (UNTESTED)"
    run qm disk resize "$VMID" scsi0 "${DISK_SIZE}G"
fi

step "Attaching the NoCloud cloud-init drive and the seed"
run qm set "$VMID" \
    --ide2 "${CLOUDINIT_STORAGE}:cloudinit" \
    --citype nocloud \
    --cicustom "user=${SNIPPET_VOLUME}" \
    --boot order=scsi0

run qm cloudinit update "$VMID"

# ---------------------------------------------------------------------------
# 4. Read the configuration back and assert it. Booting a gateway with the wrong
#    platform identification or on the wrong VLAN is worse than a failed import.
# ---------------------------------------------------------------------------
if [ "$DRY_RUN" -eq 0 ]; then
    step "Verifying the configuration before the first boot"
    CONFIG="$(qm config "$VMID")"
    VERIFY_FAILED=0

    if [ "$USE_SMBIOS" -eq 1 ]; then
        WANTED_PRODUCT="$(printf '%s' "$SMBIOS" | sed -n 's/.*product=\([^,]*\).*/\1/p')"
        if printf '%s' "$CONFIG" | grep -qE "^smbios1:.*product=${WANTED_PRODUCT}"; then
            ok "smbios1 reports product=$WANTED_PRODUCT"
        else
            fail "smbios1 does not report product=$WANTED_PRODUCT"
            VERIFY_FAILED=1
        fi
    fi

    if printf '%s' "$CONFIG" | grep -qE '^ide2:.*cloudinit'; then
        ok "cloud-init drive present on ide2"
    else
        fail "no cloud-init drive on ide2"
        VERIFY_FAILED=1
    fi

    if printf '%s' "$CONFIG" | grep -qE '^cicustom:.*user='; then
        ok "cicustom references the seed snippet"
    else
        fail "no cicustom user snippet"
        VERIFY_FAILED=1
    fi

    for i in $(seq 0 $((NIC_COUNT - 1))); do
        NET_LINE="$(printf '%s' "$CONFIG" | sed -n "s/^net${i}:[[:space:]]*//p")"
        vlan="${VLANS[$i]:-}"
        if [ -z "$NET_LINE" ]; then
            fail "no net$i in the configuration"
            VERIFY_FAILED=1
        elif [ -n "$vlan" ] && [ "$vlan" != "0" ]; then
            if printf '%s' "$NET_LINE" | grep -qE "(^|,)tag=${vlan}(,|$)"; then
                ok "net$i carries VLAN tag $vlan"
            else
                fail "net$i should carry VLAN tag $vlan but reports '$NET_LINE'"
                VERIFY_FAILED=1
            fi
        elif printf '%s' "$NET_LINE" | grep -qE '(^|,)tag='; then
            fail "net$i carries a VLAN tag that was not requested: '$NET_LINE'"
            VERIFY_FAILED=1
        else
            ok "net$i is untagged, as requested"
        fi
    done

    if [ "$VERIFY_FAILED" -eq 1 ]; then
        log ''
        fail "the VM was created but its configuration is not what was asked for."
        dim "do NOT start it: inspect 'qm config $VMID' and destroy it if necessary:"
        dim "    qm config $VMID"
        dim "    qm destroy $VMID --purge 1"
        exit 2
    fi

    log ''
    ok "configuration verified; the VM is stopped and has never booted"
fi

# ---------------------------------------------------------------------------
# 5. Boot
# ---------------------------------------------------------------------------
if [ "$START_VM" -eq 1 ]; then
    step "Starting VM $VMID"
    run qm start "$VMID"
    log ''
    ok "started"
    dim "first boot installs the bundled cloud-init package, reads the seed, applies the"
    dim "settings and then disables cloud-init. Allow a few minutes."
    dim "verify from the appliance console, as docs/lab-validation.md describes:"
    dim "    systemd-detect-virt ; dmidecode -s system-product-name"
    dim "    cloud-init status --long ; supervisorctl status"
    dim "    wc -c /opt/omnissa/gateway/conf/firstboot_error"
else
    log ''
    dim "the VM is created and STOPPED. Read the configuration back, then start it:"
    dim "    qm config $VMID"
    dim "    qm start $VMID"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
if [ "$JSON_OUTPUT" -eq 1 ]; then
    printf '{\n'
    printf '  "vmid": %s,\n' "$VMID"
    printf '  "name": "%s",\n' "$NAME"
    printf '  "node": "%s",\n' "$(hostname)"
    printf '  "image": "%s",\n' "$FINAL_IMAGE"
    printf '  "seed": "%s",\n' "$SNIPPET_PATH"
    printf '  "snippetVolume": "%s",\n' "$SNIPPET_VOLUME"
    printf '  "diskStorage": "%s",\n' "$DISK_STORAGE"
    printf '  "smbios1": "%s",\n' "$([ "$USE_SMBIOS" -eq 1 ] && printf '%s' "$SMBIOS")"
    printf '  "nics": ['
    for i in $(seq 0 $((NIC_COUNT - 1))); do
        [ "$i" -gt 0 ] && printf ', '
        printf '{"index": %s, "bridge": "%s", "vlan": %s}' \
            "$i" "${BRIDGES[$i]}" "${VLANS[$i]:-null}"
    done
    printf '],\n'
    printf '  "started": %s,\n' "$([ "$START_VM" -eq 1 ] && printf 'true' || printf 'false')"
    printf '  "dryRun": %s,\n' "$([ "$DRY_RUN" -eq 1 ] && printf 'true' || printf 'false')"
    printf '  "changesMade": %s,\n' "$([ "$CHANGES_MADE" -eq 1 ] && printf 'true' || printf 'false')"
    printf '  "verified": %s\n' "$([ "$DRY_RUN" -eq 0 ] && printf 'true' || printf 'false')"
    printf '}\n'
fi

exit 0
