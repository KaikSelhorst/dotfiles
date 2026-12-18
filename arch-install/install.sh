#!/usr/bin/env bash
# =============================================================================
# Minimal installer: Arch Linux + niri (Wayland)
# Target: Ryzen 7 5700G + RX 9070 XT (RDNA4), UEFI, NVMe
# Usage and variables: see usage() below, or run with --help.
#
# Layout: configuration, helpers, one function per install step, main() at the
# end. Nothing runs until the last line, so a truncated download never executes.
# =============================================================================
set -Eeuo pipefail

# ---------------------------------------------------------------- configuration
DISK="${DISK:-}"                 # e.g. /dev/nvme0n1 (prefer /dev/disk/by-id/...)
INSTALL_USER="${INSTALL_USER:-}"          # empty = ask
INSTALL_HOSTNAME="${INSTALL_HOSTNAME:-}"  # empty = ask
USER_PASSWORD="${USER_PASSWORD:-}"        # empty = ask
DEFAULT_USER="kaik"                       # suggestion shown in the prompt
DEFAULT_HOSTNAME="arch"                   # suggestion shown in the prompt
# GIT_NAME / GIT_EMAIL: unset = ask; set (even empty) = use as-is
TIMEZONE="America/Porto_Velho"
LOCALE="en_US.UTF-8"
KEYMAP="us"
XKB_LAYOUT="us"
ESP_SIZE="1G"
# btrfs: subvolume -> mount point. @ (/) is what root snapshots cover; logs, the package cache
# and the snapshots themselves live outside it, so restoring / never rewinds them.
BTRFS_OPTS="noatime,compress=zstd:1"
# @flatpak: the daily Flatpak updates would otherwise pile up inside every root snapshot.
SUBVOLS=("@home:/home" "@log:/var/log" "@pkg:/var/cache/pacman/pkg" "@flatpak:/var/lib/flatpak"
         "@snapshots:/.snapshots")
SSH_PUBKEY="${SSH_PUBKEY:-}"

PACKAGES=(
  # base
  base linux amd-ucode sudo nano
  # pager and manual pages (base has neither; git, journalctl, bat and man use less)
  less man-db man-pages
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
  # audio
  pipewire pipewire-pulse pipewire-alsa wireplumber rtkit
  # terminal, launcher and fallback font (foot/fuzzel do not render without a font; the main
  # font, OpenMono Nerd, comes from GitHub, see install_font)
  foot fuzzel ttf-dejavu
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
  # push-to-talk daemon reads the mouse through evdev
  python-evdev
  # status bar; dconf holds the system-wide dark theme default; gnome-themes-extra ships
  # Adwaita-dark for GTK 3 (also what Qt's gtk3 platform theme, i.e. Ladybird, follows)
  waybar dconf gnome-themes-extra
  # keeps the Brazilian mirrorlist fresh (reflector.timer, weekly)
  reflector
  # Ladybird (AUR, Qt 6): native Wayland for Qt + media codecs for video/audio
  qt6-wayland ffmpeg
  # desktop plumbing: notifications (D-Bus activated), password prompts for apps that need
  # admin rights (polkit agent), clipboard from the terminal (wl-copy / wl-paste)
  mako polkit-gnome wl-clipboard
  # notify-send: scripts and terminal apps send desktop notifications through it
  libnotify
  # sandboxed apps from Flathub (Discord comes from there, see install_flatpaks); arch-audit lists
  # installed packages with known CVEs (waybar updates module)
  flatpak arch-audit
)

# ladybird-bin repackages the official Ladybird .deb; makepkg checks its signature
# against this key (also pinned in the PKGBUILD)
LADYBIRD_KEY=4F3D5DFE64EBD9BB35D58FBDCF9EF7324C4B27AE

# System-wide font: OpenMono Nerd (OFL-1.1) straight from the upstream GitHub release, pinned.
# To update: new version + the release asset's sha256 (GitHub shows it next to the download).
FONT="OpenMono Nerd"
OPENMONO_VERSION=1.002
OPENMONO_SHA256=77ecbe3fa29248543b679f8a9dbb16707074343dfe06fb42bd233fb5d11549ea
LOG=/root/install.log

# ---------------------------------------------------------------- helpers
usage() {
  cat <<'EOF'
Usage, from the official Arch ISO (live environment), as root:
  curl -fsSLO <raw URL of install.sh>
  DISK=/dev/nvme0n1 bash install.sh

Variables (can come from the environment):
  DISK              target disk. IT WILL BE COMPLETELY ERASED. Required.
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

# Refuses to run anywhere but the live ISO, in UEFI, on a whole disk that is not the USB stick
preflight_checks() {
  log "Checks"
  [[ $EUID -eq 0 ]] || die "run as root"
  [[ -d /run/archiso ]] || die "this script only runs from the Arch live ISO"
  [[ -d /sys/firmware/efi/efivars ]] || die "not booted in UEFI mode"
  [[ -n $DISK ]] || die "DISK is not set. E.g.: DISK=/dev/nvme0n1 bash install.sh"
  DISK_DEV="$(readlink -f "$DISK")"
  [[ -b $DISK_DEV ]] || die "$DISK is not a block device"
  [[ $(lsblk -dno TYPE "$DISK_DEV") == disk ]] || die "$DISK_DEV is not a whole disk"

  # Never erase the live ISO's own USB stick
  local live_src virt
  live_src="$(findmnt -no SOURCE /run/archiso/bootmnt 2>/dev/null || true)"
  if [[ -n $live_src ]] && [[ "$(lsblk -no PKNAME "$live_src" 2>/dev/null)" == "$(basename "$DISK_DEV")" ]]; then
    die "$DISK_DEV is the live ISO disk"
  fi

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
  mount "$ROOT" /mnt
  btrfs subvolume create /mnt/@
  for entry in "${SUBVOLS[@]}"; do btrfs subvolume create "/mnt/${entry%%:*}"; done
  umount /mnt
  mount -o "$BTRFS_OPTS,subvol=@" "$ROOT" /mnt
  for entry in "${SUBVOLS[@]}"; do
    mount --mkdir -o "$BTRFS_OPTS,subvol=${entry%%:*}" "$ROOT" "/mnt${entry#*:}"
  done
  # ESP at /efi: GRUB and its config live there; kernels stay in /boot, inside @ and its snapshots
  mount --mkdir -o noatime,fmask=0077,dmask=0077 "$ESP" /mnt/efi
}

# Written BEFORE pacstrap: the linux package hook builds the initramfs only once,
# already with the keymap, amdgpu and no fallback image.
preconfigure_initramfs() {
  log "Pre-configuring initramfs"
  mkdir -p /mnt/etc/mkinitcpio.conf.d /mnt/etc/mkinitcpio.d
  echo "KEYMAP=$KEYMAP" > /mnt/etc/vconsole.conf
  # Make sure amdgpu is in the initramfs (early KMS) even if autodetect misses it
  echo 'MODULES=(amdgpu)' > /mnt/etc/mkinitcpio.conf.d/amdgpu.conf
  # grub-btrfs-overlayfs: a read-only snapshot picked in the boot menu boots with a writable
  # overlay on top (changes vanish at reboot). It is a busybox runtime hook (run_latehook), which
  # the systemd initramfs never runs: hence the classic base/udev initramfs (keymap reads the
  # same vconsole.conf). Nothing here needs the systemd one (no LUKS).
  echo 'HOOKS=(base udev autodetect microcode modconf kms keyboard keymap block filesystems fsck grub-btrfs-overlayfs)' \
    > /mnt/etc/mkinitcpio.conf.d/hooks.conf
  # Default image only; recovery uses nomodeset (see boot entries)
  cat > /mnt/etc/mkinitcpio.d/linux.preset <<'EOF'
ALL_kver="/boot/vmlinuz-linux"
PRESETS=('default')
default_image="/boot/initramfs-linux.img"
EOF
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
  log "Font: $FONT $OPENMONO_VERSION (GitHub release)"
  local name="OpenMonoNerd-$OPENMONO_VERSION" tmp
  local url="https://github.com/anomalyco/openmono/releases/download/v$OPENMONO_VERSION/$name.zip"
  tmp=$(mktemp -d)
  if curl -fsSL --retry 3 -o "$tmp/$name.zip" "$url" \
      && echo "$OPENMONO_SHA256  $tmp/$name.zip" | sha256sum -c --quiet; then
    bsdtar -xf "$tmp/$name.zip" -C "$tmp"
    install -Dm644 -t /mnt/usr/share/fonts/OpenMonoNerd "$tmp/$name"/ttf/*.ttf
    install -Dm644 -t /mnt/usr/share/licenses/openmono-nerd "$tmp/$name/OFL.txt" "$tmp/$name/NERD-FONTS.md"
    install -Dm644 -t /mnt/usr/share/licenses/openmono-nerd/licenses "$tmp/$name"/licenses/*
    chroot_run "fc-cache -f"
  else
    echo "WARNING: $FONT download or checksum failed; DejaVu is used instead. Fix: download $url,"
    echo "         check it against OPENMONO_SHA256 and copy ttf/*.ttf to /usr/share/fonts/OpenMonoNerd"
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
  cat > /mnt/etc/hosts <<EOF
127.0.0.1 localhost
::1       localhost
127.0.1.1 $INSTALL_HOSTNAME.localdomain $INSTALL_HOSTNAME
EOF

  # Keyboard layout for X11/XWayland and anything that reads it from localed
  mkdir -p /mnt/etc/X11/xorg.conf.d
  cat > /mnt/etc/X11/xorg.conf.d/00-keyboard.conf <<EOF
Section "InputClass"
        Identifier "system-keyboard"
        MatchIsKeyboard "on"
        Option "XkbLayout" "$XKB_LAYOUT"
EndSection
EOF

  # A hardware watchdog is useless on a desktop: fewer interrupts, faster shutdown
  mkdir -p /mnt/etc/modprobe.d
  echo 'blacklist sp5100_tco' > /mnt/etc/modprobe.d/blacklist-watchdog.conf

  # reflector.timer: refreshes the Brazilian mirrorlist weekly (same filters as the install)
  cat > /mnt/etc/xdg/reflector/reflector.conf <<'EOF'
--save /etc/pacman.d/mirrorlist
--country Brazil
--protocol https
--age 48
--latest 10
--sort rate
EOF
}

configure_security() {
  log "Firewall, sysctl and hardening"
  # Firewall: drop all unsolicited inbound traffic (based on Arch's default nftables.conf)
  local ssh_rule=""
  if [[ -n $SSH_PUBKEY ]]; then ssh_rule='    tcp dport ssh accept comment "allow sshd"'; fi
  cat > /mnt/etc/nftables.conf <<EOF
#!/usr/bin/nft -f
# Inbound: only connections started by this machine, loopback, ICMP and DHCPv6.
# To open a port: add "tcp dport <port> accept" to the input chain.
destroy table inet filter
table inet filter {
  chain input {
    type filter hook input priority filter
    policy drop

    ct state invalid drop comment "early drop of invalid connections"
    ct state {established, related} accept comment "allow tracked connections"
    iif lo accept comment "allow from loopback"
    meta l4proto { icmp, icmpv6 } accept comment "allow icmp"
    udp sport dhcpv6-server udp dport dhcpv6-client accept comment "allow dhcpv6"
$ssh_rule
    pkttype host limit rate 5/second counter reject with icmpx type admin-prohibited
    counter
  }
  chain forward {
    type filter hook forward priority filter
    policy drop
  }
}
EOF
  chroot_run "nft -c -f /etc/nftables.conf"   # syntax check

  # sysctl: hide kernel pointers, block replacing the running kernel, ignore redirects
  cat > /mnt/etc/sysctl.d/90-hardening.conf <<'EOF'
kernel.kptr_restrict = 2
kernel.kexec_load_disabled = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv6.conf.all.accept_redirects = 0
net.ipv6.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
EOF

  # ksu (Kerberos su, comes with krb5 as a curl dependency) is never used: drop setuid,
  # now and on every upgrade
  mkdir -p /mnt/etc/pacman.d/hooks
  cat > /mnt/etc/pacman.d/hooks/ksu-nosuid.hook <<'EOF'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Path
Target = usr/bin/ksu

[Action]
Description = Removing setuid from ksu (unused)...
When = PostTransaction
Exec = /usr/bin/chmod u-s /usr/bin/ksu
EOF
  if [[ -e /mnt/usr/bin/ksu ]]; then chmod u-s /mnt/usr/bin/ksu; fi

  # Core dumps hold the crashed process' memory (passwords, tokens, keys): never write them to
  # disk. The crash itself is still logged in the journal.
  mkdir -p /mnt/etc/systemd/coredump.conf.d
  printf '[Coredump]\nStorage=none\nProcessSizeMax=0\n' > /mnt/etc/systemd/coredump.conf.d/50-no-storage.conf

  # DNS over TLS, strict: every lookup goes encrypted to Quad9 (malware blocking, no logging)
  # or Cloudflare; no plaintext fallback. NetworkManager neither writes resolv.conf (dns=none)
  # nor hands the router's/ISP's DNS to resolved (systemd-resolved=false), so only these
  # servers are used. resolv.conf -> stub: see enable_services.
  # On a network that blocks port 853, DNS fails: set DNSOverTLS=opportunistic there.
  mkdir -p /mnt/etc/systemd/resolved.conf.d /mnt/etc/NetworkManager/conf.d
  cat > /mnt/etc/systemd/resolved.conf.d/50-dns-over-tls.conf <<'EOF'
[Resolve]
DNS=9.9.9.9#dns.quad9.net 149.112.112.112#dns.quad9.net 2620:fe::fe#dns.quad9.net 2620:fe::9#dns.quad9.net
DNS=1.1.1.1#cloudflare-dns.com 1.0.0.1#cloudflare-dns.com 2606:4700:4700::1111#cloudflare-dns.com
DNSOverTLS=yes
Domains=~.
LLMNR=no
MulticastDNS=no
EOF
  printf '[main]\ndns=none\nsystemd-resolved=false\n' > /mnt/etc/NetworkManager/conf.d/50-dns-resolved.conf
}

configure_boot() {
  log "GRUB"
  local grub_default=/mnt/etc/default/grub cmdline="zswap.enabled=0"
  if (( TEST_MODE )); then cmdline+=" console=tty0 console=ttyS0,115200"; fi
  # GRUB_DEFAULT=saved: grub-reboot (one-shot entry) works; the default stays the first entry.
  # Microcode is already embedded in the initramfs (mkinitcpio "microcode" hook): no second copy.
  patch_file "$grub_default" \
    -e 's|^GRUB_DEFAULT=.*|GRUB_DEFAULT=saved|' \
    -e 's|^GRUB_TIMEOUT=.*|GRUB_TIMEOUT=3|' \
    -e "s|^GRUB_CMDLINE_LINUX_DEFAULT=.*|GRUB_CMDLINE_LINUX_DEFAULT=\"amd_pstate=active nowatchdog quiet loglevel=3\"|" \
    -e "s|^GRUB_CMDLINE_LINUX=.*|GRUB_CMDLINE_LINUX=\"$cmdline\"|"
  require "$grub_default" '^GRUB_DEFAULT=saved'
  require "$grub_default" '^GRUB_CMDLINE_LINUX="zswap'
  echo 'GRUB_EARLY_INITRD_LINUX_STOCK=""' >> "$grub_default"

  # Recovery: no video driver (nomodeset) -> always gives a tty, even if amdgpu hangs
  cat > /mnt/etc/grub.d/15_recovery_nomodeset <<'EOF'
#!/bin/sh
set -e
. /usr/share/grub/grub-mkconfig_lib
kernel=$(make_system_path_relative_to_its_root /boot/vmlinuz-linux)
initrd=$(make_system_path_relative_to_its_root /boot/initramfs-linux.img)
echo "Adding boot menu entry: recovery (nomodeset)" >&2
echo "menuentry 'Arch Linux (recovery: nomodeset)' --id arch-recovery {"
prepare_grub_to_access_device "$GRUB_DEVICE_BOOT" | sed 's/^/\t/'
printf '\tlinux %s root=UUID=%s rw rootflags=subvol=@ %s nomodeset\n' "$kernel" "$GRUB_DEVICE_UUID" "$GRUB_CMDLINE_LINUX"
printf '\tinitrd %s\n}\n' "$initrd"
EOF
  chmod 755 /mnt/etc/grub.d/15_recovery_nomodeset

  # grub-btrfs: GRUB's directory (grub.cfg, grubenv) is on the ESP, not the default /boot/grub
  cat >> /mnt/etc/default/grub-btrfs/config <<'EOF'

# arch-install: GRUB lives on the ESP (/efi/grub); kernels are in /boot
GRUB_BTRFS_GRUB_DIRNAME="/efi/grub"
GRUB_BTRFS_BOOT_DIRNAME="/boot"
EOF

  # grub-update: (re)installs GRUB on the ESP (NVRAM entry + the removable fallback path, which
  # survives firmware that forgets boot entries) and regenerates the menu. Also run on every
  # grub package upgrade, so the bootloader never lags behind its modules.
  cat > /mnt/usr/local/bin/grub-update <<'EOF'
#!/bin/sh
# Reinstalls GRUB to the ESP and rebuilds /efi/grub/grub.cfg (use this, not grub-mkconfig -o /boot/...)
set -e
[ "$(id -u)" -eq 0 ] || exec sudo "$0" "$@"
grub-install --target=x86_64-efi --efi-directory=/efi --boot-directory=/efi --bootloader-id=GRUB
grub-install --target=x86_64-efi --efi-directory=/efi --boot-directory=/efi --removable
grub-mkconfig -o /efi/grub/grub.cfg
EOF
  chmod 755 /mnt/usr/local/bin/grub-update
  mkdir -p /mnt/etc/pacman.d/hooks
  cat > /mnt/etc/pacman.d/hooks/95-grub-update.hook <<'EOF'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = grub

[Action]
Description = Reinstalling GRUB to the ESP...
When = PostTransaction
Exec = /usr/local/bin/grub-update
EOF
  # first install only; the menu is generated at the end (configure_snapshots), once the
  # baseline snapshots exist for grub-btrfs to list
  chroot_run "grub-install --target=x86_64-efi --efi-directory=/efi --boot-directory=/efi --bootloader-id=GRUB
              grub-install --target=x86_64-efi --efi-directory=/efi --boot-directory=/efi --removable"
}

configure_memory() {
  log "zram and systemd-oomd"
  cat > /mnt/etc/systemd/zram-generator.conf <<'EOF'
[zram0]
zram-size = ram / 2
compression-algorithm = zstd
EOF
  # ArchWiki-recommended tuning for swap on zram
  cat > /mnt/etc/sysctl.d/99-zram.conf <<'EOF'
vm.swappiness = 180
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = 125
vm.page-cluster = 0
EOF

  # systemd-oomd: kills the guilty cgroup before the desktop freezes when RAM + zram run out.
  # Arch ships no policy. Both rules watch the user session (user@.service), where the apps
  # live: oomd only honors niri's "avoid" when the watched cgroup has the same owner as niri's,
  # so a rule on -.slice (root) could kill niri and end the session. A leaking system service
  # is left to the kernel OOM killer.
  mkdir -p /mnt/etc/systemd/system/user@.service.d /mnt/etc/systemd/user/niri.service.d
  printf '[Service]\nManagedOOMSwap=kill\nManagedOOMMemoryPressure=kill\nManagedOOMMemoryPressureLimit=50%%\n' \
    > /mnt/etc/systemd/system/user@.service.d/10-oomd.conf
  printf '[Service]\nManagedOOMPreference=avoid\n' > /mnt/etc/systemd/user/niri.service.d/10-oomd.conf
}

create_user() {
  log "User $INSTALL_USER"
  chroot_run "useradd -m -G wheel -s /usr/bin/fish $INSTALL_USER"
  # ~/.cache churns all day (browser, Discord, build caches): its own subvolume keeps it out of
  # the hourly home snapshots
  btrfs subvolume create "/mnt/home/$INSTALL_USER/.cache"
  chroot_run "chown $INSTALL_USER:$INSTALL_USER /home/$INSTALL_USER/.cache && chmod 700 /home/$INSTALL_USER/.cache"
  printf '%s:%s\n' "$INSTALL_USER" "$USER_PASSWORD" | arch-chroot /mnt chpasswd
  echo '%wheel ALL=(ALL:ALL) ALL' > /mnt/etc/sudoers.d/10-wheel
  chmod 0440 /mnt/etc/sudoers.d/10-wheel
  chroot_run "visudo -cf /etc/sudoers.d/10-wheel"
  # No vi is installed: without a default editor visudo/sudoedit and `git commit` fail.
  # pam_env reads /etc/environment for every login (tty, ssh, niri session); sudo resets the
  # environment, so it gets its own default.
  printf 'EDITOR=nano\nVISUAL=nano\n' >> /mnt/etc/environment
  echo 'Defaults editor=/usr/bin/nano' > /mnt/etc/sudoers.d/05-editor
  chmod 0440 /mnt/etc/sudoers.d/05-editor
  chroot_run "visudo -cf /etc/sudoers.d/05-editor"
  chroot_run "passwd -l root"   # root locked; administration via sudo
  # With root locked, sulogin would refuse the emergency shell (boot stuck with no shell).
  # Unencrypted disk: physical access is already full access, so allowing it costs no security.
  local unit
  for unit in emergency rescue; do
    mkdir -p "/mnt/etc/systemd/system/$unit.service.d"
    printf '[Service]\nEnvironment=SYSTEMD_SULOGIN_FORCE=1\n' \
      > "/mnt/etc/systemd/system/$unit.service.d/sulogin-force.conf"
  done
}

# Logging in on tty1 starts niri (no display manager).
# fish is the login shell; the bash block is a fallback if the shell is ever switched back.
configure_shell() {
  log "Shell (fish) and git"
  mkdir -p "$HOME_DIR/.config/fish"
  cat > "$HOME_DIR/.config/fish/config.fish" <<'EOF'
# Start niri when logging in on tty1
if status is-login; and status is-interactive; and test -z "$WAYLAND_DISPLAY"; and test (tty) = /dev/tty1
    exec niri-session -l
end

if status is-interactive
    set -g fish_greeting                     # no welcome banner

    mise activate fish | source              # runtimes from mise.toml / ~/.config/mise/config.toml
    zoxide init fish | source                # z <dir>: jump to frequent dirs; zi: interactive
    fzf --fish | source                      # Ctrl+R history, Ctrl+T files, Alt+C cd

    alias ls 'eza --group-directories-first'
    alias ll 'eza -l --git --group-directories-first'
    alias la 'eza -la --git --group-directories-first'
    alias tree 'eza --tree'
    alias cat 'bat --paging=never --style=plain'
    set -gx MANPAGER "sh -c 'col -bx | bat -l man -p'"
    set -gx MANROFFOPT -c
end
EOF

  cat >> "$HOME_DIR/.bash_profile" <<'EOF'

# Start niri when logging in on tty1
if [[ $- == *i* && -z ${WAYLAND_DISPLAY:-} && $(tty) == /dev/tty1 ]]; then
  exec niri-session -l
fi
EOF

  # git: identity (if given) + sane defaults. Values go through env, never through the shell string.
  arch-chroot /mnt env GC="/home/$INSTALL_USER/.gitconfig" GN="${GIT_NAME:-}" GE="${GIT_EMAIL:-}" \
    bash -euo pipefail -c '
      [[ -n $GN ]] && git config --file "$GC" user.name "$GN"
      [[ -n $GE ]] && git config --file "$GC" user.email "$GE"
      git config --file "$GC" init.defaultBranch main
      git config --file "$GC" pull.rebase false
      true'
}

configure_desktop() {
  log "Desktop: niri, waybar, dark theme"
  # niri config: the package default (it already starts waybar), with foot instead of
  # alacritty and the configured keyboard layout
  local niri_cfg="$HOME_DIR/.config/niri/config.kdl"
  mkdir -p "$HOME_DIR/.config/niri"
  cp /mnt/usr/share/doc/niri/default-config.kdl "$niri_cfg"
  patch_file "$niri_cfg" -e 's/"alacritty"/"foot"/g' -e 's/Terminal: alacritty/Terminal: foot/'
  patch_file "$niri_cfg" "0,/xkb {/s//xkb {\n            layout \"$XKB_LAYOUT\"/"
  patch_file "$niri_cfg" 's|{ spawn "swaylock"; }|{ spawn "swaylock" "-f" "-c" "000000"; }|'
  require "$niri_cfg" '^spawn-at-startup "waybar"'
  cat >> "$niri_cfg" <<'EOF'

// ---- Screen lock ----
// 10 min idle: lock; 15 min: turn monitors off; before suspend: lock.
// Super+Alt+L locks immediately.
spawn-at-startup "swayidle" "-w" "timeout" "600" "swaylock -f -c 000000" "timeout" "900" "niri msg action power-off-monitors" "before-sleep" "swaylock -f -c 000000"

// ---- 144 Hz monitor + VRR (FreeSync) ----
// The output name is only known on the real PC. Run `niri msg outputs`,
// replace "DP-1" with the name shown and uncomment:
// output "DP-1" {
//     mode "2560x1440@143.998"
//     variable-refresh-rate on-demand=true
// }
EOF

  # polkit agent: without one, apps asking for admin rights fail silently
  local polkit_agent=/usr/lib/polkit-gnome/polkit-gnome-authentication-agent-1
  [[ -x /mnt$polkit_agent ]] || die "polkit agent not found at $polkit_agent (package layout changed?)"
  cat >> "$niri_cfg" <<EOF

// ---- Polkit agent: password prompt when an app needs admin rights ----
spawn-at-startup "$polkit_agent"
EOF
  # Mod+N dismisses notifications (mako starts by itself on the first one, via D-Bus)
  patch_file "$niri_cfg" '0,/^binds {/s//binds {\n    Mod+N hotkey-overlay-title="Dismiss notifications" { spawn "makoctl" "dismiss" "--all"; }\n/'

  # mako: same palette as waybar; critical notifications stay until dismissed
  mkdir -p "$HOME_DIR/.config/mako"
  cat > "$HOME_DIR/.config/mako/config" <<EOF
font=$FONT 11
background-color=#1e1e2e
text-color=#cdd6f4
border-color=#89b4fa
border-size=2
border-radius=6
padding=10
anchor=top-right
max-visible=5
default-timeout=5000

[urgency=critical]
border-color=#f38ba8
default-timeout=0
EOF

  # Discord (Flatpak): Flathub can lag the upstream release by a few hours; without this Discord
  # refuses to start ("update available") instead of waiting for the next flatpak update
  local discord_cfg="$HOME_DIR/.var/app/com.discordapp.Discord/config/discord"
  mkdir -p "$discord_cfg"
  echo '{ "SKIP_HOST_UPDATE": true }' > "$discord_cfg/settings.json"
  # Native Wayland client instead of XWayland: screen sharing goes through the portal (PipeWire)
  # and sees every window, scaling is sharp. Push-to-talk is unaffected (ptt.service works in
  # PipeWire, not on keys). The Flatpak's launcher reads its flags from this file; it ignores
  # ELECTRON_OZONE_PLATFORM_HINT. Delete the file to go back to XWayland.
  printf '%s\n' --ozone-platform=wayland --enable-features=WaylandWindowDecorations \
    > "$(dirname "$discord_cfg")/discord-flags.conf"

  # waybar: niri workspaces | clock | push-to-talk state, volume, network, cpu, ram, tray.
  # Text-only labels (no icon font needed). Clicking "PTT" pauses/resumes push-to-talk.
  mkdir -p "$HOME_DIR/.config/waybar"
  cat > "$HOME_DIR/.config/waybar/config.jsonc" <<'EOF'
{
    "layer": "top",
    "position": "top",
    "height": 26,
    "modules-left": ["niri/workspaces", "niri/window"],
    "modules-center": ["clock"],
    "modules-right": ["custom/updates", "custom/ptt", "wireplumber", "network", "cpu", "memory", "tray"],
    "niri/window": { "max-length": 60 },
    "clock": { "format": "{:%a %d %b  %H:%M}", "tooltip-format": "<tt>{calendar}</tt>" },
    "custom/updates": {
        "exec": "sys-updates",
        "return-type": "json",
        "interval": 3600,
        "signal": 9,
        "on-click": "foot -e sys-upgrade"
    },
    "custom/ptt": {
        "exec": "test -e \"$XDG_RUNTIME_DIR/ptt-off\" && echo 'PTT off' || echo 'PTT'",
        "interval": "once",
        "signal": 8,
        "on-click": "ptt-toggle",
        "tooltip": false
    },
    "wireplumber": {
        "format": "vol {volume}%",
        "format-muted": "vol muted",
        "on-click": "wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle",
        "scroll-step": 5
    },
    "network": {
        "format-ethernet": "net up",
        "format-wifi": "wifi {signalStrength}%",
        "format-disconnected": "net down",
        "tooltip-format": "{ifname} {ipaddr}"
    },
    "cpu": { "format": "cpu {usage}%", "interval": 5 },
    "memory": { "format": "ram {percentage}%", "interval": 5 },
    "tray": { "spacing": 8 }
}
EOF
  cat > "$HOME_DIR/.config/waybar/style.css" <<'EOF'
* { font-family: "OpenMono Nerd", monospace; font-size: 13px; min-height: 0; }
window#waybar { background: #1e1e2e; color: #cdd6f4; }
#workspaces button { padding: 0 6px; color: #6c7086; border-radius: 0; }
#workspaces button.active { color: #cdd6f4; background: #313244; }
#workspaces button.urgent { color: #f38ba8; }
#clock, #custom-updates, #custom-ptt, #wireplumber, #network, #cpu, #memory, #tray, #window { padding: 0 8px; }
#custom-ptt { color: #a6e3a1; }
#custom-updates { color: #f9e2af; }
#custom-updates.security { color: #f38ba8; }
#wireplumber.muted, #network.disconnected { color: #f38ba8; }
EOF

  # Dark theme, system-wide default (the user can still change it with gsettings):
  # GTK 3 via gtk-theme, GTK 4/libadwaita and portal-aware apps (browsers, Electron) via color-scheme,
  # Qt apps (Ladybird) through Qt's gtk3 platform theme.
  mkdir -p /mnt/etc/dconf/profile /mnt/etc/dconf/db/local.d /mnt/etc/environment.d
  printf 'user-db:user\nsystem-db:local\n' > /mnt/etc/dconf/profile/user
  cat > /mnt/etc/dconf/db/local.d/00-dark-theme <<EOF
[org/gnome/desktop/interface]
color-scheme='prefer-dark'
gtk-theme='Adwaita-dark'
font-name='$FONT 11'
document-font-name='$FONT 11'
monospace-font-name='$FONT 11'
EOF
  chroot_run "dconf update"
  echo 'QT_QPA_PLATFORMTHEME=gtk3' > /mnt/etc/environment.d/90-qt-theme.conf

  # Font everywhere: every generic family resolves to OpenMono Nerd first (GTK, Qt/Ladybird,
  # fuzzel, niri, web pages asking for system-ui); DejaVu still fills glyphs it lacks.
  # local.conf is read by 51-local.conf, before the distro defaults in 60-latin.conf.
  cat > /mnt/etc/fonts/local.conf <<EOF
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <alias binding="strong"><family>monospace</family><prefer><family>$FONT</family><family>DejaVu Sans Mono</family></prefer></alias>
  <alias binding="strong"><family>sans-serif</family><prefer><family>$FONT</family><family>DejaVu Sans</family></prefer></alias>
  <alias binding="strong"><family>serif</family><prefer><family>$FONT</family><family>DejaVu Serif</family></prefer></alias>
  <alias binding="strong"><family>system-ui</family><prefer><family>$FONT</family><family>DejaVu Sans</family></prefer></alias>
</fontconfig>
EOF
  # foot defaults to size 8
  mkdir -p "$HOME_DIR/.config/foot"
  printf '[main]\nfont=%s:size=11\n' "$FONT" > "$HOME_DIR/.config/foot/foot.ini"
}

# Only when SSH_PUBKEY is given (VM tests): key-only sshd
configure_ssh() {
  if [[ -n $SSH_PUBKEY ]]; then
    mkdir -p /mnt/etc/ssh/sshd_config.d
    cat > /mnt/etc/ssh/sshd_config.d/10-hardening.conf <<'EOF'
# Public key only, never root
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
EOF
    install -d -m 700 "$HOME_DIR/.ssh"
    echo "$SSH_PUBKEY" > "$HOME_DIR/.ssh/authorized_keys"
    chmod 600 "$HOME_DIR/.ssh/authorized_keys"
  fi
}

setup_push_to_talk() {
  # Discord's own PTT only sees keys while an X11 window is focused. Instead, only Discord's
  # microphone stream is muted in PipeWire, and unmuted while the mouse's first side button
  # (BTN_SIDE) is held. Other apps (Meet, Zoom, ...) keep a normal mic. Discord: "Voice Activity".
  log "Push-to-talk"
  cat > /mnt/usr/local/bin/ptt-daemon <<'EOF'
#!/usr/bin/env python3
"""Push-to-talk for selected apps only (user service).

Watches PipeWire (pw-dump --monitor) for microphone streams of PTT_APPS (default: Discord)
and keeps them muted, unmuting them only while PTT_KEY (default BTN_SIDE = first mouse side
button) is held on any mouse. The mouse is read through evdev, below the compositor, so it
works whatever window is focused. Other apps' microphones are never touched.
`ptt-toggle` pauses/resumes it through $XDG_RUNTIME_DIR/ptt-off.
"""
import json
import os
import selectors
import signal
import subprocess
import sys
import time

from evdev import ecodes
from evdev.device import InputDevice
from evdev.util import list_devices

KEY_NAME = os.environ.get("PTT_KEY", "BTN_SIDE")
KEY = ecodes.ecodes.get(KEY_NAME)
if KEY is None:
    sys.exit(f"unknown PTT_KEY: {KEY_NAME}")
APPS = [a.strip().lower() for a in os.environ.get("PTT_APPS", "discord,vesktop").split(",") if a.strip()]
OFF_FLAG = os.path.join(os.environ["XDG_RUNTIME_DIR"], "ptt-off")
TICK_S = 1.0


def log(msg):
    print(msg, flush=True)


def is_ptt_stream(props):
    if props.get("media.class") != "Stream/Input/Audio":
        return False
    names = " ".join(str(props.get(k, "")) for k in
                     ("application.name", "application.process.binary", "node.name",
                      "application.id", "pipewire.access.portal.app_id")).lower()
    return any(a in names for a in APPS)


def set_mute(node_ids, muted):
    for nid in node_ids:
        subprocess.run(["wpctl", "set-mute", str(nid), "1" if muted else "0"],
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3)


class PipeWireWatch:
    """Incrementally parses `pw-dump --monitor` (a stream of JSON arrays)."""

    def __init__(self):
        self.proc = subprocess.Popen(["pw-dump", "--monitor", "--no-colors"],
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        os.set_blocking(self.proc.stdout.fileno(), False)
        self.buf, self.dec = "", json.JSONDecoder()

    def fileno(self):
        return self.proc.stdout.fileno()

    def read(self):
        """Returns [(op, id)] in arrival order, op = "add" (PTT stream) or "del" (any object
        removed). Order matters: PipeWire reuses ids. Raises EOFError if pw-dump died."""
        chunk = self.proc.stdout.read()
        if not chunk:
            if self.proc.poll() is not None:
                raise EOFError
            return []
        self.buf += chunk.decode(errors="replace")
        ops = []
        while True:
            self.buf = self.buf.lstrip()
            try:
                objs, end = self.dec.raw_decode(self.buf)
            except json.JSONDecodeError:
                break
            self.buf = self.buf[end:]
            for o in objs if isinstance(objs, list) else []:
                if o.get("type") == "PipeWire:Interface:Node":
                    props = (o.get("info") or {}).get("props") or {}
                    if is_ptt_stream(props):
                        ops.append(("add", o["id"]))
                elif o.get("info") is None and "id" in o:   # object removed
                    ops.append(("del", o["id"]))
        return ops


def main():
    sel = selectors.DefaultSelector()
    devices, held, streams = {}, set(), set()
    pw, pw_retry = None, 0.0
    paused = os.path.exists(OFF_FLAG)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
    log(f"push-to-talk on {KEY_NAME} for apps matching {APPS}")
    try:
        loop(sel, devices, held, streams, pw, pw_retry, paused)
    finally:
        # stopped (logout, systemctl stop/disable): never leave the app's mic muted behind
        set_mute(streams, False)


def loop(sel, devices, held, streams, pw, pw_retry, paused):
    rejected = set()   # readable devices without the PTT key: not reopened every tick
    while True:
        # hotplug: watch every readable mouse that has the PTT key
        paths = list_devices()
        rejected &= set(paths)   # event numbers are reused after an unplug
        for path in paths:
            if path in devices or path in rejected:
                continue
            try:
                dev = InputDevice(path)
            except OSError:
                continue
            if KEY in dev.capabilities().get(ecodes.EV_KEY, []):
                sel.register(dev, selectors.EVENT_READ, "input")
                devices[path] = dev
                log(f"watching {dev.name} ({path})")
            else:
                rejected.add(path)
                dev.close()

        # (re)start the PipeWire watcher (session start, pipewire restart)
        if pw is None and time.monotonic() >= pw_retry:
            try:
                pw = PipeWireWatch()
                sel.register(pw, selectors.EVENT_READ, "pw")
            except OSError:
                pw_retry = time.monotonic() + 5

        # pause/resume from ptt-toggle
        now_paused = os.path.exists(OFF_FLAG)
        if now_paused != paused:
            paused = now_paused
            set_mute(streams, not paused and not held)
            log("paused" if paused else "resumed")

        for key, _ in sel.select(timeout=TICK_S):
            if key.data == "pw":
                try:
                    ops = pw.read()
                except EOFError:
                    sel.unregister(pw)
                    pw, pw_retry = None, time.monotonic() + 2
                    streams.clear()
                    continue
                new = set()
                for op, nid in ops:
                    if op == "add" and nid not in streams:
                        streams.add(nid)
                        new.add(nid)
                    elif op == "del":
                        streams.discard(nid)
                        new.discard(nid)
                if new:
                    log(f"ptt streams: {sorted(streams)}")
                    # always set the state explicitly: a new stream may arrive muted (a
                    # previous session) while paused or while the button is held
                    set_mute(new, not paused and not held)
                continue
            dev = key.fileobj
            try:
                events = list(dev.read())
            except OSError:  # unplugged
                sel.unregister(dev)
                devices.pop(dev.path, None)
                was_held = bool(held)
                held.discard(dev.path)
                log(f"lost {dev.path}")
                if was_held and not held and not paused:  # unplugged mid-press: close the mic
                    set_mute(streams, True)
                continue
            for ev in events:
                if ev.type != ecodes.EV_KEY or ev.code != KEY or ev.value == 2:
                    continue
                was_held = bool(held)
                (held.add if ev.value else held.discard)(dev.path)
                if bool(held) != was_held and not paused:
                    set_mute(streams, not held)


if __name__ == "__main__":
    main()
EOF
  cat > /mnt/usr/local/bin/ptt-toggle <<'EOF'
#!/bin/sh
# Pause/resume push-to-talk. Paused: Discord's mic always on. Resumed: muted until the button is held.
flag="${XDG_RUNTIME_DIR:?}/ptt-off"
if [ -e "$flag" ]; then
    rm -f "$flag"
    echo "push-to-talk ON (Discord mic muted until the button is held)"
else
    : > "$flag"
    echo "push-to-talk PAUSED (Discord mic always on)"
fi
pkill -RTMIN+8 -x waybar 2>/dev/null || true
EOF
  chmod 755 /mnt/usr/local/bin/ptt-daemon /mnt/usr/local/bin/ptt-toggle
  chroot_run "python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' /usr/local/bin/ptt-daemon"

  mkdir -p /mnt/etc/systemd/user
  cat > /mnt/etc/systemd/user/ptt.service <<'EOF'
[Unit]
Description=Push-to-talk for Discord: its mic is unmuted only while the mouse side button is held
After=pipewire.socket

[Service]
# First mouse side button. Other buttons: BTN_EXTRA, BTN_FORWARD, BTN_BACK, BTN_MIDDLE...
# Find yours with: sudo python -m evdev.evtest
Environment=PTT_KEY=BTN_SIDE
# Apps whose mic goes through push-to-talk (matched in the app/binary name, comma-separated)
Environment=PTT_APPS=discord,vesktop
ExecStart=/usr/bin/python3 /usr/local/bin/ptt-daemon
Restart=on-failure
RestartSec=2

[Install]
WantedBy=default.target
EOF

  # WirePlumber restores each app's last mute state when its stream reappears; for PTT apps
  # that state is whatever the daemon set last, and restoring it races with the daemon.
  # Keep this match in step with PTT_APPS.
  mkdir -p /mnt/etc/wireplumber/wireplumber.conf.d
  cat > /mnt/etc/wireplumber/wireplumber.conf.d/50-ptt-no-restore.conf <<'EOF'
# push-to-talk owns the mute state of these apps' mic streams (see ptt.service)
stream.rules = [
  {
    matches = [
      { application.name = "~.*([Dd]iscord|[Vv]esktop).*" }
      { application.process.binary = "~.*([Dd]iscord|[Vv]esktop).*" }
    ]
    actions = { update-props = { state.restore-props = false } }
  }
]
EOF

  # Let the user logged in at the seat read MICE only (never keyboards), so ptt runs unprivileged
  mkdir -p /mnt/etc/udev/rules.d
  cat > /mnt/etc/udev/rules.d/70-ptt-mouse-uaccess.rules <<'EOF'
SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_INPUT_MOUSE}=="1", ENV{ID_INPUT_KEYBOARD}!="1", TAG+="uaccess"
EOF

  # niri: swallow the side button (no browser "Back" while talking) + toggle bind
  patch_file "$HOME_DIR/.config/niri/config.kdl" '0,/^binds {/s//binds {\n    \/\/ Push-to-talk: the side button is read by ptt.service; this keeps apps from seeing it as "Back".\n    MouseBack { spawn "true"; }\n    Mod+Shift+M hotkey-overlay-title="Pause\/resume push-to-talk" { spawn "ptt-toggle"; }\n/'
}

install_aur_apps() {
  # makepkg never runs as root: the build runs as the user, allowed to call ONLY pacman
  # without a password, and only during this step. Not fatal: if the AUR is down the system
  # still works and the warning says what to run later.
  log "AUR: paru + Ladybird"
  echo "$INSTALL_USER ALL=(root) NOPASSWD: /usr/bin/pacman" > /mnt/etc/sudoers.d/99-install-aur
  chmod 0440 /mnt/etc/sudoers.d/99-install-aur
  if arch-chroot /mnt sudo -u "$INSTALL_USER" -H env KEY="$LADYBIRD_KEY" bash -euo pipefail -c '
      cd "$(mktemp -d)"
      git clone --depth 1 https://aur.archlinux.org/paru-bin.git
      (cd paru-bin && makepkg -si --noconfirm)
      curl -fsSL https://apt.ladybird.org/ladybird.asc | gpg --batch --import
      gpg --batch --list-keys "$KEY" >/dev/null
      paru -S --noconfirm --skipreview ladybird-bin
      gpgconf --kill all
      rm -rf ~/.cache/paru "$PWD"'; then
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
    echo "WARNING: AUR step failed; after the first login run: paru -S ladybird-bin (or rerun the paru-bin build)"
  fi
  arch-chroot /mnt sudo -u "$INSTALL_USER" gpgconf --kill all 2>/dev/null || true
  rm -f /mnt/etc/sudoers.d/99-install-aur
}

# Claude Code from the official native installer (self-updating, ~/.local/bin/claude).
# Its config lives in ~/.ai/claude (CLAUDE_CONFIG_DIR) instead of ~/.claude. Login is done on
# the first `claude` run. Not fatal, like the AUR step.
install_claude_code() {
  log "Claude Code (config in ~/.ai/claude)"
  local cfg_rel=.ai/claude
  mkdir -p "$HOME_DIR/$cfg_rel" "$HOME_DIR/.config/fish/conf.d" "$HOME_DIR/.config/environment.d"
  cat > "$HOME_DIR/$cfg_rel/settings.json" <<'EOF'
{
  "model": "opus",
  "theme": "dark",
  "tui": "fullscreen"
}
EOF
  # Every place claude can be started from must see the same config dir: fish (terminals, tty,
  # ssh), the niri session (apps spawned by the compositor) and the bash fallback.
  cat > "$HOME_DIR/.config/fish/conf.d/claude.fish" <<EOF
set -gx CLAUDE_CONFIG_DIR \$HOME/$cfg_rel
fish_add_path -g \$HOME/.local/bin
EOF
  printf 'CLAUDE_CONFIG_DIR=${HOME}/%s\nPATH=${HOME}/.local/bin:${PATH}\n' "$cfg_rel" \
    > "$HOME_DIR/.config/environment.d/50-claude.conf"
  printf '\nexport CLAUDE_CONFIG_DIR="$HOME/%s"\nexport PATH="$HOME/.local/bin:$PATH"\n' "$cfg_rel" \
    >> "$HOME_DIR/.bashrc"
  chown_home

  if ! arch-chroot /mnt sudo -u "$INSTALL_USER" -H \
      env CLAUDE_CONFIG_DIR="/home/$INSTALL_USER/$cfg_rel" bash -euo pipefail -c '
        curl -fsSL https://claude.ai/install.sh | bash
        # the bootstrap script always downloads into ~/.claude/downloads; drop the empty leftover
        rmdir ~/.claude/downloads ~/.claude 2>/dev/null || true
        test -x ~/.local/bin/claude && ~/.local/bin/claude --version'; then
    echo "WARNING: Claude Code install failed; after the first login run: curl -fsSL https://claude.ai/install.sh | bash"
  fi
}

# Waybar "upd N" / "sec N": pending updates (pacman, AUR, Flatpak) and how many fix a known CVE
# (arch-audit). Hidden when everything is up to date; clicking runs sys-upgrade in foot.
install_update_tools() {
  log "Update notifier (waybar) + Flatpak auto-update"
  cat > /mnt/usr/local/bin/sys-updates <<'EOF'
#!/bin/sh
# waybar module (JSON): pending updates and security fixes; empty text hides the module
repo=$(checkupdates 2>/dev/null | wc -l)
aur=0; command -v paru >/dev/null && aur=$(paru -Qua 2>/dev/null | wc -l)
flat=$(flatpak remote-ls --updates --system --columns=application 2>/dev/null | wc -l)
sec_list=$(arch-audit -u -q 2>/dev/null | tr '\n' ' ')
sec=$(printf '%s' "$sec_list" | wc -w)
total=$((repo + aur + flat))
if [ "$total" -eq 0 ] && [ "$sec" -eq 0 ]; then echo '{"text": ""}'; exit 0; fi
text="upd $total"; class=updates
if [ "$sec" -gt 0 ]; then text="$text sec $sec"; class=security; fi
tip="pacman $repo, AUR $aur, flatpak $flat"
[ "$sec" -gt 0 ] && tip="$tip\\nCVE fixed by updating: $sec_list"
printf '{"text": "%s", "class": "%s", "tooltip": "%s"}\n' "$text" "$class" "$tip"
EOF
  cat > /mnt/usr/local/bin/sys-upgrade <<'EOF'
#!/bin/sh
# Updates everything: repos + AUR (paru), then Flatpak; refreshes the waybar module
if command -v paru >/dev/null; then paru -Syu; else sudo pacman -Syu; fi
flatpak update
pkill -RTMIN+9 -x waybar 2>/dev/null
printf '\nDone. Press Enter to close.'; read -r _
EOF
  chmod 755 /mnt/usr/local/bin/sys-updates /mnt/usr/local/bin/sys-upgrade

  # Flatpak apps are sandboxed and Flathub builds are reviewed: update them daily, unattended
  cat > /mnt/etc/systemd/system/flatpak-update.service <<'EOF'
[Unit]
Description=Update Flatpak apps and runtimes
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/bin/flatpak update --system --noninteractive -y
ExecStart=/usr/bin/flatpak uninstall --system --unused --noninteractive -y
EOF
  cat > /mnt/etc/systemd/system/flatpak-update.timer <<'EOF'
[Unit]
Description=Daily Flatpak update

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
EOF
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
  # Discord gets the Wayland socket (its native Wayland flags: see configure_desktop)
  chroot_run "flatpak override --system --socket=wayland com.discordapp.Discord"
}

# snapper, configured last so the install itself leaves no snapshots behind; one baseline each.
#   root: pre/post pair per pacman transaction (snap-pac), last 10 kept, no timeline
#   home: hourly timeline, 6 hourly + 7 daily kept; the user lists/restores own files without sudo
# The kernel lives on the ESP (FAT32), outside every snapshot: see the README before a rollback.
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

  # rollback-root N: root snapshot N becomes / from the next boot (kernel included: /boot is in
  # the snapshot). Works from the running system or from a snapshot booted in the GRUB menu.
  cat > /mnt/usr/local/bin/rollback-root <<'EOF'
#!/bin/sh
# rollback-root N: makes root snapshot N (sudo snapper -c root list) the new / from the next boot.
# The current / is kept as @broken-<date>; delete it once everything works (command printed below).
set -eu
n=${1:?usage: rollback-root <snapshot number>   (list: sudo snapper -c root list)}
[ "$(id -u)" -eq 0 ] || exec sudo "$0" "$@"
dev=$(findmnt -no SOURCE /.snapshots | sed 's/\[.*//')
top=$(mktemp -d)
mount -o subvol=/ "$dev" "$top"
trap 'umount "$top"; rmdir "$top"' EXIT
[ -d "$top/@snapshots/$n/snapshot" ] || { echo "no root snapshot $n" >&2; exit 1; }
stamp=$(date +%Y%m%d-%H%M%S)
mv "$top/@" "$top/@broken-$stamp"
btrfs subvolume snapshot "$top/@snapshots/$n/snapshot" "$top/@"
echo "Done: snapshot $n is / from the next boot; the old / is kept as @broken-$stamp. Reboot now."
echo "Once all is fine: sudo mount -o subvol=/ $dev /mnt && sudo btrfs subvolume delete /mnt/@broken-$stamp && sudo umount /mnt"
EOF
  chmod 755 /mnt/usr/local/bin/rollback-root

  # boot menu, now that grub-btrfs has snapshots to list
  chroot_run "grub-mkconfig -o /efi/grub/grub.cfg"
  require /mnt/efi/grub/grub.cfg "arch-recovery"
  require /mnt/efi/grub/grub-btrfs.cfg "fresh install"
}

enable_services() {
  log "Services"
  local services=(NetworkManager fstrim.timer systemd-timesyncd paccache.timer nftables
            systemd-oomd reflector.timer systemd-resolved flatpak-update.timer
            snapper-timeline.timer snapper-cleanup.timer btrfs-scrub@-.timer grub-btrfsd)
  if [[ -n $SSH_PUBKEY ]]; then services+=(sshd); fi
  chroot_run "systemctl enable ${services[*]}"
  # GNOME file indexer (comes with nautilus from the gnome portal): never run it
  chroot_run "systemctl --global mask localsearch-3.service localsearch-control-3.service localsearch-writeback-3.service"
  chroot_run "systemctl --global enable ptt.service"
  # Last step that touches /etc/resolv.conf: earlier steps need the live ISO's DNS in the chroot
  ln -sf ../run/systemd/resolve/stub-resolv.conf /mnt/etc/resolv.conf
}

finish() {
  log "Validating niri config"
  chroot_run "sudo -u $INSTALL_USER niri validate -c /home/$INSTALL_USER/.config/niri/config.kdl"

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

  configure_system
  configure_security
  configure_boot
  configure_memory

  create_user
  configure_shell
  configure_desktop
  configure_ssh
  setup_push_to_talk
  chown_home
  install_aur_apps
  install_claude_code
  install_flatpaks
  install_update_tools
  configure_snapshots

  enable_services
  finish
}

main "$@"
