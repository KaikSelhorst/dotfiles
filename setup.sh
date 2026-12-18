#!/usr/bin/env bash
# =============================================================================
# Applies these dotfiles: system/ -> /  and  home/ -> the user's home.
#   sudo ./setup.sh                       on the running system (user: whoever ran sudo)
#   setup.sh --root /mnt --user NAME      on a system being installed (arch-install does this)
#
# Plain copies, so it is safe to run again after editing the repo: files here overwrite the
# installed ones, files that exist only on the system are left alone. Then it checks the files
# that would break something (firewall, sudoers, niri config, ptt daemon) and reloads what it can.
# =============================================================================
set -Eeuo pipefail

ROOT=/
TARGET_USER="${SUDO_USER:-}"
DOTFILES="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '==> %s\n' "$*"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --root) ROOT=${2:?--root needs a directory}; shift 2 ;;
    --user) TARGET_USER=${2:?--user needs a name}; shift 2 ;;
    -h|--help) sed -n '3,5p' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
ROOT=${ROOT%/}
[[ $EUID -eq 0 ]] || die "run as root (sudo ./setup.sh)"
[[ -n $TARGET_USER ]] || die "no user: pass --user NAME (or run through sudo)"

# commands inside the target system (chroot while installing)
in_root() { if [[ -z $ROOT ]]; then bash -euo pipefail -c "$1"; else arch-chroot "$ROOT" /bin/bash -euo pipefail -c "$1"; fi; }

passwd_line=$(grep "^$TARGET_USER:" "$ROOT/etc/passwd") || die "user $TARGET_USER does not exist in $ROOT"
IFS=: read -r _ _ uid gid _ home_rel _ <<<"$passwd_line"
HOME_DIR="$ROOT$home_rel"
[[ -d $HOME_DIR ]] || die "$HOME_DIR does not exist"

# copy_tree <src> <dest> [uid:gid]: files keep 755 if executable here, sudoers.d gets 440, the
# rest 644. With an owner, the copied files and every directory created on the way get it.
copy_tree() {
  local src=$1 dest=$2 owner=${3:-} f rel target dir mode own=()
  if [[ -n $owner ]]; then own=(-o "${owner%:*}" -g "${owner#*:}"); fi
  while IFS= read -r -d '' f; do
    rel=${f#"$src"/}
    target="$dest/$rel"
    mode=644
    if [[ -x $f ]]; then mode=755; fi
    if [[ $rel == etc/sudoers.d/* ]]; then mode=440; fi
    dir=$(dirname "$target")
    if [[ -n $owner && ! -d $dir ]]; then
      mkdir -p "$dir"
      # hand the new directories (up to the home) to the user
      while [[ $dir != "$dest" ]]; do chown "$owner" "$dir"; dir=$(dirname "$dir"); done
    fi
    mkdir -p "$(dirname "$target")"
    install -m "$mode" "${own[@]}" "$f" "$target"
  done < <(find "$src" -type f -print0 | sort -z)
}

log "system/ -> ${ROOT:-/}"
copy_tree "$DOTFILES/system" "${ROOT:-}"
log "home/ -> $home_rel"
copy_tree "$DOTFILES/home" "$HOME_DIR" "$uid:$gid"

log "Checking"
in_root "nft -c -f /etc/nftables.conf"
in_root "visudo -c >/dev/null"
in_root "python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' /usr/local/bin/ptt-daemon"
in_root "python3 -c 'import json, sys; json.load(open(sys.argv[1]))' '$home_rel/.config/waybar/config.jsonc'"
in_root "sudo -u '$TARGET_USER' niri validate -c '$home_rel/.config/niri/config.kdl'"
[[ -x $ROOT/usr/lib/polkit-gnome/polkit-gnome-authentication-agent-1 ]] \
  || die "polkit agent missing (niri config starts it): pacman -S polkit-gnome"

log "Applying"
in_root "dconf update"
if [[ -z $ROOT ]]; then
  # running system: pick the changes up now (sysctl, udev rules, units, firewall)
  systemctl daemon-reload
  sysctl --system >/dev/null
  udevadm control --reload
  if systemctl is-active -q nftables; then systemctl reload nftables; fi
  echo "Done. Session-level changes (niri, waybar, fish, environment) apply at the next login."
fi
