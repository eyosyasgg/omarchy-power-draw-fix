#!/usr/bin/env bash
# Configure an iGPU-only Omarchy session and recover NVIDIA runtime PM when needed.
set -euo pipefail

UDEV_RULE=/etc/udev/rules.d/80-nvidia-pm.rules
MODPROBE_CONF=/etc/modprobe.d/nvidia-rtd3.conf
PACMAN_HOOK=/etc/pacman.d/hooks/99-omarchy-nvidia-0w.hook
ENSURE_BIN=/usr/local/bin/omarchy-nvidia-0w-ensure

pci=/sys/bus/pci/devices
driver=/sys/bus/pci/drivers/nvidia
service=nvidia-powerd.service

usage() {
    printf 'Usage: %s {apply|revert|status|watch|recover [NVIDIA GPU PCI address]}\n' "$0"
    printf 'With no command, apply is assumed. Use sudo for recover.\n'
}

die() {
    printf '%s\n' "$*" >&2
    exit 1
}

target_user() {
    TARGET_USER=${SUDO_USER:-$(id -un)}
    TARGET_HOME=$(getent passwd "$TARGET_USER" | cut -d: -f6)
    [[ -n $TARGET_HOME && -d $TARGET_HOME ]] || die "Cannot locate the desktop user's home directory."
    HYPR_LUA="$TARGET_HOME/.config/hypr/hyprland.lua"
    TOGGLE_FILE="$TARGET_HOME/.config/hypr/igpu-only-enabled"
}

require_root() {
    [[ $EUID == 0 ]] || die "Run this command with sudo."
}

as_target() {
    if [[ $EUID == 0 && $TARGET_USER != root ]]; then
        runuser -u "$TARGET_USER" -- "$@"
    else
        "$@"
    fi
}

is_display_class() {
    [[ $1 == 0x0300* || $1 == 0x0302* ]]
}

detect_pci_addresses() {
    local dev vendor class parent
    IGPU_PCI=
    IGPU_VENDOR=
    DGPU_PCI=
    DGPU_AUDIO_PCI=
    ROOT_PORT_PCI=

    for dev in "$pci"/*; do
        [[ -r $dev/vendor && -r $dev/class ]] || continue
        vendor=$(<"$dev/vendor")
        class=$(<"$dev/class")
        is_display_class "$class" || continue
        case "$vendor" in
            0x8086|0x1002)
                # The boot display takes precedence when more than one Mesa GPU is present.
                if [[ -z $IGPU_PCI ]] || { [[ -r $dev/boot_vga ]] && [[ $(<"$dev/boot_vga") == 1 ]]; }; then
                    IGPU_PCI=${dev##*/}
                    IGPU_VENDOR=$vendor
                fi
                ;;
            0x10de)
                if [[ -z $DGPU_PCI ]]; then
                    DGPU_PCI=${dev##*/}
                    parent=$(dirname "$(readlink -f "$dev")")
                    ROOT_PORT_PCI=${parent##*/}
                fi
                ;;
        esac
    done
    [[ -n $IGPU_PCI && -n $DGPU_PCI ]] || die "Could not detect both a Mesa display GPU and an NVIDIA dGPU."
    for dev in "$pci/${DGPU_PCI%.*}".*; do
        if [[ -r $dev/vendor && -r $dev/class && $(<"$dev/vendor") == 0x10de &&
            $(<"$dev/class") == 0x040300 ]]; then
            DGPU_AUDIO_PCI=${dev##*/}
            break
        fi
    done
}

detect_vulkan_icd() {
    local stem
    case "$IGPU_VENDOR" in
        0x8086) stem=intel; VA_DRIVER=iHD ;;
        0x1002) stem=radeon; VA_DRIVER=radeonsi ;;
    esac
    for VK_ICD in "/usr/share/vulkan/icd.d/${stem}_icd.json" "/usr/share/vulkan/icd.d/${stem}_icd.x86_64.json"; do
        [[ ! -f $VK_ICD ]] || return 0
    done
    die "The Mesa Vulkan manifest for $IGPU_PCI is missing. Install its Vulkan driver first."
}

install_udev_and_modprobe() {
  tee "$UDEV_RULE" >/dev/null << 'EOF'
# Enable Runtime D3 (D3cold) power management for NVIDIA VGA/3D and Audio devices
ACTION=="add|bind|change", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x03[0-9]*", ATTR{power/control}="auto"
ACTION=="add|bind|change", SUBSYSTEM=="pci", ATTR{vendor}=="0x10de", ATTR{class}=="0x040300", ATTR{power/control}="auto"
EOF

  tee "$MODPROBE_CONF" >/dev/null << 'EOF'
# Fine-grained Runtime D3 (0x02) + S0ix + VRAM preservation for systemd hibernation
options nvidia NVreg_DynamicPowerManagement=0x02 NVreg_EnableS0ixPowerManagement=1 NVreg_PreserveVideoMemoryAllocations=1 NVreg_EnableGpuFirmware=1
options nvidia_drm modeset=1
EOF

  udevadm control --reload
  udevadm trigger --action=change --subsystem-match=pci --attr-match=vendor=0x10de
}

edit_hyprland() {
    as_target python3 - "$HYPR_LUA" "$1" "${IGPU_PCI:-}" "${VK_ICD:-}" "${VA_DRIVER:-}" <<'PYEOF'
from pathlib import Path
import re
import shutil
import sys
import tempfile

path_arg, action, igpu, icd, va = sys.argv[1:]
path = Path(path_arg).resolve(strict=True)
original = path.read_bytes()
begin = b"-- >>> OMARCHY-IGPU-0W-BEGIN <<<"
end = b"-- >>> OMARCHY-IGPU-0W-END <<<"
marker = re.compile(rb"(?m)^" + re.escape(begin) + rb"\r?\n.*?^" + re.escape(end) + rb"(?:\r?\n|\Z)", re.S)
matches = list(marker.finditer(original))
if original.count(begin) != len(matches) or original.count(end) != len(matches) or len(matches) > 1:
    raise SystemExit(f"Check the managed iGPU markers in {path} before running setup.")

managed = f"""-- >>> OMARCHY-IGPU-0W-BEGIN <<<
pcall(function()
  local home = os.getenv("HOME")
  if not home then return end
  local toggle = io.open(home .. "/.config/hypr/igpu-only-enabled", "r")
  if not toggle then return end
  toggle:close()

  local card
  for number = 0, 63 do
    local candidate = "card" .. number
    local sysfile = io.open("/sys/bus/pci/devices/{igpu}/drm/" .. candidate .. "/dev", "r")
    if sysfile then
      sysfile:close()
      card = "/dev/dri/" .. candidate
      break
    end
  end
  if not card then return end

  hl.env("AQ_DRM_DEVICES", card)
  hl.env("LIBVA_DRIVER_NAME", "{va}")
  hl.env("__GLX_VENDOR_LIBRARY_NAME", "mesa")
  hl.env("__EGL_VENDOR_LIBRARY_FILENAMES", "/usr/share/glvnd/egl_vendor.d/50_mesa.json")
  hl.env("VK_DRIVER_FILES", "{icd}")
  hl.env("VK_LOADER_DRIVERS_DISABLE", "*nvidia*")
  hl.env("NVD_BACKEND", "")
end)
-- >>> OMARCHY-IGPU-0W-END <<<
""".encode()
if b"\r\n" in original:
    managed = managed.replace(b"\n", b"\r\n")
if action == "revert":
    updated = marker.sub(b"", original)
elif matches:
    updated = marker.sub(lambda _: managed, original)
else:
    separator = b"\r\n" if b"\r\n" in original else b"\n"
    updated = original + separator * (1 if original.endswith(separator) else 2) + managed

if updated != original:
    with tempfile.NamedTemporaryFile(prefix=path.name + ".bak.", dir=path.parent, delete=False) as backup:
        backup.write(original)
    shutil.copymode(path, backup.name)
    with tempfile.NamedTemporaryFile(prefix=path.name + ".new.", dir=path.parent, delete=False) as staged:
        staged.write(updated)
    pending = Path(staged.name)
    try:
        shutil.copymode(path, pending)
        pending.replace(path)
    finally:
        pending.unlink(missing_ok=True)
    print(f"Updated {path}. Backup: {backup.name}")
PYEOF
}

warn_about_pollers() {
    if [[ -d $TARGET_HOME/.config/omarchy/plugins/nenadjokic.nvidia-hybrid ]]; then
        printf 'The NVIDIA Hybrid bar plugin is installed. Disable it if it polls nvidia-smi.\n' >&2
    fi
    if [[ -f $TARGET_HOME/.config/environment.d/95-omarchy-gpu-mode.conf ]]; then
        printf 'Review the legacy GPU overrides in %s/.config/environment.d/95-omarchy-gpu-mode.conf.\n' "$TARGET_HOME" >&2
    fi
}

install_update_hook() {
    if [[ ! $0 -ef $ENSURE_BIN ]]; then
        install -Dm755 -- "$0" "$ENSURE_BIN"
    fi
    install -d -- "${PACMAN_HOOK%/*}"
    cat >"$PACMAN_HOOK" <<EOF
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = omarchy*
Target = hyprland*
Target = nvidia*
Target = linux*

[Action]
Description = Refreshing Omarchy iGPU and NVIDIA runtime power configuration...
When = PostTransaction
Exec = /usr/bin/env SUDO_USER=$TARGET_USER $ENSURE_BIN refresh
EOF
}

cmd_apply() {
    require_root
    target_user
    [[ $TARGET_USER != root ]] || die "Run with sudo from the desktop user's account."
    [[ -f $HYPR_LUA ]] || die "Hyprland Lua config not found at $HYPR_LUA."
    detect_pci_addresses
    detect_vulkan_icd
    edit_hyprland apply
    install_udev_and_modprobe
    if [[ $1 == apply ]]; then
        as_target touch -- "$TOGGLE_FILE"
        install_update_hook
        warn_about_pollers
        printf 'Setup complete. Reboot before checking D3cold with the status command.\n'
    fi
}

cmd_revert() {
    require_root
    target_user
    [[ $TARGET_USER != root ]] || die "Run with sudo from the desktop user's account."
    if [[ -f $HYPR_LUA ]]; then edit_hyprland revert; fi
    as_target rm -f -- "$TOGGLE_FILE"
    rm -f -- "$UDEV_RULE" "$MODPROBE_CONF" "$PACMAN_HOOK" "$ENSURE_BIN"
    udevadm control --reload
    printf 'Removed the managed configuration. Reboot to apply the change.\n'
}

cmd_status() {
    local dev key value
    target_user
    detect_pci_addresses
    for dev in "$ROOT_PORT_PCI" "$DGPU_PCI" "$DGPU_AUDIO_PCI"; do
        [[ -n $dev && -d $pci/$dev ]] || continue
        printf '%s' "$dev"
        for key in power_state power/control power/runtime_status; do
            value=N/A
            if [[ -r $pci/$dev/$key ]]; then value=$(<"$pci/$dev/$key"); fi
            printf '  %s=%s' "${key##*/}" "$value"
        done
        printf '\n'
    done
    if [[ -r /sys/module/nvidia/version ]]; then
        printf 'NVIDIA driver: %s\n' "$(< /sys/module/nvidia/version)"
    fi
    if [[ -r /proc/driver/nvidia/gpus/$DGPU_PCI/power ]]; then
        sed -n '/^Runtime D3 status:/p' "/proc/driver/nvidia/gpus/$DGPU_PCI/power"
    fi
    printf 'nvidia-powerd: %s\n' "$(systemctl is-active "$service" 2>/dev/null || true)"
    if [[ $EUID == 0 ]] && command -v fuser >/dev/null; then
        local -a nodes=()
        nvidia_nodes "$DGPU_PCI"
        if (( ${#nodes[@]} )) && fuser -v "${nodes[@]}"; then
            printf 'The processes above hold NVIDIA device files.\n'
        else
            printf 'No NVIDIA device holders found.\n'
        fi
    fi
    if [[ -f $TOGGLE_FILE ]]; then
        printf 'iGPU-only toggle: enabled\n'
    else
        printf 'iGPU-only toggle: disabled\n'
    fi
}

cmd_watch() {
    local attempt
    for ((attempt = 0; attempt < 6; attempt++)); do
        if (( attempt )); then sleep 2; fi
        cmd_status
        if compgen -G '/sys/class/power_supply/BAT*/power_now' >/dev/null; then
            awk '{printf "Battery draw: %.2f W\n", $1 / 1e6}' /sys/class/power_supply/BAT*/power_now
        fi
    done
}

nvidia_nodes() {
    local had_nullglob=0
    if shopt -q nullglob; then had_nullglob=1; fi
    shopt -s nullglob
    nodes=(/dev/nvidia* /dev/nvidia-caps/* /dev/dri/by-path/*"$1"*)
    if (( !had_nullglob )); then shopt -u nullglob; fi
}

is_nvidia_gpu() {
    local path=$1 class
    [[ -r $path/vendor && -r $path/class && $path/driver -ef $driver ]] || return 1
    class=$(<"$path/class")
    [[ $(<"$path/vendor") == 0x10de ]] && is_display_class "$class"
}

cmd_recover() (
    if [[ $# -gt 1 || ( $# == 1 && ! $1 =~ ^[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-7]$ ) ]]; then
        usage >&2
        exit 1
    fi
    require_root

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

    declare -a nodes=()
    nvidia_nodes "$gpu"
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
)

action=${1:-apply}
if (( $# )); then shift; fi
if [[ $action != recover && $# != 0 ]]; then
    usage >&2
    exit 1
fi
case "$action" in
    apply|revert)
        if [[ $EUID != 0 ]]; then exec sudo -- "$0" "$action"; fi
        "cmd_$action" "$action"
        ;;
    refresh) cmd_apply refresh ;;
    status) cmd_status ;;
    watch) cmd_watch ;;
    recover) cmd_recover "$@" ;;
    --help|-h|help) usage ;;
    *) usage >&2; exit 1 ;;
esac
