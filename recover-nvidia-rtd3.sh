#!/usr/bin/env bash
set -euo pipefail

usage() {
    printf 'Usage: sudo %s <NVIDIA GPU PCI address>\n' "$0"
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
if [[ $# != 1 || ! $1 =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ]]; then
    usage >&2
    exit 1
fi
[[ $EUID == 0 ]] || die "Run this recovery with sudo."

gpu=$1
pci=/sys/bus/pci/devices
device=$pci/$gpu
driver=/sys/bus/pci/drivers/nvidia
power=/proc/driver/nvidia/gpus/$gpu/power
service=nvidia-powerd.service

exec 9>/run/lock/omarchy-nvidia-rtd3.lock
flock -n 9 || die "Another RTD3 recovery is running."

[[ -r $device/vendor && -r $device/class ]] || die "PCI device $gpu does not exist."
[[ $(<"$device/vendor") == 0x10de && $(<"$device/class") == 0x03* &&
    $device/driver -ef $driver ]] || die "$gpu must be an NVIDIA display controller bound to nvidia."

rtd3_status() {
    sed -n 's/^Runtime D3 status:[[:space:]]*//p' "$power"
}

status=$(rtd3_status)
case "$status" in
    Enabled*)
        printf 'Runtime D3 is already %s on %s.\n' "$status" "$gpu"
        exit 0
        ;;
    'Not supported'|'Disabled by default') ;;
    *) die "Unexpected runtime D3 status on $gpu: ${status:-missing}." ;;
esac
case "$(uname -r)" in
    7.3|7.3.*|7.3-*) ;;
    *) die "This recovery targets the Linux 7.3 probe regression." ;;
esac
command -v fuser >/dev/null || die "fuser is required to check for active NVIDIA clients."

controls=("$device/power/control")
for function in "$pci/${gpu%.*}".*; do
    if [[ -r $function/vendor && -r $function/class &&
        $(<"$function/vendor") == 0x10de && $(<"$function/class") == 0x040300 ]]; then
        controls+=("$function/power/control")
    fi
done
for control in "${controls[@]}"; do
    [[ -w $control ]] || die "Cannot write $control."
done

restore_modules() {
    local module
    local result=0
    for module in nvidia_modeset nvidia_uvm nvidia_drm; do
        if [[ ${removed[$module]:-} && ! -d /sys/module/$module ]]; then
            modprobe "$module" || result=1
        fi
    done
    return "$result"
}

cleanup() {
    local result=$?
    trap - EXIT

    if (( needs_bind )) && [[ ! -L $device/driver ]]; then
        if ! printf '%s\n' "$gpu" >"$driver/bind"; then
            printf 'Could not rebind %s. Reboot to restore the NVIDIA driver.\n' "$gpu" >&2
            result=1
        fi
    fi
    if ! restore_modules; then
        printf 'Could not restore all NVIDIA modules.\n' >&2
        result=1
    fi
    if (( restart_powerd )); then
        systemctl start "$service" || result=1
    fi
    exit "$result"
}

declare -A removed=()
needs_bind=0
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

needs_bind=1
printf 'Rebinding %s to nvidia.\n' "$gpu"
printf '%s\n' "$gpu" >"$driver/unbind"
printf '%s\n' "$gpu" >"$driver/bind"
needs_bind=0
restore_modules

for control in "${controls[@]}"; do
    printf 'auto\n' >"$control"
    [[ $(<"$control") == auto ]] || die "Runtime PM did not switch to auto on $control."
done

status=$(rtd3_status)
printf 'Runtime D3 status: %s\n' "$status"
[[ $status == Enabled* ]] || die "Rebinding did not enable Runtime D3 on $gpu."
if (( restart_powerd )); then
    restart_powerd=0
    printf '%s remains stopped for this boot.\n' "$service"
fi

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
[[ $state == D3cold && $runtime == suspended ]] || die "RTD3 is enabled, but the GPU has not reached D3cold."
