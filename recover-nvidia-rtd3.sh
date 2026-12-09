#!/usr/bin/env bash
set -euo pipefail

usage() {
    printf 'Usage: sudo %s [NVIDIA GPU PCI address]\n' "$0"
    printf 'Example: sudo %s 0000:01:00.0\n' "$0"
}

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

if [[ ${1:-} == --help || ${1:-} == -h ]]; then
    usage
    exit 0
fi
if [[ $# -gt 1 || ( $# == 1 && ! $1 =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ) ]]; then
    usage >&2
    exit 1
fi
[[ $EUID == 0 ]] || die "Run this recovery with sudo."

pci=/sys/bus/pci/devices
driver=/sys/bus/pci/drivers/nvidia
service=nvidia-powerd.service

is_nvidia_gpu() {
    local path=$1 class
    [[ -r $path/vendor && -r $path/class && $path/driver -ef $driver ]] || return 1
    class=$(<"$path/class")
    [[ $(<"$path/vendor") == 0x10de && ( $class == 0x0300* || $class == 0x0302* ) ]]
}

gpu=${1:-}
if [[ -z $gpu ]]; then
    for candidate in "$pci"/*; do
        if is_nvidia_gpu "$candidate"; then
            [[ -z $gpu ]] || die "Multiple NVIDIA GPUs found. Specify a PCI address."
            gpu=${candidate##*/}
        fi
    done
    [[ -n $gpu ]] || die "No NVIDIA display controller bound to nvidia was found."
fi
device=$pci/$gpu
power=/proc/driver/nvidia/gpus/$gpu/power

exec 9>/run/lock/omarchy-nvidia-rtd3.lock
flock -n 9 || die "Another RTD3 recovery is running."

is_nvidia_gpu "$device" || die "$gpu must be an NVIDIA display controller bound to nvidia."
[[ -r $power ]] || die "Cannot read NVIDIA runtime power status for $gpu."

rtd3_status() {
    sed -n 's/^Runtime D3 status:[[:space:]]*//p' "$power"
}

controls=("$device/power/control")
for function in "$pci/${gpu%.*}".*; do
    if [[ -r $function/vendor && -r $function/class &&
        $(<"$function/vendor") == 0x10de && $(<"$function/class") == 0x040300 ]]; then
        controls+=("$function/power/control")
    fi
done
for control in "${controls[@]}"; do
    [[ -r $control && -w $control ]] || die "Cannot configure $control."
done

set_power_auto() {
    local control
    local result=0
    for control in "${controls[@]}"; do
        if [[ $(<"$control") != auto ]]; then
            if ! printf 'auto\n' >"$control" || [[ $(<"$control") != auto ]]; then
                printf 'Could not enable automatic runtime PM on %s.\n' "$control" >&2
                result=1
            fi
        fi
    done
    return "$result"
}

status=$(rtd3_status)
case "$status" in
    Enabled*)
        printf 'Runtime D3 is already %s on %s. Checking power/control=auto.\n' "$status" "$gpu"
        set_power_auto
        exit
        ;;
    'Not supported'|Disabled*) ;;
    *) die "Unexpected runtime D3 status on $gpu: ${status:-missing}." ;;
esac
case "$(uname -r)" in
    7.3|7.3.*|7.3-*) ;;
    *) die "This recovery targets the Linux 7.3 probe regression." ;;
esac
command -v fuser >/dev/null || die "fuser is required to check for active NVIDIA clients."

restore_modules() {
    local module
    local result=0
    for module in nvidia_modeset nvidia_drm nvidia_uvm; do
        if [[ ${removed[$module]:-} && ! -d /sys/module/$module ]]; then
            modprobe "$module" || result=1
        fi
    done
    return "$result"
}

restore_state() {
    local result=0

    if (( needs_bind )) && [[ ! -L $device/driver ]]; then
        if bind_gpu; then
            needs_bind=0
            rebound=1
        else
            printf 'Could not rebind %s. Reboot to restore the NVIDIA driver.\n' "$gpu" >&2
            result=1
        fi
    fi
    if ! restore_modules; then
        printf 'Could not restore all NVIDIA modules.\n' >&2
        result=1
    fi
    if (( rebound )); then
        set_power_auto || result=1
    fi
    if (( restart_powerd )); then
        if systemctl start "$service"; then
            restart_powerd=0
        else
            printf 'Could not restart %s.\n' "$service" >&2
            result=1
        fi
    fi
    return "$result"
}

bind_gpu() {
    printf '%s\n' "$gpu" >"$driver/bind"
}

cleanup() {
    local result=$?
    trap - EXIT
    restore_state || result=1
    exit "$result"
}

declare -A removed=()
needs_bind=0
rebound=0
restart_powerd=0
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if systemctl is-active --quiet "$service"; then
    restart_powerd=1
    systemctl stop "$service"
fi

shopt -s nullglob
nodes=(/dev/nvidia* /dev/nvidia-caps/* /dev/dri/by-path/*"$gpu"*)
if (( ${#nodes[@]} )) && fuser -v "${nodes[@]}"; then
    die "Close the processes using NVIDIA device nodes before retrying."
fi

# Remove only these modules. Leave the core nvidia module and its PCI driver registered.
for module in nvidia_drm nvidia_uvm nvidia_modeset; do
    if [[ -d /sys/module/$module ]]; then
        removed[$module]=1
        rmmod "$module" || die "Could not unload $module. Log out of graphics sessions and retry from a text console."
    fi
done

refcnt=/sys/module/nvidia/refcnt
[[ -r $refcnt ]] || die "Cannot read the nvidia module reference count. Aborting before unbind."
references=$(<"$refcnt")
[[ $references == 0 ]] || die "The nvidia module still has references ($references). Aborting before unbind."

needs_bind=1
printf 'Rebinding %s to nvidia.\n' "$gpu"
printf '%s\n' "$gpu" >"$driver/unbind"
bind_gpu
needs_bind=0
rebound=1
restore_state
trap - EXIT INT TERM

status=$(rtd3_status)
printf 'Runtime D3 status: %s\n' "$status"
[[ $status == Enabled* ]] || die "Rebinding did not enable Runtime D3 on $gpu."

for ((attempt = 0; attempt < 10; attempt++)); do
    state=$(<"$device/power_state")
    runtime=$(<"$device/power/runtime_status")
    if [[ $state == D3cold && $runtime == suspended ]]; then
        printf 'dGPU %s: %s (%s)\n' "$gpu" "$state" "$runtime"
        exit 0
    fi
    sleep 1
done

state=$(<"$device/power_state")
runtime=$(<"$device/power/runtime_status")
printf 'dGPU %s: %s (%s)\n' "$gpu" "$state" "$runtime"
[[ $state == D3cold && $runtime == suspended ]] || die "RTD3 is enabled, but the GPU did not reach D3cold within 10 seconds. Check for active NVIDIA clients, including nvidia-powerd."
