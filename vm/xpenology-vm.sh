#!/usr/bin/env bash
# xpenology-vm.sh - Create an XPEnology (Synology DSM) VM with the Arc loader on Proxmox VE
#
# Style and conventions follow vm/ubuntu-vm.sh of community-scripts/ProxmoxVE (MIT):
#   https://github.com/community-scripts/ProxmoxVE/blob/main/vm/ubuntu-vm.sh
# Loader: https://github.com/AuxXxilium/arc
# License: MIT
#
# LƯU Ý: ubuntu-vm.sh hiện nạp thư viện vm-core.func từ mạng, và thư viện đó nạp
# tiếp api.func (gửi telemetry). Script này cố ý KHÔNG nạp thư viện nào để không
# gửi dữ liệu ra ngoài; các hàm msg_*, dialog... được viết lại tại đây.

# Với pipefail, "lệnh | grep -q" có thể báo lỗi giả (SIGPIPE), nên bên dưới dùng grep >/dev/null
set -Eeuo pipefail
shopt -s inherit_errexit

# ------------------------------------------------------------------------------
# Constants
# ------------------------------------------------------------------------------
APP="XPEnology"
ARC_REPO="AuxXxilium/arc"
BACKTITLE="Proxmox VE Helper Scripts - ${APP} (Arc loader)"
MAX_DATA_SLOTS=5          # qemu-server: MAX_SATA_DISKS = 6 (sata0-5), sata0 dành cho loader
LOADER_NEED_KIB=4194304   # 4 GiB: arc.img là 3700 MiB, tài liệu Arc yêu cầu tối thiểu 4 GB
MIN_RAM=4096              # Tài liệu Arc: 4 GB là mức tối thiểu tuyệt đối, khuyến nghị 6 GB
MIN_DATA_GIB=32
RUN_UUID="$(cat /proc/sys/kernel/random/uuid)" # Gắn vào SMBIOS để nhận diện đúng VM của lần chạy này

# ------------------------------------------------------------------------------
# State
# ------------------------------------------------------------------------------
TEMP_DIR=""
VMID=""
VM_CREATING=0 # 1 = đã gọi qm create, lỗi từ đây trở đi thì phải huỷ VM
VM_DONE=0     # 1 = VM đã hoàn chỉnh, không huỷ nữa
DIALOG_RESULT=""
IMG_FILE=""
LOADER_VERSION=""
MODE="default"
USE_VIRTUAL=0
USE_DISKS=0
USE_HBA=0
DATA_STORAGE=""
DATA_SIZE="$MIN_DATA_GIB"
PASS_DISKS=()                                      # tên kernel (sda, sdb...) của ổ được chọn
PASS_PCI=()                                        # địa chỉ PCI đầy đủ, ví dụ 0000:01:00.0
declare -A DISK_BYID=() DISK_NOTE=() DISK_SERIAL=() # tra cứu theo tên kernel

# ------------------------------------------------------------------------------
# Colors, icons, messages (community-scripts style)
# ------------------------------------------------------------------------------
YW=$'\033[33m'
BL=$'\033[36m'
RD=$'\033[01;31m'
BGN=$'\033[4;92m'
GN=$'\033[1;92m'
DGN=$'\033[32m'
CL=$'\033[m'
BOLD=$'\033[1m'
BFR=$'\r\033[K'
TAB="  "
CM="${TAB}✔️${TAB}"
CROSS="${TAB}✖️${TAB}"
INFO="${TAB}💡${TAB}"
HOURGLASS="${TAB}⏳${TAB}"

msg_info() { printf '%s%s%s%s' "$HOURGLASS" "$YW" "$1" "$CL" >&2; }
msg_ok() { printf '%s%s%s%s%s\n' "$BFR" "$CM" "$GN" "$1" "$CL" >&2; }
msg_error() { printf '%s%s%s%s%s\n' "$BFR" "$CROSS" "$RD" "$1" "$CL" >&2; }
msg_warn() { printf '%s%s%s%s%s\n' "$BFR" "$INFO" "$YW" "$1" "$CL" >&2; }
print_kv() { printf '%s%s%s%s%s: %s%s%s\n' "$TAB" "$1" "$BOLD" "$DGN" "$2" "$BGN" "$3" "$CL"; }

header_info() {
  if [[ -t 1 && "${TERM:-dumb}" != "dumb" ]]; then clear || true; fi
  cat <<"EOF"
   _  __ ____  ______                  __
  | |/ // __ \/ ____/___  ____  ____  / /___  ____ ___  __
  |   // /_/ / __/ / __ \/ __ \/ __ \/ / __ \/ __ `/ / / /
 /   |/ ____/ /___/ / / / /_/ / /_/ / / /_/ / /_/ / /_/ /
/_/|_/_/   /_____/_/ /_/\____/\____/_/\____/\__, /\__, /
                 DSM on Proxmox - Arc      /____//____/
EOF
}

die() {
  msg_error "$1"
  exit "${2:-1}"
}

exit_script() {
  msg_error "User exited script"
  exit 0
}

# ------------------------------------------------------------------------------
# Traps
# ------------------------------------------------------------------------------
error_handler() {
  local rc="$1" line="$2" cmd="$3"
  # inherit_errexit + -E: subshell cũng kích hoạt ERR; chỉ báo lỗi ở shell chính
  ((BASH_SUBSHELL == 0)) || return 0
  printf '\n%s[ERROR]%s in line %s%s%s: exit code %s%s%s: while executing command %s%s%s\n' \
    "$RD" "$CL" "$RD" "$line" "$CL" "$RD" "$rc" "$CL" "$YW" "$cmd" "$CL" >&2
}

# Chỉ huỷ VM khi UUID trong SMBIOS trùng với lần chạy này, nên không bao giờ đụng
# tới VM khác. qm destroy bỏ qua các ổ khai báo bằng đường dẫn tuyệt đối
# (qemu-server: destroy_vm -> drive_has_absolute_path), nên ổ passthrough an toàn.
destroy_partial_vm() {
  ((VM_CREATING == 1 && VM_DONE == 0)) || return 0
  [[ -n "$VMID" ]] || return 0
  qm config "$VMID" 2>/dev/null | grep "uuid=${RUN_UUID}" >/dev/null || return 0
  msg_warn "Removing the unfinished VM ${VMID}"
  qm stop "$VMID" >/dev/null 2>&1 || true
  if qm destroy "$VMID" --purge 1 >/dev/null 2>&1; then
    msg_ok "Removed the unfinished VM ${VMID}"
  else
    msg_error "Could not remove VM ${VMID}. Remove it manually: qm destroy ${VMID}"
  fi
}

cleanup() {
  local rc=$?
  trap - ERR EXIT
  trap '' INT TERM HUP
  set +e
  destroy_partial_vm
  if [[ -n "$TEMP_DIR" && -d "$TEMP_DIR" ]]; then rm -rf -- "$TEMP_DIR"; fi
  exit "$rc"
}

trap 'error_handler "$?" "$LINENO" "$BASH_COMMAND"' ERR
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# ------------------------------------------------------------------------------
# Dialog helper: result in DIALOG_RESULT; returns 0 = OK, 1 = Cancel/No.
# ESC (255) ends the script, as in community-scripts.
# ------------------------------------------------------------------------------
dialog() {
  local box="$1" title="$2" rc=0
  shift 2
  DIALOG_RESULT=""
  case "$box" in
  yesno | msgbox)
    whiptail --backtitle "$BACKTITLE" --title "$title" "--$box" "$@" || rc=$?
    ;;
  *)
    DIALOG_RESULT="$(whiptail --backtitle "$BACKTITLE" --title "$title" "--$box" "$@" 3>&1 1>&2 2>&3)" || rc=$?
    ;;
  esac
  ((rc <= 1)) && return "$rc"
  if [[ -n "$DIALOG_RESULT" ]]; then die "whiptail: ${DIALOG_RESULT}"; fi
  exit_script
}

# ------------------------------------------------------------------------------
# 1. Environment checks
# ------------------------------------------------------------------------------
check_root() {
  [[ "$(id -u)" -eq 0 ]] || die "Please run this script as root."
}

pve_check() {
  command -v pveversion >/dev/null 2>&1 || die "This is not a Proxmox VE host (pveversion not found)."
  local ver major minor
  ver="$(pveversion | awk -F'/' '{print $2}' | awk -F'-' '{print $1}')"
  if [[ ! "$ver" =~ ^([0-9]+)\.([0-9]+) ]]; then die "Cannot parse the Proxmox VE version: '${ver}'"; fi
  major="${BASH_REMATCH[1]}" minor="${BASH_REMATCH[2]}"
  # Cùng khoảng phiên bản với vm-core.func của community-scripts: 8.0-8.9, 9.0-9.3
  if ((major == 8)) || ((major == 9 && minor <= 3)); then
    msg_ok "Proxmox VE ${ver}"
  else
    die "Proxmox VE ${ver} is not supported. Supported: 8.0 - 8.9 and 9.0 - 9.3." 105
  fi
}

arch_check() {
  [[ "$(dpkg --print-architecture)" == "amd64" ]] || die "Arc only runs on amd64 hosts." 106
}

kvm_check() {
  [[ -c /dev/kvm ]] || die "KVM is not available (/dev/kvm missing). Enable VT-x or AMD-V in the BIOS/UEFI."
}

terminal_check() {
  local rows cols
  [[ -r /dev/tty ]] || die "No terminal available. Run: bash -c \"\$(curl -fsSL <script-url>)\""
  read -r rows cols < <(stty size </dev/tty 2>/dev/null || echo "0 0") || true
  if ((rows > 0 && cols > 0)) && ((rows < 22 || cols < 78)); then
    die "The terminal is ${cols}x${rows}; the menus need at least 78x22."
  fi
}

ensure_tools() {
  local entry cmd pkg missing=()
  for entry in curl:curl jq:jq unzip:unzip gzip:gzip whiptail:whiptail lspci:pciutils; do
    cmd="${entry%%:*}" pkg="${entry##*:}"
    command -v "$cmd" >/dev/null 2>&1 || missing+=("$pkg")
  done
  ((${#missing[@]} == 0)) && return 0
  msg_info "Installing: ${missing[*]}"
  # apt-get update có thể lỗi vì repo enterprise không có key; vẫn thử cài tiếp
  apt-get update >/dev/null 2>&1 || true
  DEBIAN_FRONTEND=noninteractive apt-get install -y "${missing[@]}" >/dev/null 2>&1 ||
    die "Could not install: ${missing[*]}. Check the APT repositories of this node."
  msg_ok "Installed: ${missing[*]}"
}

network_check() {
  # Có mã HTTP bất kỳ nghĩa là tới được GitHub; curl chỉ lỗi khi DNS/kết nối/TLS hỏng
  curl -sS -o /dev/null --max-time 15 https://api.github.com/ 2>/dev/null ||
    die "Cannot reach api.github.com. Check DNS, gateway and proxy settings of this node."
}

# ------------------------------------------------------------------------------
# Detection helpers
# ------------------------------------------------------------------------------
# /cluster/nextid --vmid kiểm tra ID trên toàn cluster, kể cả CT và node khác
vmid_is_free() { pvesh get /cluster/nextid --vmid "$1" >/dev/null 2>&1; }

next_vmid() { pvesh get /cluster/nextid | tr -dc '0-9'; }

list_bridges() {
  { ip -o link show type bridge; ip -o link show type openvswitch || true; } 2>/dev/null |
    awk -F': ' '{print $2}' | sed 's/@.*//' | { grep -vE '^(fwbr|docker|br-|ovs-system)' || true; } | sort -u
}

default_bridge() {
  local bridges
  bridges="$(list_bridges)"
  if grep -qx vmbr0 <<<"$bridges"; then echo vmbr0; else head -n1 <<<"$bridges"; fi
}

gen_mac() {
  # 02: = địa chỉ do quản trị cục bộ cấp, không trùng OUI thật
  od -An -N5 -tx1 /dev/urandom | tr 'a-f' 'A-F' | awk '{printf "02:%s:%s:%s:%s:%s", $1, $2, $3, $4, $5}'
}

host_cpus() { grep -c '^processor' /proc/cpuinfo; }
host_ram_mib() { awk '/^MemTotal:/ {print int($2 / 1024)}' /proc/meminfo; }

# iscsi/iscsidirect chỉ dùng LUN có sẵn, esxi/pbs không chứa được đĩa VM mới
list_storages() {
  pvesm status -content images -enabled 1 2>/dev/null |
    awk 'NR > 1 && $3 == "active" && $2 !~ /^(iscsi|iscsidirect|esxi|pbs)$/ {print $1, $2, $6}'
}
storage_type() { list_storages | awk -v s="$1" '$1 == s {print $2}'; }
storage_free_kib() { list_storages | awk -v s="$1" '$1 == s {print $3}'; }

# Khác biệt giữa các loại storage (giống vm_apply_storage_layout của community-scripts):
#  - dir/nfs/cifs: file, dùng qcow2 để có snapshot
#  - còn lại (lvm, lvmthin, zfspool, rbd, btrfs...): để PVE tự chọn định dạng mặc định
storage_format_opt() {
  case "$(storage_type "$1")" in
  dir | nfs | cifs) echo ",format=qcow2" ;;
  *) echo "" ;;
  esac
}
storage_ssd_opt() {
  case "$(storage_type "$1")" in
  dir | nfs | cifs | btrfs) echo "" ;;
  *) echo ",discard=on,ssd=1" ;;
  esac
}

# select_storage <title> <needed KiB>; kết quả ở DIALOG_RESULT
select_storage() {
  local title="$1" need="$2" name type free state="ON" menu=()
  while read -r name type free; do
    menu+=("$name" "Type: ${type}  Free: $(numfmt --from-unit=1024 --to=iec "$free")B" "$state")
    state="OFF"
  done < <(list_storages)
  ((${#menu[@]} > 0)) || die "No active storage with content type 'Disk image' found." 119
  while true; do
    if ((${#menu[@]} == 3)); then
      DIALOG_RESULT="${menu[0]}"
    else
      dialog radiolist "$title" "Select a storage pool (Spacebar to select):" 18 74 8 "${menu[@]}" || exit_script
      [[ -n "$DIALOG_RESULT" ]] || continue
    fi
    free="$(storage_free_kib "$DIALOG_RESULT")"
    ((free >= need)) && return 0
    if ((${#menu[@]} == 3)); then
      die "Storage ${DIALOG_RESULT} has less than $((need / 1048576)) GiB free."
    fi
    dialog msgbox "NOT ENOUGH SPACE" "Storage ${DIALOG_RESULT} has less than $((need / 1048576)) GiB free." 8 64
  done
}

# ------------------------------------------------------------------------------
# 3. Settings
# ------------------------------------------------------------------------------
default_settings() {
  local ram
  MODE="default"
  VMID="$(next_vmid)"
  HN="xpenology"
  CORE_COUNT=2
  if (($(host_cpus) < CORE_COUNT)); then CORE_COUNT="$(host_cpus)"; fi
  # Khuyến nghị 6 GB; máy chủ dưới 10 GB RAM thì lùi về mức tối thiểu 4 GB
  ram="$(host_ram_mib)"
  RAM_SIZE=6144
  if ((ram < 10240)); then RAM_SIZE="$MIN_RAM"; fi
  BRG="$(default_bridge)"
  MAC="$(gen_mac)"
  VLAN=""
  NIC_MODEL="virtio"
  BIOS_TYPE="ovmf"
  CPU_MODEL="host"
}

advanced_settings() {
  local value state bridge menu
  MODE="advanced"

  while true; do
    dialog inputbox "VIRTUAL MACHINE ID" "Set Virtual Machine ID" 8 58 "$VMID" --cancel-button Exit-Script || exit_script
    value="${DIALOG_RESULT//[[:space:]]/}"
    [[ -n "$value" ]] || value="$(next_vmid)"
    if [[ ! "$value" =~ ^[1-9][0-9]{2,8}$ ]]; then
      dialog msgbox "INVALID ID" "Use a number from 100 to 999999999." 8 58
    elif ! vmid_is_free "$value"; then
      # Không cho ghi đè: huỷ VM có sẵn là việc người dùng phải tự làm ngoài script
      dialog msgbox "ID IN USE" "ID ${value} already belongs to a VM or container.\n\nThis script never overwrites an existing guest. Choose another ID." 11 62
    else
      VMID="$value"
      break
    fi
  done

  while true; do
    dialog inputbox "HOSTNAME" "Set Hostname" 8 58 "$HN" --cancel-button Exit-Script || exit_script
    value="$(tr '[:upper:]' '[:lower:]' <<<"${DIALOG_RESULT//[[:space:]]/}")"
    if [[ "$value" =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]]; then
      HN="$value"
      break
    fi
    dialog msgbox "INVALID HOSTNAME" "Use letters, digits and hyphens (max. 63), not starting or ending with a hyphen." 9 62
  done

  while true; do
    dialog inputbox "CORE COUNT" "Allocate CPU Cores (this host has $(host_cpus) threads)" 8 58 "$CORE_COUNT" --cancel-button Exit-Script || exit_script
    value="$DIALOG_RESULT"
    if [[ "$value" =~ ^[1-9][0-9]{0,3}$ ]] && ((value <= $(host_cpus))); then
      CORE_COUNT="$value"
      break
    fi
    dialog msgbox "INVALID INPUT" "Enter a number from 1 to $(host_cpus)." 8 58
  done

  while true; do
    dialog inputbox "RAM" "Allocate RAM in MiB (minimum ${MIN_RAM}, Arc recommends 6144)" 8 66 "$RAM_SIZE" --cancel-button Exit-Script || exit_script
    value="$DIALOG_RESULT"
    if [[ "$value" =~ ^[1-9][0-9]{0,7}$ ]] && ((value >= MIN_RAM)); then
      RAM_SIZE="$value"
      break
    fi
    dialog msgbox "INVALID INPUT" "Enter at least ${MIN_RAM} MiB. Arc does not support less than 4 GB." 8 62
  done

  menu=()
  while read -r bridge; do
    [[ -n "$bridge" ]] || continue
    state="OFF"
    if [[ "$bridge" == "$BRG" ]]; then state="ON"; fi
    menu+=("$bridge" " " "$state")
  done < <(list_bridges)
  dialog radiolist "BRIDGE" "Select a bridge (Spacebar to select):" 16 58 6 "${menu[@]}" --cancel-button Exit-Script || exit_script
  BRG="${DIALOG_RESULT:-$BRG}"

  while true; do
    dialog inputbox "VLAN" "Set a VLAN tag (leave blank for none)" 8 58 "$VLAN" --cancel-button Exit-Script || exit_script
    value="${DIALOG_RESULT//[[:space:]]/}"
    if [[ -z "$value" ]] || { [[ "$value" =~ ^[1-9][0-9]{0,3}$ ]] && ((value <= 4094)); }; then
      VLAN="$value"
      break
    fi
    dialog msgbox "INVALID INPUT" "VLAN must be a number from 1 to 4094, or blank." 8 58
  done

  while true; do
    dialog inputbox "MAC ADDRESS" "Set a MAC Address" 8 58 "$MAC" --cancel-button Exit-Script || exit_script
    value="$(tr '[:lower:]' '[:upper:]' <<<"${DIALOG_RESULT//[[:space:]]/}")"
    # Chữ số hex thứ hai phải chẵn: PVE từ chối địa chỉ multicast
    if [[ "$value" =~ ^[0-9A-F][02468ACE](:[0-9A-F]{2}){5}$ ]]; then
      MAC="$value"
      break
    fi
    dialog msgbox "INVALID INPUT" "Use a unicast address in the form 02:AB:CD:EF:12:34." 8 60
  done

  dialog radiolist "NETWORK MODEL" "Choose the NIC model" 13 66 4 \
    "virtio" "VirtIO (default, used by Arc's own QEMU setup)" ON \
    "e1000e" "Intel 82574L" OFF \
    "e1000" "Intel 82540EM" OFF \
    "vmxnet3" "VMware vmxnet3" OFF --cancel-button Exit-Script || exit_script
  NIC_MODEL="${DIALOG_RESULT:-virtio}"

  dialog radiolist "BIOS" "Choose the firmware" 11 66 2 \
    "ovmf" "UEFI, Secure Boot off (recommended by Arc)" ON \
    "seabios" "Legacy BIOS (fallback if UEFI does not boot)" OFF --cancel-button Exit-Script || exit_script
  BIOS_TYPE="${DIALOG_RESULT:-ovmf}"

  dialog radiolist "CPU MODEL" "Choose the CPU type" 12 72 3 \
    "host" "All host CPU features (recommended)" ON \
    "x86-64-v3" "Has MOVBE/BMI2, allows migration (Haswell+)" OFF \
    "x86-64-v2-AES" "Older CPUs, no MOVBE/BMI2 (limits DSM 7.3+)" OFF --cancel-button Exit-Script || exit_script
  CPU_MODEL="${DIALOG_RESULT:-host}"
}

choose_settings() {
  default_settings
  [[ -n "$VMID" ]] || die "Could not get a free VM ID from the cluster."
  [[ -n "$BRG" ]] || die "No network bridge found on this node. Create one under System > Network."
  if dialog yesno "SETTINGS" "Use Default Settings?\n\nDefaults:\n - ${CORE_COUNT} CPU cores (host), ${RAM_SIZE} MiB RAM\n - q35, UEFI, VirtIO network on ${BRG}\n\nStorage and data disks are asked in both modes." 15 62 --no-button Advanced; then
    :
  else
    advanced_settings
  fi
  select_storage "LOADER STORAGE" "$LOADER_NEED_KIB"
  STORAGE="$DIALOG_RESULT"
}

# ------------------------------------------------------------------------------
# 5. Data disks
# ------------------------------------------------------------------------------
# In ra lý do nếu ổ đang được host sử dụng (không được phép passthrough).
disk_busy_reason() {
  local dev="/dev/$1" conf vmid path mnt part
  mnt="$(lsblk -nro MOUNTPOINT "$dev" | awk 'NF && !seen {print; seen = 1}')"
  if [[ -n "$mnt" ]]; then
    echo "mounted on ${mnt}"
    return 0
  fi
  # Con kiểu lvm/raid/crypt/mpath đang hoạt động = ổ thuộc LVM, mdraid, LUKS, Ceph OSD, multipath
  if lsblk -nro TYPE "$dev" | grep -E '^(lvm|raid|linear|crypt|dm|mpath)' >/dev/null; then
    echo "active LVM/RAID/crypt/multipath member"
    return 0
  fi
  if command -v zpool >/dev/null 2>&1; then
    # -L: phân giải link về /dev/sdX, -P: in đường dẫn đầy đủ
    while read -r part; do
      if zpool status -LP 2>/dev/null | awk '{print $1}' | grep -x -- "$part" >/dev/null; then
        echo "member of an imported ZFS pool"
        return 0
      fi
    done < <(lsblk -nrpo NAME "$dev")
  fi
  for conf in /etc/pve/qemu-server/*.conf; do
    [[ -e "$conf" ]] || continue
    vmid="$(basename "$conf" .conf)"
    while read -r path; do
      if [[ "$(readlink -f "$path" 2>/dev/null || true)" == "$dev" ]] && qm status "$vmid" 2>/dev/null | grep running >/dev/null; then
        echo "used by running VM ${vmid}"
        return 0
      fi
    done < <(grep -oE '/dev/[^,[:space:]]+' "$conf" || true)
  done
  return 0
}

# Dấu vết dữ liệu trên ổ (không bị host dùng nhưng có thể chứa dữ liệu cũ)
disk_data_note() {
  local dev="/dev/$1" parts fs conf path note=""
  parts="$(lsblk -nro TYPE "$dev" | grep -c '^part' || true)"
  fs="$(lsblk -nro FSTYPE "$dev" | awk 'NF' | sort -u | paste -sd, -)"
  if ((parts > 0)); then note="${parts} partition(s)"; fi
  if [[ -n "$fs" ]]; then note="${note:+${note}, }${fs}"; fi
  for conf in /etc/pve/qemu-server/*.conf; do
    [[ -e "$conf" ]] || continue
    while read -r path; do
      if [[ "$(readlink -f "$path" 2>/dev/null || true)" == "$dev" ]]; then
        note="${note:+${note}, }assigned to VM $(basename "$conf" .conf)"
        break
      fi
    done < <(grep -oE '/dev/[^,[:space:]]+' "$conf" || true)
  done
  echo "$note"
}

# Chọn một link by-id ổn định cho ổ, ưu tiên tên có model + serial
disk_by_id() {
  local want="/dev/$1" prefix link
  for prefix in ata- nvme- scsi- usb- virtio- wwn-; do
    for link in /dev/disk/by-id/"$prefix"*; do
      [[ -e "$link" ]] || continue
      case "$link" in *-part[0-9]* | */nvme-eui.* | */nvme-nvme.*) continue ;; esac
      if [[ "$(readlink -f "$link")" == "$want" ]]; then
        echo "$link"
        return 0
      fi
    done
  done
  return 0
}

list_host_disks() {
  lsblk -dnbro NAME,TYPE,SIZE | awk '$2 == "disk" && $3 > 0 {print $1}' |
    { grep -vE '^(zd|rbd|nbd|loop|ram|fd|drbd|dm-|md)' || true; }
}

# Ổ nằm sau controller PCI nào: /sys/block/sda -> .../0000:01:00.0/.../block/sda
disk_on_pci() { [[ "$(readlink -f "/sys/block/$1")" == */"$2"/* ]]; }

select_pci_controllers() {
  local addr class busy disk desc disks member mclass drv blocked menu=() hidden=""

  # PVE bật IOMMU mặc định cho AMD và cho Intel từ kernel 6.8; thư mục này rỗng nếu IOMMU tắt
  if ! compgen -G "/sys/kernel/iommu_groups/*" >/dev/null; then
    dialog msgbox "IOMMU NOT ENABLED" "Controller passthrough needs IOMMU, which is not active on this host.\n\n1. Enable VT-d / AMD-Vi (IOMMU) in the BIOS/UEFI.\n2. On Intel with a kernel older than 6.8, add intel_iommu=on to the kernel command line.\n3. Reboot and check: dmesg | grep -e DMAR -e IOMMU -e AMD-Vi\n\nThis script does not change the host. Controller passthrough is skipped." 18 74
    return 1
  fi

  for addr in /sys/bus/pci/devices/*; do
    class="$(<"${addr}/class")"
    # 0100 SCSI, 0104 RAID, 0106 SATA, 0107 SAS
    case "$class" in 0x0100* | 0x0104* | 0x0106* | 0x0107*) ;; *) continue ;; esac
    addr="$(basename "$addr")"
    desc="$(lspci -s "$addr" | cut -d' ' -f2- | sed 's/^[^:]*: //')"
    blocked=""
    disks=""
    while read -r disk; do
      [[ -n "$disk" ]] || continue
      disk_on_pci "$disk" "$addr" || continue
      disks="${disks:+${disks} }${disk}"
      busy="$(disk_busy_reason "$disk")"
      if [[ -n "$busy" ]]; then blocked="disk ${disk} is ${busy}"; fi
    done < <(list_host_disks)
    # VFIO chỉ chạy khi mọi thiết bị khác trong nhóm IOMMU không bị driver của host
    # giữ (trừ PCI bridge). Nếu không, qm start sẽ báo "group is not viable".
    if [[ ! -e "/sys/bus/pci/devices/${addr}/iommu_group" ]]; then
      blocked="no IOMMU group"
    else
      for member in "/sys/bus/pci/devices/${addr}/iommu_group/devices/"*; do
        [[ "$(basename "$member")" == "$addr" ]] && continue
        mclass="$(<"${member}/class")"
        [[ "$mclass" == 0x0604* ]] && continue
        [[ -e "${member}/driver" ]] || continue
        drv="$(basename "$(readlink -f "${member}/driver")")"
        case "$drv" in vfio-pci | pci-stub | pcieport) continue ;; esac
        blocked="IOMMU group shared with $(basename "$member") (${drv})"
      done
    fi
    if [[ -n "$blocked" ]]; then
      hidden+="${addr}: ${blocked}\n"
      continue
    fi
    menu+=("$addr" "$(cut -c1-44 <<<"$desc") [${disks:-no disks}]" OFF)
  done

  if ((${#menu[@]} == 0)); then
    dialog msgbox "NO USABLE CONTROLLER" "No SATA/SAS controller can be passed through.\n\n${hidden}" 18 76
    return 1
  fi
  if [[ -n "$hidden" ]]; then
    dialog msgbox "CONTROLLERS NOT OFFERED" "These controllers cannot be passed through safely:\n\n${hidden}" 18 76
  fi
  dialog checklist "PCI CONTROLLERS" "The host loses the controller and ALL disks on it while the VM runs." \
    18 76 8 "${menu[@]}" --separate-output || return 1
  [[ -n "$DIALOG_RESULT" ]] || return 1
  mapfile -t PASS_PCI <<<"$DIALOG_RESULT"
}

select_physical_disks() {
  local max="$1" disk addr busy byid size model skip menu=() hidden=""
  while read -r disk; do
    [[ -n "$disk" ]] || continue
    skip=0
    for addr in "${PASS_PCI[@]}"; do
      if disk_on_pci "$disk" "$addr"; then skip=1; fi # đã đi theo controller
    done
    ((skip == 0)) || continue
    busy="$(disk_busy_reason "$disk")"
    byid="$(disk_by_id "$disk")"
    if [[ -z "$busy" && -z "$byid" ]]; then busy="without a /dev/disk/by-id name"; fi
    if [[ -n "$busy" ]]; then
      hidden+="${disk}: ${busy}\n"
      continue
    fi
    size="$(lsblk -dnro SIZE "/dev/${disk}")"
    model="$(lsblk -dno MODEL "/dev/${disk}" | xargs || true)"
    DISK_BYID[$disk]="$byid"
    DISK_NOTE[$disk]="$(disk_data_note "$disk")"
    # serial= của PVE tối đa 20 byte; lấy 20 ký tự cuối vì phần đuôi khác nhau giữa các ổ
    DISK_SERIAL[$disk]="$(lsblk -dno SERIAL "/dev/${disk}" | tr -dc 'A-Za-z0-9_-' | tail -c 20)"
    menu+=("$disk" "${size} ${model:-disk}${DISK_NOTE[$disk]:+ [${DISK_NOTE[$disk]}]}" OFF)
  done < <(list_host_disks)

  if ((${#menu[@]} == 0)); then
    dialog msgbox "NO USABLE DISK" "No free physical disk found.\n\n${hidden}" 18 76
    return 1
  fi
  if [[ -n "$hidden" ]]; then
    dialog msgbox "DISKS NOT OFFERED" "These disks are in use by this host:\n\n${hidden}" 18 76
  fi
  while true; do
    dialog checklist "PHYSICAL DISKS" "Select up to ${max} disk(s) (Spacebar to select):" \
      18 76 8 "${menu[@]}" --separate-output || return 1
    [[ -n "$DIALOG_RESULT" ]] || return 1
    mapfile -t PASS_DISKS <<<"$DIALOG_RESULT"
    ((${#PASS_DISKS[@]} <= max)) && return 0
    dialog msgbox "TOO MANY DISKS" "Proxmox VE has 6 SATA ports per VM (sata0-sata5) and sata0 holds the loader.\n\nSelect at most ${max}. Pass through the whole controller for more disks." 12 70
  done
}

confirm_passthrough() {
  local disk addr note text=""
  for disk in "${PASS_DISKS[@]}"; do
    text+=" - ${disk}: $(basename "${DISK_BYID[$disk]}")\n"
    if [[ -n "${DISK_NOTE[$disk]}" ]]; then text+="   CONTAINS DATA: ${DISK_NOTE[$disk]}\n"; fi
  done
  for addr in "${PASS_PCI[@]}"; do
    text+=" - controller ${addr} with all its disks\n"
    while read -r disk; do
      if [[ -n "$disk" ]] && disk_on_pci "$disk" "$addr"; then
        note="$(disk_data_note "$disk")"
        text+="   ${disk}${note:+ CONTAINS DATA: ${note}}\n"
      fi
    done < <(list_host_disks)
  done
  [[ -n "$text" ]] || return 0
  # Mặc định là No, và phải gõ YES: DSM sẽ phân vùng lại ổ khi cài đặt
  dialog yesno "WARNING - DATA LOSS" "DSM will partition and format these disks during setup.\nALL DATA ON THEM WILL BE LOST:\n\n${text}\nContinue?" 22 76 --defaultno || return 1
  dialog inputbox "WARNING - DATA LOSS" "Type YES to confirm the passthrough:" 9 60 "" || return 1
  [[ "$DIALOG_RESULT" == "YES" ]]
}

choose_data_disks() {
  local max free need choice
  while true; do
    USE_VIRTUAL=0 USE_DISKS=0 USE_HBA=0
    PASS_DISKS=() PASS_PCI=()
    dialog checklist "DATA DISKS" "Select one or more types, or none to skip (Spacebar to select):" 13 76 3 \
      "virtual" "Virtual disk on a Proxmox storage" ON \
      "disks" "Pass through physical disks (/dev/disk/by-id)" OFF \
      "controller" "Pass through a whole SATA/SAS controller (IOMMU)" OFF \
      --separate-output --cancel-button Exit-Script || exit_script
    while read -r choice; do
      case "$choice" in
      virtual) USE_VIRTUAL=1 ;;
      disks) USE_DISKS=1 ;;
      controller) USE_HBA=1 ;;
      esac
    done <<<"$DIALOG_RESULT"

    if ((USE_HBA == 1)); then select_pci_controllers || USE_HBA=0; fi
    if ((USE_DISKS == 1)); then
      max=$((MAX_DATA_SLOTS - USE_VIRTUAL))
      select_physical_disks "$max" || { USE_DISKS=0 PASS_DISKS=(); }
    fi
    if ((USE_HBA + USE_DISKS > 0)) && ! confirm_passthrough; then
      dialog msgbox "PASSTHROUGH CANCELLED" "Nothing was changed. Choose the data disks again." 8 60
      continue
    fi

    if ((USE_VIRTUAL == 1)); then
      while true; do
        dialog inputbox "VIRTUAL DISK SIZE" "Data disk size in GiB (minimum ${MIN_DATA_GIB})" 8 58 "$DATA_SIZE" --cancel-button Exit-Script || exit_script
        if [[ "$DIALOG_RESULT" =~ ^[1-9][0-9]{0,5}$ ]] && ((DIALOG_RESULT >= MIN_DATA_GIB)); then break; fi
        dialog msgbox "INVALID INPUT" "Enter a whole number of at least ${MIN_DATA_GIB}." 8 58
      done
      DATA_SIZE="$DIALOG_RESULT"
      select_storage "DATA DISK STORAGE" 1048576
      DATA_STORAGE="$DIALOG_RESULT"
      need=$((DATA_SIZE * 1048576))
      if [[ "$DATA_STORAGE" == "$STORAGE" ]]; then need=$((need + LOADER_NEED_KIB)); fi
      free="$(storage_free_kib "$DATA_STORAGE")"
      # Storage thin cho phép cấp quá dung lượng, nên chỉ cảnh báo chứ không chặn
      if ((free < need)); then
        dialog yesno "LOW SPACE" "${DATA_STORAGE} has $((free / 1048576)) GiB free, but the disks can grow to $((need / 1048576)) GiB.\n\nOn thick storage the creation fails; on thin storage the pool can run full.\n\nContinue anyway?" 14 70 --defaultno || continue
      fi
    fi

    if ((USE_VIRTUAL + USE_DISKS + USE_HBA == 0)); then
      dialog yesno "NO DATA DISK" "DSM needs at least one data disk to install.\nYou can add one later in the Hardware tab.\n\nContinue without a data disk?" 11 62 --defaultno || continue
    fi
    return 0
  done
}

# ------------------------------------------------------------------------------
# Summary
# ------------------------------------------------------------------------------
print_summary() {
  local disk addr n=1
  print_kv "🆔  " "Virtual Machine ID" "$VMID"
  print_kv "🏠  " "Hostname" "$HN"
  print_kv "📦  " "Machine Type" "q35"
  print_kv "⚙️  " "BIOS" "$([[ "$BIOS_TYPE" == ovmf ]] && echo "OVMF (UEFI, Secure Boot off)" || echo SeaBIOS)"
  print_kv "🖥️  " "CPU Model" "$CPU_MODEL"
  print_kv "🧠  " "CPU Cores" "$CORE_COUNT"
  print_kv "🛠️  " "RAM Size" "${RAM_SIZE} MiB"
  print_kv "🌉  " "Bridge" "$BRG"
  print_kv "📡  " "NIC Model" "$NIC_MODEL"
  print_kv "🔗  " "MAC Address" "$MAC"
  print_kv "🏷️  " "VLAN" "${VLAN:-None}"
  print_kv "💾  " "Loader (sata0)" "Arc on ${STORAGE}"
  for disk in "${PASS_DISKS[@]}"; do
    print_kv "💾  " "Data (sata${n})" "$(basename "${DISK_BYID[$disk]}")"
    n=$((n + 1))
  done
  if ((USE_VIRTUAL == 1)); then print_kv "💾  " "Data (sata${n})" "${DATA_SIZE} GiB on ${DATA_STORAGE}"; fi
  n=0
  for addr in "${PASS_PCI[@]}"; do
    print_kv "🔌  " "Controller (hostpci${n})" "$addr"
    n=$((n + 1))
  done
}

confirm_settings() {
  local text
  header_info
  print_summary
  text="Create VM ${VMID} (${HN}) with these settings?\n\n"
  text+="q35, ${BIOS_TYPE}, ${CPU_MODEL}, ${CORE_COUNT} cores, ${RAM_SIZE} MiB\n"
  text+="${NIC_MODEL} on ${BRG}, VLAN ${VLAN:-none}\nLoader on ${STORAGE}\n"
  if ((USE_VIRTUAL == 1)); then text+="Virtual disk: ${DATA_SIZE} GiB on ${DATA_STORAGE}\n"; fi
  if ((${#PASS_DISKS[@]} > 0)); then text+="Physical disks: ${PASS_DISKS[*]}\n"; fi
  if ((${#PASS_PCI[@]} > 0)); then text+="Controllers: ${PASS_PCI[*]}\n"; fi
  dialog yesno "SUMMARY (${MODE^^})" "$text" 18 72 --yes-button Create --no-button Do-Over
}

# ------------------------------------------------------------------------------
# 2. Arc loader download
# ------------------------------------------------------------------------------
# Đặt ARC_URL, ARC_NAME, ARC_SHA, ARC_SIZE (byte, 0 nếu không rõ), LOADER_VERSION
resolve_arc_release() {
  local json="${TEMP_DIR}/release.json" headers="${TEMP_DIR}/headers" code reset final sums
  ARC_URL="" ARC_NAME="" ARC_SHA="" ARC_SIZE=0
  code="$(curl -sSL --retry 3 --max-time 60 -H 'Accept: application/vnd.github+json' \
    -D "$headers" -o "$json" -w '%{http_code}' \
    "https://api.github.com/repos/${ARC_REPO}/releases/latest")" || code="000"

  if [[ "$code" == "200" ]] && jq -e '.tag_name' "$json" >/dev/null 2>&1; then
    LOADER_VERSION="$(jq -r '.tag_name' "$json")"
    # Arc phát hành arc-<version>.img.zip (bên trong là arc.img); vẫn nhận .img và .img.gz
    # phòng khi đổi cách đóng gói. Tên ngắn nhất được ưu tiên để bỏ qua biến thể như -evo.
    IFS=$'\t' read -r ARC_NAME ARC_URL ARC_SHA ARC_SIZE < <(jq -r '
      [.assets[] | select(.name | test("^arc(-[0-9A-Za-z.-]+)?\\.img(\\.zip|\\.gz)?$"))]
      | sort_by(.name | length) | (.[0] // empty)
      | [.name, .browser_download_url, ((.digest // "none") | ltrimstr("sha256:")), .size] | @tsv' "$json") || true
    sums="$(jq -r '[.assets[] | select(.name == "SHA256SUMS") | .browser_download_url][0] // empty' "$json")"
    [[ -n "$ARC_URL" ]] || die "Release ${LOADER_VERSION} has no arc .img asset."
  else
    if [[ "$code" == "403" || "$code" == "429" ]]; then
      reset="$(awk 'tolower($1) == "x-ratelimit-reset:" {print $2}' "$headers" | tr -dc '0-9')"
      msg_warn "GitHub API rate limit reached${reset:+ (resets at $(date -d "@${reset}" '+%H:%M'))}. Using the release page instead."
    else
      msg_warn "GitHub API answered HTTP ${code}. Using the release page instead."
    fi
    # Dự phòng không cần API: /releases/latest chuyển hướng tới /releases/tag/<version>
    final="$(curl -fsSLI --retry 3 --max-time 60 -o /dev/null -w '%{url_effective}' "https://github.com/${ARC_REPO}/releases/latest")" ||
      die "Cannot read the latest Arc release from GitHub. Try again later."
    LOADER_VERSION="${final##*/}"
    [[ "$LOADER_VERSION" =~ ^[0-9][0-9A-Za-z.-]*$ ]] || die "Cannot read the Arc version from ${final}"
    ARC_NAME="arc-${LOADER_VERSION}.img.zip"
    ARC_URL="https://github.com/${ARC_REPO}/releases/download/${LOADER_VERSION}/${ARC_NAME}"
    sums="https://github.com/${ARC_REPO}/releases/download/${LOADER_VERSION}/SHA256SUMS"
  fi

  if [[ ! "$ARC_SHA" =~ ^[0-9a-f]{64}$ && -n "$sums" ]]; then
    ARC_SHA="$(curl -fsSL --retry 3 --max-time 60 "$sums" | awk -v n="$ARC_NAME" '$2 == n || $2 == "*" n {print tolower($1); exit}')" || ARC_SHA=""
  fi
  # Giống script Docker chính thức của Arc: không có SHA-256 thì không cài
  [[ "$ARC_SHA" =~ ^[0-9a-f]{64}$ ]] || die "Release ${LOADER_VERSION} has no SHA-256 for ${ARC_NAME}; not installing it."
}

download_arc() {
  local avail need inner archive magic
  # /var/tmp chứ không phải /tmp: ảnh giải nén 3,7 GB, còn /tmp có thể là tmpfs trong RAM
  TEMP_DIR="$(mktemp -d -p /var/tmp xpenology-vm.XXXXXXXX)"

  msg_info "Looking up the latest Arc release"
  resolve_arc_release
  msg_ok "Found Arc ${BL}${LOADER_VERSION}${GN} (${ARC_NAME})"

  need=$((LOADER_NEED_KIB + (ARC_SIZE > 0 ? ARC_SIZE / 1024 : 1572864)))
  avail="$(df -Pk "$TEMP_DIR" | awk 'NR == 2 {print $4}')"
  ((avail >= need)) || die "Need $((need / 1048576 + 1)) GiB free in /var/tmp, only $((avail / 1048576)) GiB available."

  archive="${TEMP_DIR}/${ARC_NAME}"
  msg_warn "Downloading ${ARC_NAME}"
  curl -fL --proto '=https' --retry 5 --retry-delay 5 -C - --progress-bar -o "$archive" "$ARC_URL" ||
    die "Download of ${ARC_URL} failed."
  msg_info "Verifying SHA-256"
  echo "${ARC_SHA}  ${archive}" | sha256sum -c --status || die "SHA-256 of ${ARC_NAME} does not match the release."
  msg_ok "Downloaded and verified ${ARC_NAME}"

  IMG_FILE="${TEMP_DIR}/arc.img"
  msg_info "Extracting arc.img"
  # shellcheck disable=SC2216 # cp đọc /dev/stdin để ghi file dạng sparse
  case "$ARC_NAME" in
  *.zip)
    inner="$(unzip -Z1 "$archive" | awk '/\.img$/ && !seen {print; seen = 1} END {exit !seen}')" || die "No .img file inside ${ARC_NAME}."
    unzip -p "$archive" "$inner" | cp --sparse=always /dev/stdin "$IMG_FILE"
    rm -f -- "$archive"
    ;;
  *.gz)
    gzip -dc "$archive" | cp --sparse=always /dev/stdin "$IMG_FILE"
    rm -f -- "$archive"
    ;;
  *) mv -f -- "$archive" "$IMG_FILE" ;;
  esac
  # Kiểm tra chữ ký boot 55AA ở cuối sector đầu tiên: đúng là ảnh đĩa khởi động được
  magic="$(od -An -tx1 -j510 -N2 "$IMG_FILE" | tr -d ' \n')"
  [[ "$magic" == "55aa" ]] || die "The extracted file is not a bootable disk image."
  # Đẩy dữ liệu xuống đĩa trước khi import, tránh lỗi "got timeout" khi tạo zvol trên cùng pool ZFS
  sync -f "$IMG_FILE" || true
  msg_ok "Extracted arc.img"
}

# ------------------------------------------------------------------------------
# 4. VM creation
# ------------------------------------------------------------------------------
create_vm() {
  local net disk serial addr n=1 i=0 desc

  # ID có thể đã bị chiếm trong lúc tải
  if ! vmid_is_free "$VMID"; then
    [[ "$MODE" == "default" ]] || die "VM ID ${VMID} was taken in the meantime. Run the script again."
    VMID="$(next_vmid)"
    msg_warn "The VM ID was taken in the meantime; using ${VMID}"
  fi

  net="${NIC_MODEL},bridge=${BRG},macaddr=${MAC}"
  if [[ -n "$VLAN" ]]; then net+=",tag=${VLAN}"; fi
  desc="<h2>${APP}</h2><p>Arc loader ${LOADER_VERSION}<br>Loader setup: http://&lt;VM-IP&gt;:7080<br>DSM: http://&lt;VM-IP&gt;:5000</p>"

  msg_info "Creating VM ${VMID}"
  VM_CREATING=1
  qm create "$VMID" --name "$HN" --description "$desc" --tags xpenology \
    --machine q35 --bios "$BIOS_TYPE" --ostype l26 --smbios1 "uuid=${RUN_UUID}" \
    --cpu "$CPU_MODEL" --cores "$CORE_COUNT" --memory "$RAM_SIZE" \
    --scsihw virtio-scsi-single --net0 "$net" --agent enabled=1 --tablet 0 --onboot 1 >/dev/null
  if [[ "$BIOS_TYPE" == "ovmf" ]]; then
    # pre-enrolled-keys=0: tắt Secure Boot, vì file boot của Arc không được ký
    qm set "$VMID" --efidisk0 "${STORAGE}:1,efitype=4m,pre-enrolled-keys=0$(storage_format_opt "$STORAGE")" >/dev/null
  fi
  msg_ok "Created VM ${BL}${VMID}${GN} (${HN})"

  msg_info "Importing the Arc loader to ${STORAGE} (sata0)"
  # STORAGE:0,import-from=<file> tạo đĩa mới từ ảnh và gắn luôn, không phải đoán tên volume
  qm set "$VMID" --sata0 "${STORAGE}:0,import-from=${IMG_FILE},serial=XPE${VMID}L0$(storage_format_opt "$STORAGE")" >/dev/null
  qm set "$VMID" --boot "order=sata0" >/dev/null
  msg_ok "Imported the Arc loader as sata0 (boot disk)"

  for disk in "${PASS_DISKS[@]}"; do
    msg_info "Attaching ${disk} as sata${n}"
    # Kiểm tra lại ngay trước khi gắn: trạng thái ổ có thể đã đổi trong lúc tải
    if [[ "$(readlink -f "${DISK_BYID[$disk]}")" != "/dev/${disk}" || -n "$(disk_busy_reason "$disk")" ]]; then
      die "Disk ${disk} changed or is now in use by the host."
    fi
    # Mỗi ổ cần serial riêng (tài liệu Arc). backup=0: không đưa cả ổ vật lý vào vzdump
    serial="${DISK_SERIAL[$disk]:-XPE${VMID}D${n}}"
    qm set "$VMID" "--sata${n}" "${DISK_BYID[$disk]},serial=${serial},backup=0" >/dev/null
    msg_ok "Attached $(basename "${DISK_BYID[$disk]}") as sata${n}"
    n=$((n + 1))
  done

  if ((USE_VIRTUAL == 1)); then
    msg_info "Creating a ${DATA_SIZE} GiB data disk on ${DATA_STORAGE} (sata${n})"
    qm set "$VMID" "--sata${n}" \
      "${DATA_STORAGE}:${DATA_SIZE},serial=XPE${VMID}D${n}$(storage_ssd_opt "$DATA_STORAGE")$(storage_format_opt "$DATA_STORAGE")" >/dev/null
    msg_ok "Created the data disk as sata${n}"
  fi

  for addr in "${PASS_PCI[@]}"; do
    msg_info "Attaching controller ${addr} as hostpci${i}"
    qm set "$VMID" "--hostpci${i}" "${addr},pcie=1" >/dev/null # pcie=1 cần machine q35
    msg_ok "Attached controller ${addr} as hostpci${i}"
    i=$((i + 1))
  done
  VM_DONE=1
}

# ------------------------------------------------------------------------------
# 6. Finish
# ------------------------------------------------------------------------------
finish() {
  local started=0
  if dialog yesno "START VIRTUAL MACHINE" "VM ${VMID} (${HN}) is ready.\n\nStart it now?" 10 58; then
    msg_info "Starting VM ${VMID}"
    # Khởi động lỗi thì vẫn giữ VM để người dùng xem và sửa cấu hình
    if qm start "$VMID" >/dev/null; then
      started=1
      msg_ok "Started VM ${VMID}"
    else
      msg_error "VM ${VMID} did not start. It was kept; check the message above."
    fi
  fi

  echo
  print_summary
  printf '\n%s%sNext steps%s\n' "$TAB" "$BOLD" "$CL"
  if ((started == 0)); then printf '%s0. Start the VM: %sqm start %s%s\n' "$TAB" "$BL" "$VMID" "$CL"; fi
  cat <<EOF
  1. Open the console of VM ${VMID} in Proxmox. Arc shows its address there.
  2. Browse to ${BL}http://<VM-IP>:7080${CL} (login: root / arc) and follow
     Model > Extras > Network > Build. Pick DSM 7.2 as the version.
  3. Under Extras, select the "vmtools" addon (QEMU guest agent) and "acpid",
     otherwise Shutdown/Reboot from Proxmox may not work.
  4. Build the loader, then start DSM.
  5. Find DSM with ${BL}http://find.synology.com${CL} or Synology Assistant,
     or open ${BL}http://<VM-IP>:5000${CL}, and install DSM.
EOF
  if ((USE_VIRTUAL + USE_DISKS + USE_HBA == 0)); then
    msg_warn "Add a data disk (sata1) before installing DSM."
  fi
  echo
  msg_ok "Completed successfully!"
}

# ------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------
main() {
  header_info
  check_root
  pve_check
  arch_check
  kvm_check
  terminal_check
  ensure_tools
  network_check
  dialog yesno "${APP} VM" "This will create a new ${APP} VM with the latest Arc loader.\n\nArc and DSM are independent of each other. DSM is copyright of Synology Inc. and Arc is for educational, non-commercial use.\n\nProceed?" 14 66 || exit_script

  while true; do
    choose_settings
    choose_data_disks
    if confirm_settings; then break; fi
  done

  header_info
  print_summary
  echo
  download_arc
  create_vm
  finish
}

main
