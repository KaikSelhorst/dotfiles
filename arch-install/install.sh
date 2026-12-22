#!/usr/bin/env bash
# =============================================================================
# Minimal installer: Arch Linux + niri (Wayland)
# Target: Ryzen 7 5700G + RX 9070 XT (RDNA4), UEFI, NVMe
# Usage and variables: see usage() below, or run with --help.
#
# Layout: configuration, helpers, one function per install step, main() at the
# end. Nothing runs until the last line, so a truncated file never executes.
# This script only installs Arch (disk, packages, boot, user, services). Every config file
# (system and user) lives in the dotfiles repo one level up and is applied by its setup.sh,
# which this script runs on the new system (apply_dotfiles).
# =============================================================================
set -Eeuo pipefail

# ---------------------------------------------------------------- configuration
DISK="${DISK:-}"                 # empty = pick from a list; or e.g. /dev/nvme0n1, /dev/disk/by-id/...
INSTALL_USER="${INSTALL_USER:-}"          # empty = ask
INSTALL_HOSTNAME="${INSTALL_HOSTNAME:-}"  # empty = ask
USER_PASSWORD="${USER_PASSWORD:-}"        # empty = ask
DEFAULT_USER="kaik"                       # suggestion shown in the prompt
DEFAULT_HOSTNAME="arch"                   # suggestion shown in the prompt
# GIT_NAME / GIT_EMAIL: unset = ask; set (even empty) = use as-is
TIMEZONE="America/Porto_Velho"
LOCALE="en_US.UTF-8"
KEYMAP="us"
ESP_SIZE="1G"
# btrfs: subvolume -> mount point. @ (/) is what root snapshots cover; logs, the package cache
# and the snapshots themselves live outside it, so restoring / never rewinds them.
# discard=async: btrfs TRIMs freed blocks in batches as it goes (no weekly fstrim.timer needed)
BTRFS_OPTS="noatime,compress=zstd:1,discard=async"
# @flatpak, @docker, @containerd: Flatpak updates and container images would otherwise pile up
# inside every root snapshot (and a rollback would rewind them). Docker 29 keeps images in
# containerd's store, hence both.
SUBVOLS=("@home:/home" "@log:/var/log" "@pkg:/var/cache/pacman/pkg" "@flatpak:/var/lib/flatpak"
         "@docker:/var/lib/docker" "@containerd:/var/lib/containerd" "@snapshots:/.snapshots")
SSH_PUBKEY="${SSH_PUBKEY:-}"

PACKAGES=(
  # base
  base linux amd-ucode sudo nano
  # pager and manual pages (base has neither; git, journalctl, bat and man use less)
  less man-db man-pages
  # archives: .zip (unzip/zip) and everything else (7z: .7z, .rar, .iso, ...); tar is in base
  unzip zip 7zip
  # firmware for the target hardware only (the linux-firmware meta-package pulls ~420 MiB):
  # amd = CPU/platform, amdgpu = RX 9070 XT, realtek = B550 onboard network
  linux-firmware-amd linux-firmware-amdgpu linux-firmware-realtek
  # network
  networkmanager
  # graphics (RDNA4: recent mesa; amdgpu goes into the initramfs)
  mesa vulkan-radeon
  # Wayland session
  # (the gnome portal already pulls xdg-desktop-portal-gtk as a dependency)
  niri xwayland-satellite xdg-desktop-portal-gnome polkit
  # screen lock and idle lock
  swaylock swayidle
  # audio (pipewire-jack: JACK clients go through PipeWire; otherwise ffmpeg pulls jack2,
  # a separate server that would sit unused)
  pipewire pipewire-pulse pipewire-alsa pipewire-jack wireplumber rtkit
  # terminal, launcher and fallback font (foot/fuzzel do not render without a font; the main
  # font, Maple Mono NF, comes from GitHub, see install_font)
  foot fuzzel ttf-dejavu
  # color emoji (Discord uses its own; everything else: browser, notifications, terminal)
  noto-fonts-emoji
  # Chinese/Japanese/Korean text (Discord, web pages): without it those characters are boxes
  noto-fonts-cjk
  # memory
  zram-generator
  # btrfs tools; snapper + snap-pac: a root snapshot before and after every pacman transaction
  btrfs-progs snapper snap-pac
  # bootloader: GRUB reads btrfs, so the kernel is part of every snapshot; grub-btrfs lists the
  # snapshots in the boot menu (inotify-tools: grub-btrfsd refreshes it on each new snapshot)
  grub efibootmgr grub-btrfs inotify-tools
  # maintenance (paccache.timer caps the pacman cache)
  pacman-contrib
  # development: git + toolchain for makepkg/AUR (gcc, make, fakeroot, ...)
  git base-devel
  # shell: fish + fuzzy finder, smart cd, modern ls/cat
  fish fzf zoxide eza bat
  # runtime version manager (node, python, go, ... per project or global)
  mise
  # containers: Docker Engine + compose and buildx plugins (docker.socket: the daemon starts on
  # the first docker command; the user is in the docker group)
  docker docker-compose docker-buildx
  # dconf holds the system-wide dark theme default; gnome-themes-extra ships Adwaita-dark for
  # GTK 3 (also what Qt's gtk3 platform theme, i.e. Ladybird, follows). No bar: the status panel
  # (Mod+Space) is eww, from the AUR (install_aur_apps)
  dconf gnome-themes-extra
  # keeps the Brazilian mirrorlist fresh (reflector.timer, weekly)
  reflector
  # Ladybird (AUR, Qt 6): native Wayland for Qt + media codecs for video/audio
  qt6-wayland ffmpeg
  # desktop plumbing: notifications (D-Bus activated), clipboard from the terminal (wl-copy /
  # wl-paste) and its history (cliphist: `clipboard`, Mod+Alt+V); the polkit agent
  # (admin password prompts in fuzzel) is native, built by setup.sh from the dotfiles' src/
  mako wl-clipboard cliphist
  # keyring (Secret Service: apps keep logins/tokens encrypted, unlocked by the login password)
  # + SSH agent (gcr-ssh-agent); wallpaper (niri draws no background)
  gnome-keyring swaybg
  # audio mixer (panel's mixer button): output device, per-app volume, mic
  wiremix
  # code editor (GPU-drawn: Vulkan through vulkan-radeon); updates come from pacman
  zed
  # notify-send: scripts and terminal apps send desktop notifications through it
  libnotify
  # sandboxed apps from Flathub (Discord comes from there, see install_flatpaks); arch-audit lists
  # installed packages with known CVEs (sys-updates: panel + notification)
  flatpak arch-audit
)

# ladybird-bin repackages the official Ladybird .deb; makepkg checks its signature
# against this key (also pinned in the PKGBUILD)
LADYBIRD_KEY=4F3D5DFE64EBD9BB35D58FBDCF9EF7324C4B27AE

# System-wide font: Maple Mono NF (Maple Mono + Nerd Font icons, OFL-1.1) straight from the
# upstream GitHub release (subframe7536/maple-font), pinned. To update: new version + the
# MapleMono-NF.zip sha256 (GitHub shows it next to the download).
FONT="Maple Mono NF"
MAPLE_VERSION=7.9
MAPLE_SHA256=59098b87c895d871635d37680e88000ae2b2b25b55428195b228ec589e35fb89
# Mouse cursor: apple_cursor (ful1e5, GPL-3.0), an open recreation of the macOS cursor, from its
# GitHub release, pinned. Theme "macOS" (black arrow, white outline). To update: version + sha256.
CURSOR_THEME=macOS
APPLE_CURSOR_VERSION=2.0.1
APPLE_CURSOR_SHA256=9c6e5e13b068ce51a9e90a9abd6ce232ec7d25d4ceb05aa8ac76efbb99c76762
LOG=/root/install.log
DOTFILES="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# ---------------------------------------------------------------- helpers
usage() {
  cat <<'EOF'
Usage, from the official Arch ISO (live environment), as root, from a copy of the dotfiles
repo (install.sh applies ../setup.sh, ../system and ../home):
  bash dotfiles/arch-install/install.sh                      (asks which disk)
  DISK=/dev/nvme0n1 bash dotfiles/arch-install/install.sh    (no question)

Variables (can come from the environment):
  DISK              target disk. IT WILL BE COMPLETELY ERASED. Empty = choose from a list.
  INSTALL_USER      username         (asked if empty; suggestion: kaik)
  INSTALL_HOSTNAME  machine name     (asked if empty; suggestion: arch)
  USER_PASSWORD     user password    (asked if empty)
  GIT_NAME          git user.name    (asked if unset; empty = skip)
  GIT_EMAIL         git user.email   (asked if unset; empty = skip)
  SSH_PUBKEY        optional: installs openssh and authorizes this key

Flags:
  --test   VM test mode: skips the confirmation (only accepted inside a
           virtual machine) and adds a serial console to the kernel.
EOF
}

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die()  { printf '\n\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }
trap 'rc=$?; echo "FAILED (code $rc) at line $LINENO: $BASH_COMMAND" >&2' ERR

# Partition N of the disk: nvme0n1 -> nvme0n1p1, sda -> sda1
part() { if [[ $DISK_DEV =~ [0-9]$ ]]; then echo "${DISK_DEV}p$1"; else echo "${DISK_DEV}$1"; fi; }

chroot_run() { arch-chroot /mnt /bin/bash -euo pipefail -c "$1"; }

# sed -i that fails loudly when it changes nothing: edits on upstream default files
# (niri config, pacman.conf, locale.gen) must never be skipped silently.
patch_file() {
  local file=$1 before; shift
  before=$(md5sum < "$file")
  sed -i "$@" "$file"
  [[ $(md5sum < "$file") != "$before" ]] || die "edit did not apply to $file: $*"
}

# Fails when a file lacks a pattern (same reason as patch_file)
require() { grep -q -- "$2" "$1" || die "$1: expected '$2' (upstream default changed?)"; }

# Files under the home are written as root; hand them back to the user
chown_home() { chroot_run "chown -R $INSTALL_USER:$INSTALL_USER /home/$INSTALL_USER"; }

parse_args() {
  TEST_MODE=0
  local arg
  for arg in "$@"; do
    case "$arg" in
      --test) TEST_MODE=1 ;;
      -h|--help) usage; exit 0 ;;
      *) echo "unknown argument: $arg" >&2; usage >&2; exit 2 ;;
    esac
  done
}

# ---------------------------------------------------------------- install steps

# The disk the live ISO booted from (USB stick); empty when it is a CD or not found
live_disk() {
  local src
  src="$(findmnt -no SOURCE /run/archiso/bootmnt 2>/dev/null || true)"
  if [[ -n $src ]]; then lsblk -no PKNAME "$src" 2>/dev/null | head -n 1; fi
}

# Numbered list of the disks that can be erased (no live USB stick, zram, loop or CD); the number
# typed sets DISK. Size, model, bus and current partitions make the right one easy to spot.
choose_disk() {
  local live names=() name i ans parts
  live=$(live_disk)
  while read -r name; do
    [[ $name == /dev/zram* || $(basename "$name") == "$live" ]] && continue
    names+=("$name")
  done < <(lsblk -dnpo NAME,TYPE | awk '$2 == "disk" { print $1 }')
  (( ${#names[@]} )) || die "no disk to install to (the live USB stick is never listed)"

  echo
  echo "Disks (the live USB stick is not listed):"
  for i in "${!names[@]}"; do
    parts=$(lsblk -nro FSTYPE,LABEL "${names[i]}" | awk 'NR > 1 && $1 != "" { printf "%s%s ", $1, ($2 != "" ? ":" $2 : "") }')
    printf '  %d) %-14s %7s  %-24s %-5s %s\n' $((i + 1)) "${names[i]}" \
      "$(lsblk -dno SIZE "${names[i]}" | tr -d ' ')" "$(lsblk -dno MODEL "${names[i]}" | sed 's/ *$//')" \
      "$(lsblk -dno TRAN "${names[i]}")" "${parts:-(empty)}"
  done
  local range=1
  if (( ${#names[@]} > 1 )); then range="1-${#names[@]}"; fi
  while :; do
    read -rp "Disk to ERASE [$range]: " ans </dev/tty || die "no terminal to ask for the disk: set DISK"
    [[ $ans =~ ^[0-9]+$ ]] && (( ans >= 1 && ans <= ${#names[@]} )) && break
    echo "type a number from the list."
  done
  DISK=${names[ans - 1]}
}

# Refuses to run anywhere but the live ISO, in UEFI, on a whole disk that is not the USB stick
preflight_checks() {
  log "Checks"
  [[ $EUID -eq 0 ]] || die "run as root"
  [[ -d /run/archiso ]] || die "this script only runs from the Arch live ISO"
  [[ -d /sys/firmware/efi/efivars ]] || die "not booted in UEFI mode"
  [[ -x $DOTFILES/setup.sh && -d $DOTFILES/system && -d $DOTFILES/home ]] \
    || die "dotfiles not found at $DOTFILES: run install.sh from a copy of the whole repo"
  if [[ -z $DISK ]]; then choose_disk; fi
  DISK_DEV="$(readlink -f "$DISK")"
  [[ -b $DISK_DEV ]] || die "$DISK is not a block device"
  [[ $(lsblk -dno TYPE "$DISK_DEV") == disk ]] || die "$DISK_DEV is not a whole disk"

  # Never erase the live ISO's own USB stick (DISK given by hand can still point at it)
  local virt
  [[ $(live_disk) != "$(basename "$DISK_DEV")" ]] || die "$DISK_DEV is the live ISO disk"

  if (( TEST_MODE )); then
    virt="$(systemd-detect-virt --vm || true)"
    [[ $virt != none && -n $virt ]] || die "--test is only allowed inside a VM"
    echo "test mode (VM: $virt)"
  fi

  curl -fsS --max-time 15 -o /dev/null https://archlinux.org || die "no internet connection"
  timedatectl set-ntp true
}

# Values passed through the environment are used as-is (still validated); the rest is asked.
ask_settings() {
  USER_RE='^[a-z_][a-z0-9_-]{0,31}$'
  # also rejects names already taken by a system user/group (http, audio, users...): useradd
  # would fail only after the disk is wiped. The live ISO carries the same base accounts.
  user_ok() { [[ $1 =~ $USER_RE && $1 != root ]] && ! getent passwd "$1" >/dev/null && ! getent group "$1" >/dev/null; }
  HOST_RE='^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$'

  if [[ -z $INSTALL_USER ]]; then
    while :; do
      read -rp "Username [$DEFAULT_USER]: " INSTALL_USER </dev/tty
      INSTALL_USER=${INSTALL_USER:-$DEFAULT_USER}
      user_ok "$INSTALL_USER" && break
      echo "invalid: lowercase letters, digits, '-' and '_', starting with a letter or '_' (max 32),"
      echo "         and not an existing system user or group (root, http, audio, users...)."
    done
  fi
  user_ok "$INSTALL_USER" || die "invalid INSTALL_USER (bad format or an existing system user/group): $INSTALL_USER"

  if [[ -z $INSTALL_HOSTNAME ]]; then
    while :; do
      read -rp "Hostname [$DEFAULT_HOSTNAME]: " INSTALL_HOSTNAME </dev/tty
      INSTALL_HOSTNAME=${INSTALL_HOSTNAME:-$DEFAULT_HOSTNAME}
      [[ $INSTALL_HOSTNAME =~ $HOST_RE ]] && break
      echo "invalid: lowercase letters, digits and '-', not starting/ending with '-' (max 63)."
    done
  fi
  [[ $INSTALL_HOSTNAME =~ $HOST_RE ]] || die "invalid INSTALL_HOSTNAME: $INSTALL_HOSTNAME"

  if [[ -z $USER_PASSWORD ]]; then
    local p1 p2
    while :; do
      read -rsp "Password for $INSTALL_USER: " p1 </dev/tty; echo
      read -rsp "Repeat the password: " p2 </dev/tty; echo
      [[ -n $p1 && $p1 == "$p2" ]] && { USER_PASSWORD=$p1; break; }
      echo "passwords empty or different, try again."
    done
    unset p1 p2
  fi

  EMAIL_RE='^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'
  if [[ -z ${GIT_NAME+x} ]]; then
    read -rp "Git name, e.g. Jane Doe (Enter to skip): " GIT_NAME </dev/tty
  fi
  if [[ -z ${GIT_EMAIL+x} ]]; then
    while :; do
      read -rp "Git email (Enter to skip): " GIT_EMAIL </dev/tty
      [[ -z $GIT_EMAIL || $GIT_EMAIL =~ $EMAIL_RE ]] && break
      echo "invalid email."
    done
  fi
  [[ -z $GIT_EMAIL || $GIT_EMAIL =~ $EMAIL_RE ]] || die "invalid GIT_EMAIL: $GIT_EMAIL"

  HOME_DIR="/mnt/home/$INSTALL_USER"
}

confirm_erase() {
  echo
  echo "Summary:"
  echo "  disk:      $DISK_DEV"
  echo "  user:      $INSTALL_USER (sudo via wheel; root locked)"
  echo "  hostname:  $INSTALL_HOSTNAME"
  echo "  git:       ${GIT_NAME:-(no name)} <${GIT_EMAIL:-no email}>"
  echo "  locale:    $LOCALE, keyboard $KEYMAP, timezone $TIMEZONE"
  echo
  lsblk -o NAME,SIZE,TYPE,FSTYPE,LABEL,MODEL "$DISK_DEV"
  if (( TEST_MODE )); then
    echo "test mode: skipping confirmation"
  else
    echo
    echo "EVERYTHING on $DISK_DEV will be ERASED."
    local ans
    read -rp "Type ERASE to continue: " ans </dev/tty
    [[ $ans == ERASE ]] || die "cancelled"
  fi
}

# Live ISO side: fast Brazilian mirrors for pacstrap
setup_mirrors() {
  log "Brazilian mirrors (reflector)"
  sed -i 's/^#\?ParallelDownloads.*/ParallelDownloads = 10/' /etc/pacman.conf
  if reflector --country Brazil --protocol https --age 48 --latest 10 --sort rate \
        --save /etc/pacman.d/mirrorlist; then
    # global fallback (CDN) in case the Brazilian mirrors go down
    echo 'Server = https://geo.mirror.pkgbuild.com/$repo/os/$arch' >> /etc/pacman.d/mirrorlist
  else
    echo "reflector failed; keeping the current mirrorlist"
  fi
  grep '^Server' /etc/pacman.d/mirrorlist
  pacman -Sy --noconfirm --needed archlinux-keyring
}

partition_disk() {
  log "Partitioning $DISK_DEV (GPT: ESP ${ESP_SIZE} + btrfs root)"
  umount -R /mnt 2>/dev/null || true
  swapoff -a || true
  wipefs -af "$DISK_DEV"
  sgdisk --zap-all "$DISK_DEV"
  sgdisk -n1:0:+"$ESP_SIZE" -t1:ef00 -c1:EFI \
         -n2:0:0            -t2:8304 -c2:root "$DISK_DEV"
  partprobe "$DISK_DEV" || true
  udevadm settle

  ESP="$(part 1)"; ROOT="$(part 2)"
  for _ in {1..20}; do [[ -b $ESP && -b $ROOT ]] && break; sleep 0.5; done
  [[ -b $ESP && -b $ROOT ]] || die "partitions $ESP / $ROOT did not show up"
  # Leftovers from old systems (Windows NTFS/BitLocker) inside the new partitions
  wipefs -af "$ESP" "$ROOT"
  mkfs.fat -F32 -n EFI "$ESP"
  mkfs.btrfs -f -L root "$ROOT"

  local entry
  # -t always: without it mount probes ext2/ext3/ext4 first when blkid has not seen the fresh
  # filesystem yet, and the kernel prints "VFS: Can't find ext4 filesystem" on the console
  mount -t btrfs "$ROOT" /mnt
  btrfs subvolume create /mnt/@
  for entry in "${SUBVOLS[@]}"; do btrfs subvolume create "/mnt/${entry%%:*}"; done
  umount /mnt
  mount -t btrfs -o "$BTRFS_OPTS,subvol=@" "$ROOT" /mnt
  for entry in "${SUBVOLS[@]}"; do
    mount --mkdir -t btrfs -o "$BTRFS_OPTS,subvol=${entry%%:*}" "$ROOT" "/mnt${entry#*:}"
  done
  # ESP at /efi: GRUB and its config live there; kernels stay in /boot, inside @ and its snapshots
  mount --mkdir -t vfat -o noatime,fmask=0077,dmask=0077 "$ESP" /mnt/efi
}

# Written BEFORE pacstrap: the linux package hook builds the initramfs only once,
# already with amdgpu and no fallback image.
preconfigure_initramfs() {
  log "Pre-configuring initramfs"
  mkdir -p /mnt/etc
  echo "KEYMAP=$KEYMAP" > /mnt/etc/vconsole.conf
  # amdgpu in the initramfs, busybox hooks for grub-btrfs' overlay, default image only: the same
  # files setup.sh installs later, needed here already
  install -Dm644 -t /mnt/etc/mkinitcpio.conf.d "$DOTFILES"/system/etc/mkinitcpio.conf.d/*.conf
  install -Dm644 "$DOTFILES/system/etc/mkinitcpio.d/linux.preset" /mnt/etc/mkinitcpio.d/linux.preset
}

install_packages() {
  log "Installing packages"
  local pkgs=("${PACKAGES[@]}")
  if [[ -n $SSH_PUBKEY ]]; then pkgs+=(openssh); fi
  pacstrap -K /mnt "${pkgs[@]}"
  [[ -f /mnt/boot/initramfs-linux.img ]] || chroot_run "mkinitcpio -P"

  genfstab -U /mnt >> /mnt/etc/fstab
  # mount btrfs subvolumes by name only: after a rollback (rollback-root) @ is a new subvolume
  # with a new id, and a pinned subvolid= would point at the old one
  sed -i 's/,subvolid=[0-9]*//' /mnt/etc/fstab
  cat /mnt/etc/fstab
}

# Downloaded on the live side and checked against the pinned sha256. Not fatal: without it
# fontconfig falls back to DejaVu and the warning says what to do.
install_font() {
  log "Font: $FONT $MAPLE_VERSION (GitHub release)"
  local tmp
  local url="https://github.com/subframe7536/maple-font/releases/download/v$MAPLE_VERSION/MapleMono-NF.zip"
  tmp=$(mktemp -d)
  if curl -fsSL --retry 3 -o "$tmp/MapleMono-NF.zip" "$url" \
      && echo "$MAPLE_SHA256  $tmp/MapleMono-NF.zip" | sha256sum -c --quiet; then
    mkdir "$tmp/x"
    bsdtar -xf "$tmp/MapleMono-NF.zip" -C "$tmp/x"
    install -Dm644 -t /mnt/usr/share/fonts/MapleMono "$tmp/x"/*.ttf
    install -Dm644 -t /mnt/usr/share/licenses/maple-mono "$tmp/x/LICENSE.txt"
    chroot_run "fc-cache -f"
  else
    echo "WARNING: $FONT download or checksum failed; DejaVu is used instead. Fix: download $url,"
    echo "         check it against MAPLE_SHA256 and copy its *.ttf to /usr/share/fonts/MapleMono"
  fi
  rm -rf "$tmp"
}

# Cursor theme into /usr/share/icons/macOS (niri, GTK and the X11 fallback select it: see the
# dotfiles' niri config, dconf and ~/.local/share/icons/default). Adwaita stays if it fails.
install_cursor() {
  log "Cursor: $CURSOR_THEME (apple_cursor $APPLE_CURSOR_VERSION, GitHub release)"
  local tmp
  local url="https://github.com/ful1e5/apple_cursor/releases/download/v$APPLE_CURSOR_VERSION/macOS.tar.xz"
  tmp=$(mktemp -d)
  if curl -fsSL --retry 3 -o "$tmp/macOS.tar.xz" "$url" \
      && echo "$APPLE_CURSOR_SHA256  $tmp/macOS.tar.xz" | sha256sum -c --quiet; then
    mkdir "$tmp/x"
    bsdtar -xf "$tmp/macOS.tar.xz" -C "$tmp/x"
    rm -rf "/mnt/usr/share/icons/$CURSOR_THEME"
    mkdir -p /mnt/usr/share/icons
    cp -a "$tmp/x/$CURSOR_THEME" "/mnt/usr/share/icons/$CURSOR_THEME"
    chown -R root:root "/mnt/usr/share/icons/$CURSOR_THEME"
    install -Dm644 -t /mnt/usr/share/licenses/apple-cursor "$tmp/x/LICENSE"
  else
    echo "WARNING: cursor download or checksum failed; Adwaita is used instead. Fix: download $url,"
    echo "         check it against APPLE_CURSOR_SHA256 and copy its macOS folder to /usr/share/icons"
  fi
  rm -rf "$tmp"
}

configure_system() {
  log "Configuring the system"
  patch_file /mnt/etc/pacman.conf -e 's/^#\?ParallelDownloads.*/ParallelDownloads = 10/' -e 's/^#Color/Color/'
  require /mnt/etc/pacman.conf '^Color'
  require /mnt/etc/pacman.conf '^ParallelDownloads = 10'

  ln -sf "/usr/share/zoneinfo/$TIMEZONE" /mnt/etc/localtime
  chroot_run "hwclock --systohc"

  patch_file /mnt/etc/locale.gen -e "s/^#\($LOCALE UTF-8\)/\1/"
  chroot_run "locale-gen"
  echo "LANG=$LOCALE" > /mnt/etc/locale.conf

  echo "$INSTALL_HOSTNAME" > /mnt/etc/hostname
  printf '127.0.0.1 localhost\n::1       localhost\n127.0.1.1 %s.localdomain %s\n' \
    "$INSTALL_HOSTNAME" "$INSTALL_HOSTNAME" > /mnt/etc/hosts
}

configure_security() {
  log "Hardening"
  # ksu (Kerberos su, comes with krb5 as a curl dependency) is never used: setuid dropped now and,
  # through the ksu-nosuid pacman hook (dotfiles), on every upgrade
  if [[ -e /mnt/usr/bin/ksu ]]; then chmod u-s /mnt/usr/bin/ksu; fi
}

# gnome-keyring unlocked by the tty login (no display manager): the PAM module gets the password
# at login and unlocks (or creates) the "login" keyring; passwd keeps its password in step.
configure_keyring() {
  log "Keyring unlock at login (PAM)"
  patch_file /mnt/etc/pam.d/login \
    -e '/^auth[[:space:]]\+include[[:space:]]\+system-local-login/a auth       optional     pam_gnome_keyring.so' \
    -e '/^session[[:space:]]\+include[[:space:]]\+system-local-login/a session    optional     pam_gnome_keyring.so auto_start'
  require /mnt/etc/pam.d/login '^auth .*pam_gnome_keyring.so$'
  require /mnt/etc/pam.d/login '^session .*pam_gnome_keyring.so auto_start$'
  echo 'password   optional     pam_gnome_keyring.so' >> /mnt/etc/pam.d/passwd
}

configure_boot() {
  log "GRUB"
  local grub_default=/mnt/etc/default/grub cmdline="zswap.enabled=0"
  if (( TEST_MODE )); then cmdline+=" console=tty0 console=ttyS0,115200"; fi
  # GRUB_DEFAULT=saved: grub-reboot (one-shot entry) works; the default stays the first entry.
  # Hidden menu, 1 s: boots straight away; Esc (or F4) during that second shows it (snapshots,
  # recovery).
  # Microcode is already embedded in the initramfs (mkinitcpio "microcode" hook): no second copy.
  patch_file "$grub_default" \
    -e 's|^GRUB_DEFAULT=.*|GRUB_DEFAULT=saved|' \
    -e 's|^GRUB_TIMEOUT=.*|GRUB_TIMEOUT=1|' \
    -e 's|^GRUB_TIMEOUT_STYLE=.*|GRUB_TIMEOUT_STYLE=hidden|' \
    -e "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"amd_pstate=active nowatchdog quiet loglevel=3\"|" \
    -e "s|^GRUB_CMDLINE_LINUX=.*|GRUB_CMDLINE_LINUX=\"$cmdline\"|"
  require "$grub_default" '^GRUB_DEFAULT=saved'
  require "$grub_default" '^GRUB_TIMEOUT_STYLE=hidden'
  require "$grub_default" '^GRUB_CMDLINE_LINUX="zswap'
  echo 'GRUB_EARLY_INITRD_LINUX_STOCK=""' >> "$grub_default"
  # grub-btrfs: GRUB's directory (grub.cfg, grubenv) is on the ESP, not the default /boot/grub
  printf '\n# arch-install: GRUB lives on the ESP\nGRUB_BTRFS_GRUB_DIRNAME="/efi/grub"\nGRUB_BTRFS_BOOT_DIRNAME="/boot"\n' \
    >> /mnt/etc/default/grub-btrfs/config
  # recovery entry, grub-update and its pacman hook: dotfiles (system/)
  # first install only; the menu is generated at the end (configure_snapshots), once the
  # baseline snapshots exist for grub-btrfs to list
  chroot_run "grub-install --target=x86_64-efi --efi-directory=/efi --boot-directory=/efi --bootloader-id=GRUB
              grub-install --target=x86_64-efi --efi-directory=/efi --boot-directory=/efi --removable"
}

create_user() {
  log "User $INSTALL_USER"
  chroot_run "useradd -m -G wheel,docker -s /usr/bin/fish $INSTALL_USER"
  # ~/.cache churns all day (browser, Discord, build caches): its own subvolume keeps it out of
  # the hourly home snapshots
  btrfs subvolume create "/mnt/home/$INSTALL_USER/.cache"
  chroot_run "chown $INSTALL_USER:$INSTALL_USER /home/$INSTALL_USER/.cache && chmod 700 /home/$INSTALL_USER/.cache"
  printf '%s:%s\n' "$INSTALL_USER" "$USER_PASSWORD" | arch-chroot /mnt chpasswd
  chroot_run "passwd -l root"   # root locked; administration via sudo (wheel rule: dotfiles)
}

# Every config file, system and user, from the dotfiles repo (../setup.sh); a copy of the repo
# goes to ~/.dotfiles, to edit and re-apply with `sudo ~/.dotfiles/setup.sh`.
apply_dotfiles() {
  log "Dotfiles ($DOTFILES/setup.sh)"
  bash "$DOTFILES/setup.sh" --root /mnt --user "$INSTALL_USER"
  cp -a "$DOTFILES/." "$HOME_DIR/.dotfiles"

  # git: identity (if given) + sane defaults. Values go through env, never through the shell string.
  arch-chroot /mnt env GC="/home/$INSTALL_USER/.gitconfig" GN="${GIT_NAME:-}" GE="${GIT_EMAIL:-}" \
    bash -euo pipefail -c '
      [[ -n $GN ]] && git config --file "$GC" user.name "$GN"
      [[ -n $GE ]] && git config --file "$GC" user.email "$GE"
      git config --file "$GC" init.defaultBranch main
      git config --file "$GC" pull.rebase false
      true'

  # Only when SSH_PUBKEY is given (VM tests): sshd (key only, hardened by the dotfiles), its key
  # and a firewall opening
  if [[ -n $SSH_PUBKEY ]]; then
    install -d -m 700 "$HOME_DIR/.ssh"
    echo "$SSH_PUBKEY" > "$HOME_DIR/.ssh/authorized_keys"
    chmod 600 "$HOME_DIR/.ssh/authorized_keys"
    echo 'insert rule inet filter input tcp dport ssh accept comment "allow sshd"' > /mnt/etc/nftables.d/50-sshd.nft
    chroot_run "nft -c -f /etc/nftables.conf"
  fi
}

install_aur_apps() {
  # makepkg never runs as root: the build runs as the user, allowed to call ONLY pacman
  # without a password, and only during this step. Not fatal: if the AUR is down the system
  # still works and the warning says what to run later.
  log "AUR: paru + Ladybird + eww (status panel)"
  echo "$INSTALL_USER ALL=(root) NOPASSWD: /usr/bin/pacman" > /mnt/etc/sudoers.d/99-install-aur
  chmod 0440 /mnt/etc/sudoers.d/99-install-aur
  if arch-chroot /mnt sudo -u "$INSTALL_USER" -H env KEY="$LADYBIRD_KEY" bash -euo pipefail -c '
      cd "$(mktemp -d)"
      git clone --depth 1 https://aur.archlinux.org/paru-bin.git
      (cd paru-bin && makepkg -si --noconfirm)
      curl -fsSL https://apt.ladybird.org/ladybird.asc | gpg --batch --import
      gpg --batch --list-keys "$KEY" >/dev/null
      # eww builds from source (Rust, ~3 min); --removemake drops the toolchain afterwards. paru
      # imports the keys of its signed git tag (upstream + GitHub) on its own
      paru -S --noconfirm --skipreview --removemake ladybird-bin eww
      gpgconf --kill all
      rm -rf ~/.cache/paru ~/.cargo "$PWD"'; then
    # default browser: Ladybird
    local desktop m
    desktop=$(arch-chroot /mnt pacman -Qlq ladybird-bin | grep -m1 '/applications/.*\.desktop$' | xargs -r basename)
    if [[ -n $desktop ]]; then
      mkdir -p "$HOME_DIR/.config"
      printf '[Default Applications]\n' > "$HOME_DIR/.config/mimeapps.list"
      for m in text/html x-scheme-handler/http x-scheme-handler/https application/xhtml+xml; do
        echo "$m=$desktop" >> "$HOME_DIR/.config/mimeapps.list"
      done
    fi
  else
    echo "WARNING: AUR step failed; after the first login run: paru -S ladybird-bin eww (or rerun the paru-bin build)"
  fi
  arch-chroot /mnt sudo -u "$INSTALL_USER" gpgconf --kill all 2>/dev/null || true
  rm -f /mnt/etc/sudoers.d/99-install-aur
}

# Claude Code from the official native installer (self-updating, ~/.local/bin/claude).
# Its config lives in ~/.ai/claude (CLAUDE_CONFIG_DIR, set by the dotfiles for fish, bash and the
# niri session) instead of ~/.claude. Login is done on the first `claude` run. Not fatal.
install_claude_code() {
  log "Claude Code (config in ~/.ai/claude)"
  chown_home

  if ! arch-chroot /mnt sudo -u "$INSTALL_USER" -H \
      env CLAUDE_CONFIG_DIR="/home/$INSTALL_USER/.ai/claude" bash -euo pipefail -c '
        curl -fsSL https://claude.ai/install.sh | bash
        # the bootstrap script always downloads into ~/.claude/downloads; drop the empty leftover
        rmdir ~/.claude/downloads ~/.claude 2>/dev/null || true
        test -x ~/.local/bin/claude && ~/.local/bin/claude --version'; then
    echo "WARNING: Claude Code install failed; after the first login run: curl -fsSL https://claude.ai/install.sh | bash"
  fi
}

# Flathub, system-wide; Discord from there (official, verified publisher), sandboxed away from
# the rest of the home. Not fatal: the warning says what to run later.
install_flatpaks() {
  log "Flatpak: Flathub + Discord"
  if ! chroot_run "flatpak remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo
                   flatpak install --system --noninteractive -y flathub com.discordapp.Discord"; then
    echo "WARNING: Flatpak step failed; after the first login run:"
    echo "         flatpak remote-add --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo"
    echo "         flatpak install flathub com.discordapp.Discord"
  fi
  # Discord gets the Wayland socket (its native Wayland flags: dotfiles, home/.var/app/...)
  chroot_run "flatpak override --system --socket=wayland com.discordapp.Discord"
}

# snapper, configured last so the install itself leaves no snapshots behind; one baseline each.
#   root: pre/post pair per pacman transaction (snap-pac), last 10 kept, no timeline
#   home: hourly timeline, 6 hourly + 7 daily kept; the user lists/restores own files without sudo
# The kernel is in /boot, inside @: a rollback (rollback-root, dotfiles) brings it back too.
configure_snapshots() {
  log "Snapshots (snapper)"
  local tpl=/mnt/usr/share/snapper/config-templates/default key
  [[ -f $tpl ]] || die "snapper config template not found: $tpl"
  for key in SUBVOLUME TIMELINE_CREATE NUMBER_LIMIT NUMBER_LIMIT_IMPORTANT ALLOW_USERS SYNC_ACL \
             TIMELINE_LIMIT_HOURLY TIMELINE_LIMIT_DAILY TIMELINE_LIMIT_WEEKLY TIMELINE_LIMIT_MONTHLY \
             TIMELINE_LIMIT_QUARTERLY TIMELINE_LIMIT_YEARLY; do
    require "$tpl" "^$key="
  done
  mkdir -p /mnt/etc/snapper/configs /mnt/etc/conf.d
  sed -e 's|^SUBVOLUME=.*|SUBVOLUME="/"|' -e 's|^TIMELINE_CREATE=.*|TIMELINE_CREATE="no"|' \
      -e 's|^NUMBER_LIMIT=.*|NUMBER_LIMIT="10"|' -e 's|^NUMBER_LIMIT_IMPORTANT=.*|NUMBER_LIMIT_IMPORTANT="5"|' \
      "$tpl" > /mnt/etc/snapper/configs/root
  sed -e 's|^SUBVOLUME=.*|SUBVOLUME="/home"|' -e 's|^TIMELINE_CREATE=.*|TIMELINE_CREATE="yes"|' \
      -e 's|^TIMELINE_LIMIT_HOURLY=.*|TIMELINE_LIMIT_HOURLY="6"|' -e 's|^TIMELINE_LIMIT_DAILY=.*|TIMELINE_LIMIT_DAILY="7"|' \
      -e 's/^TIMELINE_LIMIT_\(WEEKLY\|MONTHLY\|QUARTERLY\|YEARLY\)=.*/TIMELINE_LIMIT_\1="0"/' \
      -e "s|^ALLOW_USERS=.*|ALLOW_USERS=\"$INSTALL_USER\"|" -e 's|^SYNC_ACL=.*|SYNC_ACL="yes"|' \
      "$tpl" > /mnt/etc/snapper/configs/home
  echo 'SNAPPER_CONFIGS="root home"' > /mnt/etc/conf.d/snapper
  # root's .snapshots is the @snapshots subvolume (already mounted); home's is nested in @home
  btrfs subvolume create /mnt/home/.snapshots
  chmod 750 /mnt/.snapshots /mnt/home/.snapshots
  chroot_run "snapper --no-dbus -c root create -d 'fresh install' && snapper --no-dbus -c home create -d 'fresh install'"

  # boot menu, now that grub-btrfs has snapshots to list
  chroot_run "grub-mkconfig -o /efi/grub/grub.cfg"
  require /mnt/efi/grub/grub.cfg "arch-recovery"
  require /mnt/efi/grub/grub-btrfs.cfg "fresh install"
}

enable_services() {
  log "Services"
  local services=(NetworkManager systemd-timesyncd paccache.timer nftables
            systemd-oomd reflector.timer systemd-resolved flatpak-update.timer
            snapper-timeline.timer snapper-cleanup.timer btrfs-scrub@-.timer grub-btrfsd
            docker.socket)
  if [[ -n $SSH_PUBKEY ]]; then services+=(sshd); fi
  chroot_run "systemctl enable ${services[*]}"
  # GNOME file indexer (comes with nautilus from the gnome portal): never run it
  chroot_run "systemctl --global mask localsearch-3.service localsearch-control-3.service localsearch-writeback-3.service"
  chroot_run "systemctl --global enable gnome-keyring-daemon.socket gcr-ssh-agent.socket"
  # Last step that touches /etc/resolv.conf: earlier steps need the live ISO's DNS in the chroot
  ln -sf ../run/systemd/resolve/stub-resolv.conf /mnt/etc/resolv.conf
}

finish() {
  # The pacstrap cache is just copies of the packages that were just installed
  log "Cleaning the pacman cache"
  find /mnt/var/cache/pacman/pkg -mindepth 1 -delete

  chown_home
  log "Installation complete. Remove the USB stick and reboot."
  # tee runs in parallel: restore the terminal and give tee up to 5 s to drain before copying
  # the log (bounded: a leftover background process holding the pipe must not hang the install)
  exec >&3 2>&4 3>&- 4>&-
  local i
  for i in {1..50}; do kill -0 "$TEE_PID" 2>/dev/null || break; sleep 0.1; done
  install -m 600 "$LOG" /mnt/var/log/arch-install.log
  sync
  umount -R /mnt
}

# ---------------------------------------------------------------- main
main() {
  parse_args "$@"
  exec 3>&1 4>&2 > >(tee "$LOG") 2>&1   # one log per run, no leftovers
  TEE_PID=$!

  preflight_checks
  ask_settings
  confirm_erase

  setup_mirrors
  partition_disk
  preconfigure_initramfs
  install_packages
  install_font
  install_cursor

  configure_system
  configure_security
  configure_keyring
  configure_boot

  create_user
  apply_dotfiles
  chown_home
  install_aur_apps
  install_claude_code
  install_flatpaks
  configure_snapshots

  enable_services
  finish
}

main "$@"
