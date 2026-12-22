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
# The XDG dirs kept in ~/.config/user-dirs.dirs (Documents, Downloads): xdg-user-dirs-update
# does not create them once that file exists. The ones set to "$HOME/" stay disabled.
sed -n 's|^XDG_[A-Z]*_DIR="$HOME/\(..*\)"$|\1|p' "$HOME_DIR/.config/user-dirs.dirs" | while read -r d; do
  [[ -d $HOME_DIR/$d ]] || install -d -o "$uid" -g "$gid" -m 755 "$HOME_DIR/$d"
done

# niri includes outputs.kdl: this machine's monitors, written by `monitors --apply` and never
# overwritten here. An empty one until then (niri's defaults: each monitor's preferred mode).
outs="$HOME_DIR/.config/niri/outputs.kdl"
if [[ ! -f $outs ]]; then
  printf '// Run `monitors --apply` in the niri session: native resolution at the highest refresh rate.\n' > "$outs"
  chown "$uid:$gid" "$outs"
fi

# Theme (`theme` command): ~/.config/themes/current links to the active one. A re-run keeps the
# user's choice; mono when there is none yet (or it no longer exists). Zed and swaylock read it
# through a link.
cur="$HOME_DIR/.config/themes/current"
if [[ ! -d $cur ]]; then ln -sfn mono "$cur"; chown -h "$uid:$gid" "$cur"; fi
[[ -d $HOME_DIR/.config/zed/themes ]] || install -d -o "$uid" -g "$gid" -m 755 "$HOME_DIR/.config/zed/themes"
ln -sfn ../../themes/current/zed.json "$HOME_DIR/.config/zed/themes/dotfiles.json"
chown -h "$uid:$gid" "$HOME_DIR/.config/zed/themes/dotfiles.json"
[[ -d $HOME_DIR/.config/swaylock ]] || install -d -o "$uid" -g "$gid" -m 755 "$HOME_DIR/.config/swaylock"
ln -sfn ../themes/current/swaylock "$HOME_DIR/.config/swaylock/config"
chown -h "$uid:$gid" "$HOME_DIR/.config/swaylock/config"

log "Checking"
in_root "nft -c -f /etc/nftables.conf"
in_root "visudo -c >/dev/null"
in_root "python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' /usr/local/bin/ptt-daemon"
in_root "sudo -u '$TARGET_USER' niri validate -c '$home_rel/.config/niri/config.kdl'"
in_root "python3 -c 'import ast, sys; ast.parse(open(sys.argv[1]).read())' /usr/local/bin/polkit-agent"
in_root "python3 -c 'import gi; gi.require_version(\"PolkitAgent\", \"1.0\"); from gi.repository import PolkitAgent'" \
  || die "polkit agent cannot load (niri config starts it): pacman -S python-gobject polkit"

log "Applying"
in_root "dconf update"
# user units of these dotfiles (system/etc/systemd/user), for every user
in_root "systemctl --global enable ptt.service sys-updates.timer >/dev/null 2>&1"
if [[ -z $ROOT ]]; then
  # running system: pick the changes up now (sysctl, udev rules, units, firewall)
  systemctl daemon-reload
  sysctl --system >/dev/null
  udevadm control --reload
  if systemctl is-active -q nftables; then systemctl reload nftables; fi
  echo "Done. Session-level changes (niri, the panel, fish, environment) apply at the next login."
fi
