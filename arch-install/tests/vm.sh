#!/usr/bin/env bash
# Test harness: runs install.sh ONLY inside a QEMU/KVM VM.
# Usage: tests/vm.sh live      -> boots the ISO (disk recreated), waits for SSH
#        tests/vm.sh install   -> live + runs install.sh --test + powers off
#        tests/vm.sh boot      -> boots the installed disk (no ISO)
#        tests/vm.sh validate  -> boots the installed disk and checks everything
#        tests/vm.sh all       -> install + validate, from scratch
#        tests/vm.sh quick     -> no reinstall: the installed disk gets this repo (setup.sh) and any
#                                 new package of install.sh, reboots, and runs every check but the
#                                 reboot ones (~5 min instead of ~12; install.sh itself is not run)
#        tests/vm.sh stop      -> shuts the VM down
set -euo pipefail

VMDIR="${VMDIR:-$HOME/arch-vm}"
ISO="${ISO:-}"   # empty = newest archlinux-*-x86_64.iso in $VMDIR/iso (see find_iso)
DISK_IMG="$VMDIR/disk.qcow2"
VARS="$VMDIR/OVMF_VARS.fd"
KEY="$VMDIR/ssh/id_ed25519"
SSH_PORT=2222
HTTP_PORT=8765
MON="$VMDIR/monitor.sock"
SERIAL_LOG="$VMDIR/serial.log"
PIDFILE="$VMDIR/qemu.pid"
# 3D GPU (virgl) for niri, drawn by the host GPU through WSLg: opens a QEMU window on the desktop.
# VM_GPU=none: plain virtio-vga, no window (niri then has no output: no screenshots of it).
VM_GPU="${VM_GPU:-$( [[ -n ${WAYLAND_DISPLAY:-}${DISPLAY:-} ]] && echo gl || echo none )}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"

# Test user (letters/digits only: typed on the console through QEMU sendkey)
TEST_USER=kaik
TEST_PASS=teste123

SSH_OPTS=(-i "$KEY" -p "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null
          -o LogLevel=ERROR -o ConnectTimeout=5 -o BatchMode=yes)

log() { printf '[vm %(%H:%M:%S)T] %s\n' -1 "$*"; }

write_seed() {
  mkdir -p "$VMDIR/seed"
  printf 'instance-id: archvm-%s\nlocal-hostname: archiso\n' "$(date +%s)" > "$VMDIR/seed/meta-data"
  cat > "$VMDIR/seed/user-data" <<EOS
#cloud-config
disable_root: false
users: []
write_files:
  - path: /root/.ssh/authorized_keys
    permissions: '0600'
    content: |
      $(cat "$KEY.pub")
EOS
  : > "$VMDIR/seed/vendor-data"
}

start_http() {
  pkill -f "http.server $HTTP_PORT" 2>/dev/null || true
  # fully detached: it must not hold this script's stdout (a `vm.sh live | tail` would never end)
  nohup python3 -m http.server "$HTTP_PORT" --bind 127.0.0.1 --directory "$VMDIR/seed" </dev/null >/dev/null 2>&1 &
  disown
}

qemu_run() { # extra args
  rm -f "$MON"
  : > "$SERIAL_LOG"
  sg kvm -c "$(printf '%q ' qemu-system-x86_64 \
    -name archvm -machine q35,accel=kvm -cpu host -smp 4 -m 6144 \
    -drive if=pflash,format=raw,readonly=on,file=/usr/share/OVMF/OVMF_CODE_4M.fd \
    -drive if=pflash,format=raw,file="$VARS" \
    -drive if=none,id=hd,file="$DISK_IMG",format=qcow2,discard=unmap \
    -device virtio-blk-pci,drive=hd,bootindex=1 \
    -netdev user,id=n0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22,hostfwd=tcp:127.0.0.1:2280-:8080 -device virtio-net-pci,netdev=n0 \
    $( [[ $VM_GPU == gl ]] && echo "-device virtio-vga-gl -display gtk,gl=on,show-menubar=off" || echo "-device virtio-vga -display none") \
    -audiodev none,id=snd0 -device ich9-intel-hda -device hda-duplex,audiodev=snd0 \
    -device qemu-xhci -device usb-kbd -device usb-tablet -device pcie-root-port,id=rp1,chassis=1,slot=1 -device virtio-mouse-pci,id=vmouse,bus=rp1 \
    -serial file:"$SERIAL_LOG" -monitor unix:"$MON",server,nowait -qmp unix:"$VMDIR/qmp.sock",server,nowait \
    -daemonize -pidfile "$PIDFILE" "$@")"
  grub_kick
}

# The QEMU window (WSLg) takes the keyboard focus when it opens: any key typed on the desktop then
# reaches the VM and stops GRUB's countdown, and the boot waits forever in the menu. So each time
# the firmware starts GRUB (serial log), press Enter on it: the default entry (or grub-reboot's
# one-shot entry) boots at once, countdown or not. Ends by itself with QEMU (tail --pid).
grub_kick() {
  ( tail --pid="$(cat "$PIDFILE")" -n +1 -F "$SERIAL_LOG" 2>/dev/null | while IFS= read -r line; do
      [[ $line == *'starting Boot'*'"GRUB"'* ]] || continue
      sleep 2; monitor "sendkey ret" >/dev/null 2>&1 || true
    done ) </dev/null >/dev/null 2>&1 &
  disown
}

wait_ssh() { # user timeout
  local user=$1 t=${2:-300} i
  for ((i=0; i<t; i+=5)); do
    if ssh "${SSH_OPTS[@]}" "$user@127.0.0.1" true 2>/dev/null; then return 0; fi
    sleep 5
  done
  log "timeout waiting for SSH ($user)"; return 1
}

# Helpers every script run on the installed system gets (vm_ssh as the test user):
#   S cmd...   sudo with the test password
#   session    loads the niri session's environment (Wayland, X11, D-Bus, niri IPC), for commands
#              that talk to the desktop: ssh logins do not have it
REMOTE_LIB=$(cat <<'EOS'
S() { printf '%s\n' "$TEST_PASS" | sudo -S -p '' "$@"; }
session() {
  local l
  while IFS= read -r l; do export "$l"; done < <(systemctl --user show-environment \
    | grep -E '^(WAYLAND_DISPLAY|DISPLAY|XDG_DATA_DIRS|DBUS_SESSION_BUS_ADDRESS)=')
  NIRI_SOCKET=$(ls /run/user/"$(id -u)"/niri.*.sock 2>/dev/null | head -n 1)
  export NIRI_SOCKET
}
EOS
)

# The user's login shell is fish: send the command to bash over stdin so checks use bash syntax
vm_ssh() {
  local user=$1; shift
  local prelude=""
  [[ $user == root ]] || prelude="TEST_PASS='$TEST_PASS'
$REMOTE_LIB"
  ssh "${SSH_OPTS[@]}" "$user@127.0.0.1" 'exec bash -s' <<<"$prelude
$*"
}
on_vm() { vm_ssh "$TEST_USER" "$@"; }

monitor() { # HMP command
  python3 - "$MON" "$*" <<'PY'
import socket, sys, time
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1])
time.sleep(0.2); s.recv(65536)
s.sendall((sys.argv[2] + "\n").encode()); time.sleep(0.5)
try:
    s.settimeout(1); print(s.recv(65536).decode(errors="replace"))
except Exception: pass
PY
}

type_text() { # types text on the graphical console via sendkey ([a-z0-9] only) + Enter
  local text=$1 c i
  for ((i=0; i<${#text}; i++)); do c=${text:i:1}; monitor "sendkey $c" >/dev/null; done
  monitor "sendkey ret" >/dev/null
}

screenshot() { # file.png
  monitor "screendump $1 -f png" >/dev/null
}

# niri's own screenshot of the session (QEMU's screendump has no surface to read with virgl),
# copied to $VMDIR/shots/<name>.png. Needs VM_GPU=gl: without a GPU niri has no output.
niri_shot() { # name
  on_vm 'session; rm -f ~/Documents/Screenshots/*.png
niri msg action screenshot-screen >/dev/null || exit 1
for i in $(seq 10); do f=$(ls ~/Documents/Screenshots/*.png 2>/dev/null | head -n 1); [ -n "$f" ] && break; sleep 1; done
[ -n "$f" ] && sleep 1 && base64 -w0 "$f"' | base64 -d > "$VMDIR/shots/$1.png"
  [[ $(head -c 8 "$VMDIR/shots/$1.png" | od -An -tx1 | tr -d ' ') == 89504e470d0a1a0a ]]
}

press_side() { # holds the virtio mouse side button for N seconds (the usb-tablet has no side buttons)
  local idx
  idx=$(monitor "info mice" | tr -d '\r' | grep -i virtio | grep -oE '#[[:space:]]*Mouse #?[0-9]+|Mouse #[0-9]+' | grep -oE '[0-9]+' | head -1)
  [[ -n $idx ]] && monitor "mouse_set $idx" >/dev/null
  python3 "$REPO/tests/qmp_button.py" "$VMDIR/qmp.sock" side "$1"
}

stop_vm() {
  if [[ -f $PIDFILE ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
    monitor quit >/dev/null 2>&1 || kill "$(cat "$PIDFILE")"
    sleep 2
  fi
  rm -f "$PIDFILE"
}

wait_poweroff() {
  local t=${1:-120} i
  for ((i=0; i<t; i+=2)); do
    [[ -f $PIDFILE ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null || { rm -f "$PIDFILE"; return 0; }
    sleep 2
  done
  return 1
}

# Newest ISO in $VMDIR/iso (dates in the name sort correctly), checked against sha256sums.txt
# from the same mirror when it is there
find_iso() {
  if [[ -z $ISO ]]; then
    ISO=$(find "$VMDIR/iso" -maxdepth 1 -name 'archlinux-*-x86_64.iso' 2>/dev/null | sort | tail -n 1)
  fi
  [[ -f $ISO ]] || { log "no Arch ISO in $VMDIR/iso: download archlinux-<date>-x86_64.iso + sha256sums.txt from a mirror"; return 1; }
  local sums="$(dirname "$ISO")/sha256sums.txt" name
  name=$(basename "$ISO")
  if [[ -f $sums ]] && grep -q " $name\$" "$sums"; then
    (cd "$(dirname "$ISO")" && grep " $name\$" sha256sums.txt | sha256sum -c --quiet) || { log "checksum mismatch: $ISO"; return 1; }
  else
    log "WARNING: $name not in sha256sums.txt, checksum not verified"
  fi
  log "ISO: $name"
}

cmd_live() {
  find_iso
  stop_vm
  rm -f "$DISK_IMG"; qemu-img create -q -f qcow2 "$DISK_IMG" 30G
  cp /usr/share/OVMF/OVMF_VARS_4M.fd "$VARS"
  write_seed; start_http
  log "booting ISO"
  qemu_run -drive if=none,id=cd,media=cdrom,readonly=on,file="$ISO" -device ide-cd,drive=cd,bootindex=0 \
    -smbios "type=1,serial=ds=nocloud;s=http://10.0.2.2:$HTTP_PORT/"
  wait_ssh root 300
  log "live ISO reachable over SSH"
}

cmd_install() {
  cmd_live
  # the whole dotfiles repo (install.sh applies ../setup.sh, ../system, ../home), without .git
  tar -C "$REPO/.." --exclude=.git -cz . | ssh "${SSH_OPTS[@]}" root@127.0.0.1 'rm -rf /root/dotfiles && mkdir /root/dotfiles && tar -xz -C /root/dotfiles'
  # no DISK: the disk menu (a wrong answer, then 1) through a pseudo-terminal (script), then
  # INSTALL_USER=http must be refused before anything touches the disk
  log "disk menu, then install.sh must refuse an existing system name (http) before touching the disk"
  if vm_ssh root 'printf "0\n1\n" | script -qec "INSTALL_USER=http INSTALL_HOSTNAME=arch USER_PASSWORD=x GIT_NAME= GIT_EMAIL= bash /root/dotfiles/arch-install/install.sh --test" /dev/null' >"$VMDIR/negative.log" 2>&1 \
      && ! grep -q "existing system user/group" "$VMDIR/negative.log"; then
    log "FAIL  install.sh accepted INSTALL_USER=http"; return 1
  elif ! grep -q "1) /dev/vda" "$VMDIR/negative.log" || ! grep -q "type a number from the list" "$VMDIR/negative.log" \
      || ! grep -q "existing system user/group" "$VMDIR/negative.log" || vm_ssh root 'lsblk -no NAME /dev/vda | grep -q vda1'; then
    log "FAIL  disk menu, wrong refusal or the disk was touched (see $VMDIR/negative.log)"; return 1
  else
    log "OK    disk menu lists /dev/vda (CD left out), re-asks on a bad answer; INSTALL_USER=http refused, disk untouched"
  fi
  log "running install.sh --test"
  set +e
  vm_ssh root "DISK=/dev/vda INSTALL_USER=$TEST_USER INSTALL_HOSTNAME=arch USER_PASSWORD=$TEST_PASS GIT_NAME=\"Test User\" GIT_EMAIL=test@example.com SSH_PUBKEY='$(cat "$KEY.pub")' bash /root/dotfiles/arch-install/install.sh --test"
  local rc=$?
  set -e
  vm_ssh root "cat /root/install.log" > "$VMDIR/install.log" 2>/dev/null || true
  log "install.sh exited with code $rc (log at $VMDIR/install.log)"
  vm_ssh root poweroff || true
  wait_poweroff 60 || stop_vm
  return $rc
}

cmd_boot() {
  stop_vm
  log "booting installed disk"
  qemu_run
  wait_ssh "$TEST_USER" 240
  log "installed system reachable over SSH (user $TEST_USER)"
}


# ---------------------------------------------------------------- validation checks
# check <description> <command...>: logs OK/FAIL, never aborts (FAIL is returned at the end)
check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then log "OK    $d"; else log "FAIL  $d"; FAIL=1; fi; }

# boot, tty1 login, niri
check_session() {
  check "unattended boot / system running" on_vm 'systemctl is-system-running --wait | grep -qx running'
  log "logging in on tty1 via virtual keyboard"
  type_text "$TEST_USER"; sleep 2; type_text "$TEST_PASS"; sleep 12
  if [[ $VM_GPU == none ]]; then screenshot "$VMDIR/shots/validate-tty1.png"; fi
  check "tty1 login created a session" on_vm 'loginctl list-sessions --no-legend | grep -q tty1'
  check "niri.service active" on_vm 'systemctl --user is-active -q niri.service'
  check "niri process" on_vm 'pgrep -x niri'
  check "xwayland-satellite (X11 :0)" on_vm 'test -S /tmp/.X11-unix/X0'
  if [[ $VM_GPU == gl ]]; then
    check "niri drives a monitor (virgl 3D GPU)" on_vm 'session; niri msg outputs | grep -q "Current mode"'
    sleep 3
    check "niri screenshot of the session -> shots/validate-niri.png" niri_shot validate-niri
  else
    log "SKIP  niri monitor and screenshot: VM_GPU=none"
  fi
}

# pipewire stack
check_audio() {
  # pipewire is socket-activated: a client (wpctl) starts the service, like Discord would
  check "socket activates pipewire (wpctl client)" on_vm 'wpctl status'
  sleep 3
  check "pipewire active" on_vm 'systemctl --user is-active -q pipewire.service'
  check "wireplumber active" on_vm 'systemctl --user is-active -q wireplumber.service'
  check "pipewire-pulse active" on_vm 'systemctl --user is-active -q pipewire-pulse.socket'
  check "audio sink detected" on_vm 'wpctl status | grep -A3 Sinks | grep -q "\["'
  check "no rtkit errors" on_vm '! journalctl -b --no-pager | grep -q "RTKit error"'
}

# locale, git, fish, mise
check_shell_dev() {
  check "locale en_US + us keyboard (console, X11)" on_vm '
      localectl | grep -q "LANG=en_US.UTF-8" &&
      localectl | grep -q "VC Keymap: us" &&
      localectl | grep -q "X11 Layout: us"'
  check "niri xkb layout us" on_vm 'grep -q "layout \"us\"" ~/.config/niri/config.kdl'
  check "git + base-devel installed" on_vm 'pacman -Q git base-devel && command -v makepkg gcc make'
  check "git identity configured" on_vm '
      test "$(git config --global user.name)" = "Test User" &&
      test "$(git config --global user.email)" = test@example.com &&
      test "$(git config --global init.defaultBranch)" = main'
  check "login shell is fish" on_vm 'test "$(getent passwd "$USER" | cut -d: -f7)" = /usr/bin/fish && grep -qx /usr/bin/fish /etc/shells'
  check "fish config loads clean (z, fzf, eza/bat aliases)" on_vm '
      out=$(fish -i -c "functions -q z zi ls ll cat fzf_key_bindings; and echo ok" 2>&1) &&
      test "$out" = ok'
  check "fish prompt shows git branch" on_vm 'mkdir -p /tmp/g && cd /tmp/g && git init -q && fish -i -c "fish_prompt" 2>/dev/null | grep -q main'
  check "fish: minimal monochrome prompt (dir, branch, ›; exit code only on failure)" on_vm '
      p=$(cd /tmp/g && fish -i -c "fish_prompt" 2>/dev/null | sed "s/\x1b\[[0-9;]*m//g") &&
      test "$p" = "/t/g main › " &&
      f=$(cd /tmp/g && fish -i -c "false; fish_prompt" 2>/dev/null | sed "s/\x1b\[[0-9;]*m//g") &&
      test "$f" = "/t/g main 1 › " &&
      test "$(fish -i -c "echo \$fish_color_error" 2>/dev/null)" = "f5f5f5 --underline"'
  check "mise installed and activated in fish" on_vm 'mise --version && test "$(fish -i -c "echo \$MISE_SHELL" 2>/dev/null)" = fish'
  check "eza, bat, fzf, zoxide installed" on_vm 'pacman -Q fish fzf zoxide eza bat'
  check "EDITOR=nano in the login env, git uses it" on_vm 'test "$EDITOR" = nano && test "$VISUAL" = nano && test "$(git var GIT_EDITOR)" = nano'
  check "sudo default editor is nano (visudo/sudoedit)" on_vm 'S sudo -l | grep -q "editor=/usr/bin/nano"'
  check "claude code installed, runs from fish" on_vm 'test -x ~/.local/bin/claude && fish -c "claude --version"'
  check "claude config dir is ~/.ai/claude (fish + niri session)" on_vm '
      test "$(fish -c "echo \$CLAUDE_CONFIG_DIR")" = "$HOME/.ai/claude" &&
      systemctl --user show-environment | grep -qx "CLAUDE_CONFIG_DIR=$HOME/.ai/claude"'
  check "claude settings in ~/.ai/claude, nothing in ~/.claude" on_vm '
      python3 -c "import json,os;assert json.load(open(os.path.expanduser(\"~/.ai/claude/settings.json\")))[\"model\"]==\"opus\"" &&
      test -O ~/.ai/claude/settings.json &&
      test ! -e ~/.claude &&
      test ! -e ~/.claude.json'
  check "archives: zip/unzip and 7z round-trip" on_vm '
      d=$(mktemp -d) &&
      cd "$d" &&
      echo hi > a.txt &&
      zip -q t.zip a.txt &&
      7z a -bso0 t.7z a.txt &&
      rm a.txt &&
      unzip -q t.zip &&
      grep -qx hi a.txt &&
      rm a.txt &&
      7z x -bso0 t.7z &&
      grep -qx hi a.txt &&
      cd / &&
      rm -rf "$d"'
  check "man + less work (MANPAGER via bat)" on_vm 'pacman -Q less man-db man-pages && man -w ls && echo x | less -F >/dev/null'
}

# only Discord's mic stream is gated by BTN_SIDE (virtio mouse); fake apps via pw-record
check_push_to_talk() {
  on_vm 'cat > /tmp/mute_of <<"EOS"
#!/bin/bash
# prints MUTED/LIVE for the mic stream of application.name=$1
id=$(pw-dump | python3 -c "import json,sys
for o in json.load(sys.stdin):
    p=(o.get(\"info\") or {}).get(\"props\") or {}
    if p.get(\"media.class\")==\"Stream/Input/Audio\" and p.get(\"application.name\")==sys.argv[1]: print(o[\"id\"]); break" "$1")
[ -n "$id" ] || { echo NOSTREAM; exit 1; }
wpctl get-volume "$id" | grep -q MUTED && echo MUTED || echo LIVE
EOS
chmod +x /tmp/mute_of
setsid -f pw-record -P "{ application.name = \"Discord\" application.process.binary = \"Discord\" }" /tmp/discord.wav >/dev/null 2>&1
setsid -f pw-record -P "{ application.name = \"Google Chrome\" application.process.binary = \"chrome\" }" /tmp/meet.wav >/dev/null 2>&1
sleep 2'
  check "ptt.service active" on_vm 'systemctl --user is-active -q ptt.service'
  check "ptt watching a mouse" on_vm 'journalctl --user -u ptt -b --no-pager | grep -q watching'
  check "Discord mic muted at rest" on_vm 'test "$(/tmp/mute_of Discord)" = MUTED'
  check "Meet (Chrome) mic NOT muted" on_vm 'test "$(/tmp/mute_of "Google Chrome")" = LIVE'
  check "system mic NOT muted" on_vm '! wpctl get-volume @DEFAULT_AUDIO_SOURCE@ | grep -q MUTED'
  ( press_side 4 >/dev/null 2>&1 & )
  sleep 2
  check "Discord mic live while side button held" on_vm 'test "$(/tmp/mute_of Discord)" = LIVE'
  sleep 4
  check "Discord mic muted again after release" on_vm 'test "$(/tmp/mute_of Discord)" = MUTED'
  check "Meet still live after PTT use" on_vm 'test "$(/tmp/mute_of "Google Chrome")" = LIVE'
  check "ptt-toggle pauses (Discord mic on)" on_vm 'ptt-toggle >/dev/null; sleep 2; test "$(/tmp/mute_of Discord)" = LIVE'
  press_side 0.5 >/dev/null 2>&1; sleep 1
  check "paused: button does not mute Discord" on_vm 'test "$(/tmp/mute_of Discord)" = LIVE'
  check "ptt-toggle resumes (Discord muted)" on_vm 'ptt-toggle >/dev/null; sleep 2; test "$(/tmp/mute_of Discord)" = MUTED'
  # daemon stopped, Discord muted by hand and reopened: without the rule WirePlumber restores the mute
  check "wireplumber does not restore Discord mute state" on_vm 'systemctl --user stop ptt; sleep 1
id=$(/tmp/mute_of Discord >/dev/null; pw-dump | python3 -c "import json,sys
print(next(o[\"id\"] for o in json.load(sys.stdin) if ((o.get(\"info\") or {}).get(\"props\") or {}).get(\"application.name\")==\"Discord\" and o[\"info\"][\"props\"].get(\"media.class\")==\"Stream/Input/Audio\"))")
wpctl set-mute "$id" 1; sleep 1; pkill -f discord.wav; sleep 1
setsid -f pw-record -P "{ application.name = \"Discord\" application.process.binary = \"Discord\" }" /tmp/discord.wav >/dev/null 2>&1
sleep 2; r=$(/tmp/mute_of Discord); systemctl --user start ptt; sleep 3; test "$r" = LIVE && test "$(/tmp/mute_of Discord)" = MUTED'
  # Discord closed while muted, reopened with PTT paused: its mic must come up live
  check "paused + Discord reopened -> mic live (no stale mute)" on_vm 'ptt-toggle >/dev/null; pkill -f discord.wav; sleep 1
setsid -f pw-record -P "{ application.name = \"Discord\" application.process.binary = \"Discord\" }" /tmp/discord.wav >/dev/null 2>&1
sleep 3; r=$(/tmp/mute_of Discord); ptt-toggle >/dev/null; sleep 2; test "$r" = LIVE && test "$(/tmp/mute_of Discord)" = MUTED'
  check "stopping ptt.service unmutes Discord" on_vm '
      systemctl --user stop ptt;
      sleep 2;
      r=$(/tmp/mute_of Discord);
      systemctl --user start ptt;
      sleep 3;
      test "$r" = LIVE &&
      test "$(/tmp/mute_of Discord)" = MUTED'
  # mouse unplugged while the button is held: the mic must close again
  ( press_side 8 >/dev/null 2>&1 & )
  sleep 2
  check "unplug test: Discord live while held" on_vm 'test "$(/tmp/mute_of Discord)" = LIVE'
  monitor "device_del vmouse" >/dev/null
  sleep 8
  check "mouse unplugged mid-press -> Discord muted" on_vm 'journalctl --user -u ptt -b --no-pager | grep -q lost && test "$(/tmp/mute_of Discord)" = MUTED'
  monitor "device_add virtio-mouse-pci,id=vmouse,bus=rp1" >/dev/null
  sleep 4
  check "replugged mouse is watched again" on_vm 'journalctl --user -u ptt -b --no-pager | sed -n "/lost/,\$p" | grep -q "watching.*Virtio"'
  on_vm 'pkill -x pw-record' || true
  check "keyboards not readable by user" on_vm 'for d in /dev/input/by-path/*kbd*; do test -r "$(readlink -f "$d")" && exit 1; done; true'
  check "niri config: MouseBack swallowed + toggle bind, owned by user" on_vm '
      grep -q "MouseBack { spawn \"true\"; }" ~/.config/niri/config.kdl &&
      grep -q "Mod+Shift+M.*ptt-toggle" ~/.config/niri/config.kdl &&
      test -O ~/.config/niri/config.kdl'
}

# the admin password prompt end to end: a request (pkcheck, as an app would) opens fuzzel; Escape
# cancels it, a wrong password asks again, the right one authorizes. Last, since polkit then keeps
# the authorization for a few minutes (auth_admin_keep)
pk_request() { # starts an interactive polkit request on the VM; its exit code lands in /tmp/pk.rc
  on_vm 'rm -f /tmp/pk.rc
setsid -f sh -c "pkcheck --action-id org.freedesktop.systemd1.manage-units --process \$(pgrep -xo niri) --allow-user-interaction; echo \$? > /tmp/pk.rc" >/dev/null 2>&1' || true
  sleep 3
}
check_polkit_prompt() {
  pk_request
  check "polkit prompt: a request opens fuzzel (password mode)" on_vm 'pgrep -ax fuzzel | grep -q -- --password'
  monitor "sendkey esc" >/dev/null; sleep 3
  check "polkit prompt: Escape cancels (not authorized, prompt gone)" on_vm 'test -s /tmp/pk.rc && test "$(cat /tmp/pk.rc)" != 0 && ! pgrep -x fuzzel'
  # pam_faillock locks the account (sudo, swaylock too) after 3 failures: a cancel must not be one
  check "polkit prompt: cancelling (Escape, polkit timeout) is not a failed login (faillock clean)" on_vm 'test -z "$(S faillock --user "$USER" | tail -n +3)"'
  pk_request
  if [[ $VM_GPU == gl ]]; then check "screenshot of the password prompt -> shots/validate-polkit.png" niri_shot validate-polkit; fi
  type_text wrongpass; sleep 4
  check "polkit prompt: a wrong password asks again" on_vm 'pgrep -ax fuzzel | grep -q -- --password && test ! -e /tmp/pk.rc'
  type_text "$TEST_PASS"; sleep 4
  check "polkit prompt: the right password authorizes" on_vm 'test "$(cat /tmp/pk.rc)" = 0 && ! pgrep -x fuzzel'
  check "polkit prompt: success clears the wrong attempt (faillock clean)" on_vm 'test -z "$(S faillock --user "$USER" | tail -n +3)"'
}

panel_open() { on_vm 'session; niri msg layers | grep -q "Namespace: \"panel\""'; }
panel_closed() { ! panel_open; }

# status panel (eww, Mod+Space) and dark theme
check_desktop() {
  check "no bar: waybar not installed nor started" on_vm '! pacman -Q waybar && ! pgrep -x waybar'
  check "eww daemon started by niri (panel init), panel hidden at login" on_vm '
      pgrep -xo eww >/dev/null &&
      grep -qx "spawn-at-startup \"panel\" \"init\"" ~/.config/niri/config.kdl &&
      session && ! niri msg layers | grep -q "Namespace: \"panel\""'
  # eww starts the StatusNotifierWatcher only when a systray is built: panel init does it once
  check "tray alive while the panel is closed (StatusNotifierWatcher owned by eww)" on_vm '
      busctl --user status org.kde.StatusNotifierWatcher | grep -qx "Comm=eww"'
  if [[ $VM_GPU == gl ]]; then
    # the real key: Super+Space through the virtual keyboard
    monitor "sendkey meta_l-spc" >/dev/null; sleep 2
    check "Mod+Space opens the panel (layer surface on the focused output)" panel_open
    check "screenshot of the panel -> shots/validate-panel.png" niri_shot validate-panel
    monitor "sendkey meta_l-spc" >/dev/null; sleep 2
    check "Mod+Space again closes it" panel_closed
  else
    log "SKIP  Mod+Space opens/closes the panel: VM_GPU=none, niri has no monitor"
  fi
  # event driven: a line at once, then one only when something changes (idle: none)
  check "panel-status: a line at once, then only on changes (volume, pause flag), valid JSON" on_vm '
      session;
      v=$(wpctl get-volume @DEFAULT_AUDIO_SINK@ | cut -d" " -f2);
      rm -f "$XDG_RUNTIME_DIR/ptt-off";
      panel-status > /tmp/ps.out & p=$!;
      sleep 2; n0=$(wc -l < /tmp/ps.out);
      sleep 3; n1=$(wc -l < /tmp/ps.out);
      wpctl set-volume @DEFAULT_AUDIO_SINK@ 0.25; sleep 1;
      : > "$XDG_RUNTIME_DIR/ptt-off"; sleep 1;
      rm -f "$XDG_RUNTIME_DIR/ptt-off"; sleep 1;
      wpctl set-volume @DEFAULT_AUDIO_SINK@ "$v"; sleep 1;
      kill $p;
      test "$n0" -ge 1 && test "$n0" = "$n1" &&
      grep -q "\"vol\": 25," /tmp/ps.out &&
      grep -q "\"ptt_off\": true" /tmp/ps.out &&
      tail -n1 /tmp/ps.out | grep -q "\"ptt_off\": false" &&
      python3 -c "import json,sys;[json.loads(l) for l in open(sys.argv[1])]" /tmp/ps.out'
  check "panel-status: no process left once the panel is closed" on_vm 'session; panel open; sleep 2; pgrep -x panel-status >/dev/null && panel close && sleep 2 && ! pgrep -x panel-status'
  check "panel: calendar under the date, power row (lock, suspend, log out; reboot/power off armed by a first click)" on_vm '
      y=~/.config/eww/eww.yuck;
      grep -q ":reveal calendar" $y &&
      grep -q "swaylock -f" $y &&
      grep -q "systemctl suspend" $y &&
      grep -q "niri msg action quit" $y &&
      grep -q "\[ .\${confirm}. = reboot \] && systemctl reboot || eww update confirm=reboot" $y &&
      grep -q "\[ .\${confirm}. = poweroff \] && systemctl poweroff || eww update confirm=poweroff" $y &&
      grep -q "calendar=false confirm=\"\"" /usr/local/bin/panel'
  check "ptt-toggle notifies (no bar shows the state)" on_vm 'grep -q "notify-send" /usr/local/bin/ptt-toggle'
  # theme: a test theme (copy of mono, red focus ring) is switched to and back; configs follow the link
  check "theme: mono is current, lists themes, switches (niri, zed link) and back" on_vm '
      session;
      test "$(readlink ~/.config/themes/current)" = mono &&
      theme | grep -qx "\* mono" &&
      cp -r ~/.config/themes/mono ~/.config/themes/vmtest &&
      sed -i "s/#d4d4d4/#ff0000/" ~/.config/themes/vmtest/niri.kdl &&
      theme vmtest &&
      test "$(readlink ~/.config/themes/current)" = vmtest &&
      grep -q ff0000 ~/.config/themes/current/niri.kdl &&
      niri validate &&
      test -f ~/.config/zed/themes/dotfiles.json &&
      test "$(readlink -f ~/.config/gtk-4.0/gtk.css)" = "$HOME/.config/themes/vmtest/gtk.css" &&
      theme nosuch 2>/dev/null;
      r=$?;
      theme mono >/dev/null;
      rm -rf ~/.config/themes/vmtest;
      test $r -ne 0 &&
      test "$(readlink ~/.config/themes/current)" = mono &&
      pgrep -xo eww >/dev/null &&
      pgrep -x swaybg >/dev/null'
  check "GTK 4 (Nautilus, file chooser) in the theme: gtk.css linked, libadwaita colors set" on_vm '
      test "$(readlink -f ~/.config/gtk-4.0/gtk.css)" = "$HOME/.config/themes/mono/gtk.css" &&
      grep -q -- "--window-bg-color: #121212" ~/.config/gtk-4.0/gtk.css &&
      pacman -Q nautilus'
  check "monochrome theme: foot and fuzzel configs valid, GTK accent slate" on_vm '
      fuzzel --check-config &&
      foot --check-config &&
      gsettings get org.gnome.desktop.interface accent-color | grep -q slate'
  check "launcher hides dependency apps (lstopo, qv4l2, xgps, foot server/client)" on_vm 'for f in footclient foot-server lstopo qv4l2 qvidcap xgps xgpsspeed; do grep -qx NoDisplay=true ~/.local/share/applications/$f.desktop || exit 1; done'
  check "audio mixer: volume click opens wiremix floating, second click closes it" on_vm '
      session;
      niri msg action spawn -- audio-mixer;
      sleep 3;
      w=$(niri msg -j windows | python3 -c "import json,sys;print(sum(1 for w in json.load(sys.stdin) if w[\"app_id\"]==\"audio-mixer\" and w[\"is_floating\"]))");
      pgrep -x wiremix >/dev/null &&
      test "$w" = 1 &&
      niri msg action spawn -- audio-mixer &&
      sleep 2 &&
      ! pgrep -x wiremix'
  # the VM has no Vulkan device, so Zed itself is not started here; the real PC uses vulkan-radeon
  check "zed installed (zeditor), settings: Maple Mono NF, no telemetry, updates from pacman" on_vm '
      zeditor --version &&
      python3 -c "import json,sys;s=json.load(open(sys.argv[1]));assert s[\"buffer_font_family\"]==\"Maple Mono NF\" and s[\"auto_update\"] is False and s[\"telemetry\"]==dict(diagnostics=False,metrics=False)" ~/.config/zed/settings.json'
  check "monitors: lists the outputs, --apply writes outputs.kdl (native mode, best refresh), niri valid" on_vm '
      session;
      cp ~/.config/niri/outputs.kdl /tmp/outputs.kdl;
      monitors | grep -q "best" &&
      monitors --apply >/dev/null &&
      monitors --apply --no-vrr >/dev/null &&
      ! grep -q variable-refresh-rate ~/.config/niri/outputs.kdl &&
      monitors --apply >/dev/null &&
      grep -qE "^output \"[^\"]+\" \{" ~/.config/niri/outputs.kdl &&
      grep -qE "mode \"[0-9]+x[0-9]+@[0-9.]+\"" ~/.config/niri/outputs.kdl &&
      niri validate;
      r=$?;
      cp /tmp/outputs.kdl ~/.config/niri/outputs.kdl;
      niri msg action load-config-file;
      exit $r'
  check "zed does not wake Xwayland (zeditor wrapper drops DISPLAY; its terminal gets it back)" on_vm '
      test "$(command -v zeditor)" = /usr/local/bin/zeditor &&
      grep -q "exec env -u DISPLAY /usr/bin/zeditor" /usr/local/bin/zeditor &&
      python3 -c "import json,sys;assert json.load(open(sys.argv[1]))[\"terminal\"][\"env\"][\"DISPLAY\"]==\":0\"" ~/.config/zed/settings.json'
  check "dark theme: gsettings prefer-dark + Adwaita-dark" on_vm '
      gsettings get org.gnome.desktop.interface color-scheme | grep -q prefer-dark &&
      gsettings get org.gnome.desktop.interface gtk-theme | grep -q Adwaita-dark'
  check "dark theme: portal reports color-scheme=dark to apps" on_vm 'busctl --user call org.freedesktop.portal.Desktop /org/freedesktop/portal/desktop org.freedesktop.portal.Settings ReadOne ss org.freedesktop.appearance color-scheme | grep -qx "v u 1"'
  check "mako, wl-clipboard, libnotify installed, no polkit-gnome" on_vm 'pacman -Q mako wl-clipboard libnotify && ! pacman -Q polkit-gnome'
  # with an agent for niri's session, an interactive check waits for the password (timeout 124);
  # without one polkit answers at once "no agent is available" (rc 2)
  check "polkit agent (fuzzel) registered for the niri session" on_vm '
      pgrep -x polkit-agent &&
      journalctl --user -b -t polkit-agent --no-pager | grep -q "registered for session"'
  if [[ $VM_GPU == gl ]]; then
    # the prompt is a fuzzel window: it needs niri to have a monitor. polkit cancels the request
    # when pkcheck dies (timeout): the agent must close its prompt
    check "polkit request waits for the password; cancelled by polkit, the prompt closes" on_vm '
        { timeout 4 pkcheck --action-id org.freedesktop.systemd1.manage-units --process "$(pgrep -xo niri)" --allow-user-interaction; test $? -eq 124; } &&
        sleep 1 &&
        ! pgrep -x fuzzel'
    check_polkit_prompt
  else
    log "SKIP  polkit password prompt (fuzzel window): VM_GPU=none, niri has no monitor"
  fi
  check "notification reaches mako (D-Bus activated)" on_vm '
      notify-send -t 0 "vm-test" "hello" &&
      sleep 2 &&
      pgrep -x mako &&
      makoctl list | grep -q vm-test &&
      makoctl dismiss --all'
  check "Mod+N dismisses notifications" on_vm 'grep -q "Mod+N .*makoctl" ~/.config/niri/config.kdl'
  # wl-copy forks a server that keeps the clipboard: its output must not hold the ssh channel open
  check "wl-copy / wl-paste work in the session" on_vm 'session; echo vmclip | wl-copy >/dev/null 2>&1 && test "$(timeout 5 wl-paste)" = vmclip'
  # clipboard history: two copies stored by niri's watcher; `clipboard` opens fuzzel, the older one is
  # typed as the filter (virtual keyboard) + Enter, and it must be back in the clipboard
  on_vm 'session; echo vmhistone | wl-copy >/dev/null 2>&1; sleep 1; echo vmhisttwo | wl-copy >/dev/null 2>&1; sleep 1' || true
  check "clipboard history: niri's wl-paste watcher stores every copy (cliphist)" on_vm '
      pgrep -af "wl-paste --watch cliphist store" >/dev/null &&
      cliphist list | head -n 1 | grep -q vmhisttwo &&
      cliphist list | grep -q vmhistone'
  on_vm 'session; niri msg action spawn -- clipboard' || true
  sleep 2; type_text vmhistone; sleep 2
  check "clipboard: picking an entry in fuzzel copies it back" on_vm 'session; ! pgrep -x fuzzel >/dev/null && test "$(timeout 5 wl-paste)" = vmhistone'
  check "clipboard --wipe clears the history" on_vm 'clipboard --wipe >/dev/null && test -z "$(cliphist list)"'
  # lock screen: swaylock with the theme's config locks, and the user's password (typed on the
  # virtual keyboard) unlocks it
  on_vm 'session; niri msg action spawn -- swaylock -f' || true
  sleep 3
  check "swaylock locks with the theme's config (~/.config/swaylock/config -> mono)" on_vm '
      pgrep -x swaylock >/dev/null &&
      test "$(readlink -f ~/.config/swaylock/config)" = "$HOME/.config/themes/mono/swaylock"'
  type_text "$TEST_PASS"; sleep 3
  check "swaylock: the user's password unlocks" on_vm '! pgrep -x swaylock >/dev/null'
  check "Maple Mono NF: 16 styles installed from GitHub, with license" on_vm '
      test "$(ls /usr/share/fonts/MapleMono/*.ttf | wc -l)" -eq 16 &&
      test -f /usr/share/licenses/maple-mono/LICENSE.txt &&
      fc-list : family | grep -qx "Maple Mono NF"'
  check "Maple Mono NF is the default for every generic family" on_vm 'for f in monospace sans-serif serif system-ui; do test "$(fc-match -f "%{family[0]}" "$f")" = "Maple Mono NF" || exit 1; done'
  check "emoji: color font for emoji, text fonts keep digits and ©" on_vm 'for f in monospace sans-serif; do test "$(fc-match -f "%{family[0]}" "$f:charset=1f600")" = "Noto Color Emoji" && test "$(fc-match -f "%{family[0]}" "$f:charset=30 a9")" != "Noto Color Emoji" || exit 1; done'
  check "Maple Mono NF in GTK, foot, the panel and mako" on_vm '
      gsettings get org.gnome.desktop.interface font-name | grep -q "Maple Mono NF 11" &&
      gsettings get org.gnome.desktop.interface monospace-font-name | grep -q "Maple Mono NF" &&
      grep -qx "font=Maple Mono NF:size=11" ~/.config/foot/foot.ini &&
      grep -q "\"Maple Mono NF\"" ~/.config/eww/eww.scss &&
      grep -qx "font=Maple Mono NF 11" ~/.config/mako/config'
  # the tty login (PAM) unlocked the login keyring: a secret goes in and comes back without a prompt
  check "keyring unlocked at login: secret stored and read back, no prompt" on_vm '
      printf vm-secret | timeout 10 secret-tool store --label=vm-test vmtest key &&
      test "$(timeout 10 secret-tool lookup vmtest key)" = vm-secret &&
      test -f ~/.local/share/keyrings/login.keyring &&
      timeout 10 secret-tool clear vmtest key'
  check "SSH agent (gcr) in the session holds a key" on_vm '
      a=/run/user/$(id -u)/gcr/ssh;
      systemctl --user show-environment | grep -qx "SSH_AUTH_SOCK=$a" &&
      k=$(mktemp -u) &&
      ssh-keygen -q -t ed25519 -N "" -f "$k" &&
      SSH_AUTH_SOCK=$a ssh-add -q "$k" &&
      SSH_AUTH_SOCK=$a ssh-add -l | grep -q ED25519;
      r=$?;
      SSH_AUTH_SOCK=$a ssh-add -D -q 2>/dev/null;
      rm -f "$k" "$k.pub";
      exit $r'
  check "wallpaper: swaybg started by niri with the theme's image (mono)" on_vm '
      test -s ~/.config/themes/mono/wallpaper.jpg &&
      pgrep -ax swaybg | grep -q -- "-i $HOME/.config/themes/current/wallpaper.jpg"'
  check "wallpaper <image> switches to it and keeps a copy; --clear goes back to the theme's" on_vm '
      session;
      echo iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYGAAAAAEAAH2FzhVAAAAAElFTkSuQmCC | base64 -d > /tmp/w.png &&
      wallpaper /tmp/w.png &&
      sleep 1 &&
      cmp -s /tmp/w.png ~/.config/wallpaper &&
      pgrep -ax swaybg | grep -q -- "-i $HOME/.config/wallpaper" &&
      wallpaper --clear &&
      sleep 1 &&
      test ! -e ~/.config/wallpaper &&
      pgrep -ax swaybg | grep -q -- "-i $HOME/.config/themes/current/wallpaper.jpg"'
  check "CJK text has a font (Noto Sans CJK)" on_vm 'fc-match -f "%{family[0]}" "sans-serif:charset=3042" | grep -q "Noto Sans CJK"'
  check "cursor: macOS theme installed (apple_cursor, every cursor + license)" on_vm '
      test -s /usr/share/icons/macOS/cursors/left_ptr &&
      test -e /usr/share/icons/macOS/cursors/text &&
      test -e /usr/share/icons/macOS/cursors/pointer &&
      test -f /usr/share/icons/macOS/index.theme &&
      test -f /usr/share/licenses/apple-cursor/LICENSE'
  check "cursor: niri uses it and exports it to apps (XCURSOR_THEME=macOS, size 24)" on_vm '
      e=$(tr "\0" "\n" < /proc/$(pgrep -xo eww)/environ) &&
      grep -qx XCURSOR_THEME=macOS <<<"$e" &&
      grep -qx XCURSOR_SIZE=24 <<<"$e"'
  check "cursor: GTK (gsettings) and the X11 fallback point to macOS" on_vm '
      gsettings get org.gnome.desktop.interface cursor-theme | grep -qx ".macOS." &&
      test "$(gsettings get org.gnome.desktop.interface cursor-size)" = 24 &&
      grep -qx Inherits=macOS ~/.local/share/icons/default/index.theme'
  check "dark theme: Adwaita-dark exists for GTK 3" on_vm 'test -f /usr/share/themes/Adwaita-dark/gtk-3.0/gtk.css'
  check "dark theme: Qt uses gtk3 platform theme" on_vm 'systemctl --user show-environment | grep -qx QT_QPA_PLATFORMTHEME=gtk3'
}

# Flathub + Discord (Flatpak), daily auto-update
check_flatpak() {
  check "flathub remote (system) + Discord flatpak, no pacman discord" on_vm '
      flatpak remotes --system | grep -q "^flathub" &&
      flatpak info --system com.discordapp.Discord &&
      ! pacman -Q discord'
  check "Discord launcher visible to the session (fuzzel), host update skipped" on_vm '
      systemctl --user show-environment | grep -q "^XDG_DATA_DIRS=.*/var/lib/flatpak/exports/share" &&
      test -f /var/lib/flatpak/exports/share/applications/com.discordapp.Discord.desktop &&
      grep -q "\"SKIP_HOST_UPDATE\": true" ~/.var/app/com.discordapp.Discord/config/discord/settings.json'
  log "starting Discord (flatpak) in the niri session"
  on_vm 'session; setsid -f flatpak run com.discordapp.Discord >/tmp/discord.log 2>&1' || true
  sleep 25
  check "Discord flatpak starts and stays up (sandboxed)" on_vm 'flatpak ps --columns=application | grep -qx com.discordapp.Discord'
  # if it died: keep its output and the journal around it on the host (the VM's /tmp is a tmpfs)
  on_vm 'flatpak ps --columns=application | grep -qx com.discordapp.Discord' \
    || on_vm 'cat /tmp/discord.log; echo ---; journalctl -b --no-pager --since "-2min" | grep -iE "discord|flatpak|coredump|bwrap|zypak"' > "$VMDIR/discord-fail.log" 2>&1 || true
  check "Discord set up as a native Wayland client (flags + wayland socket)" on_vm '
      grep -qx -- "--ozone-platform=wayland" ~/.var/app/com.discordapp.Discord/config/discord-flags.conf &&
      flatpak override --system --show com.discordapp.Discord | grep -q "sockets=.*wayland"'
  if [[ $VM_GPU == gl ]]; then
    # the process that owns Discord's window in niri is Discord itself, not xwayland-satellite
    check "Discord window is a native Wayland client (not XWayland)" on_vm '
        session;
        pid=;
        for i in $(seq 30); do pid=$(niri msg --json windows | python3 -c "import json,sys;print(next((w[\"pid\"] for w in json.load(sys.stdin) if w.get(\"app_id\")==\"com.discordapp.Discord\"), \"\"))"); [ -n "$pid" ] && break; sleep 2; done;
        [ -n "$pid" ] &&
        ! grep -q xwayland "/proc/$pid/comm"'
    check "screenshot with Discord -> shots/validate-discord.png" niri_shot validate-discord
  else
    log "SKIP  Discord native Wayland window: VM_GPU=none (Chromium on Wayland waits for an output)"
  fi
  on_vm 'flatpak kill com.discordapp.Discord' || true
  check "flatpak-update.timer enabled, service runs clean" on_vm '
      systemctl is-enabled -q flatpak-update.timer &&
      S timeout 600 systemctl start flatpak-update.service &&
      test "$(systemctl show -P Result flatpak-update.service)" = success'
}

# updates notifier
check_updates_notifier() {
  check "arch-audit works" on_vm 'arch-audit >/dev/null; test $? -le 1'
  check "sys-updates prints JSON and caches it for the panel" on_vm '
      out=$(timeout 120 sys-updates) &&
      printf "%s" "$out" | python3 -c "import json,sys;d=json.load(sys.stdin);assert \"text\" in d" &&
      test "$(cat ~/.cache/sys-updates.json)" = "$out"'
  check "panel shows the cached count (upd/sec), click -> sys-upgrade" on_vm '
      cp ~/.cache/sys-updates.json /tmp/su.json &&
      printf "%s\n" "{\"text\": \"upd 3 sec 1\", \"class\": \"security\", \"tooltip\": \"x\"}" > ~/.cache/sys-updates.json &&
      timeout 3 panel-status | head -n1 | python3 -c "import json,sys;u=json.load(sys.stdin)[\"upd\"];assert u[\"text\"]==\"upd 3 sec 1\" and u[\"class\"]==\"security\"";
      r=$?;
      cp /tmp/su.json ~/.cache/sys-updates.json;
      test $r -eq 0 &&
      grep -q "sys-upgrade" ~/.config/eww/eww.yuck &&
      command -v sys-upgrade'
  check "sys-updates.timer enabled (hourly), service runs clean" on_vm '
      systemctl --user is-enabled -q sys-updates.timer &&
      systemctl --user is-active -q sys-updates.timer &&
      timeout 180 systemctl --user start sys-updates.service &&
      test "$(systemctl --user show -P Result sys-updates.service)" = success'
}

# Docker: no sudo, own subvolumes, containers reach the internet through the firewall
check_docker() {
  check "docker + compose + buildx installed, docker.socket enabled, user in docker group" on_vm '
      pacman -Q docker docker-compose docker-buildx &&
      systemctl is-enabled -q docker.socket &&
      id -nG | grep -qw docker'
  check "/var/lib/docker and /var/lib/containerd are their own subvolumes (out of snapshots)" on_vm '
      findmnt -no OPTIONS /var/lib/docker | grep -q "subvol=/@docker" &&
      findmnt -no OPTIONS /var/lib/containerd | grep -q "subvol=/@containerd" &&
      grep -q "subvol=/\?@docker" /etc/fstab'
  check "docker runs a container without sudo (socket-activated daemon)" on_vm '
      timeout 180 docker run --rm hello-world | grep -q "Hello from Docker"'
  check "container reaches the internet through the firewall (forward chain)" on_vm '
      timeout 180 docker run --rm alpine wget -q -O /dev/null https://archlinux.org'
  check "compose network (br-*) goes out too" on_vm '
      d=$(mktemp -d) &&
      printf "services:\n  t:\n    image: alpine\n    command: wget -q -O /dev/null https://archlinux.org\n" > $d/compose.yaml &&
      timeout 180 docker compose -f $d/compose.yaml run --rm t;
      r=$?;
      docker compose -f $d/compose.yaml down >/dev/null 2>&1;
      rm -rf $d;
      exit $r'
  check "published port answers on localhost, forward chain still drops by default" on_vm '
      docker run -d --rm --name vmweb -p 8088:80 alpine sh -c "while true; do printf \"HTTP/1.0 200 OK\r\n\r\nok\n\" | nc -l -p 80; done" >/dev/null &&
      sleep 2 &&
      curl -fsS --max-time 5 http://127.0.0.1:8088/ | grep -qx ok;
      r=$?;
      docker rm -f vmweb >/dev/null 2>&1;
      test $r -eq 0 &&
      S nft list chain inet filter forward | grep -q "policy drop"'
  check "docker images removed after the test" on_vm 'docker image prune -af >/dev/null && docker system df'
}

# paru + Ladybird
check_aur() {
  check "paru installed" on_vm 'paru --version'
  check "ladybird installed + default browser" on_vm '
      pacman -Q ladybird-bin qt6-wayland ffmpeg &&
      grep -q "x-scheme-handler/https=.*\.desktop" ~/.config/mimeapps.list &&
      test -e "/usr/share/applications/$(sed -n "s/^x-scheme-handler\/https=//p" ~/.config/mimeapps.list)"'
  check "eww (status panel) installed, Rust toolchain and cargo cache gone" on_vm '
      pacman -Q eww &&
      ! pacman -Q rust &&
      test ! -e ~/.cargo'
  check "temporary AUR sudo rule removed" on_vm 'S test ! -e /etc/sudoers.d/99-install-aur'
}

# reflector, oomd policy, zram, units
check_maintenance() {
  check "reflector.timer enabled" on_vm 'systemctl is-enabled -q reflector.timer && systemctl is-active -q reflector.timer'
  check "reflector.service refreshes the mirrorlist" on_vm '
      S timeout 180 systemctl start reflector.service &&
      grep -q "generated by Reflector" /etc/pacman.d/mirrorlist &&
      grep -q "^Server = https" /etc/pacman.d/mirrorlist'
  check "systemd-oomd active, swap + pressure rules on user sessions only" on_vm '
      systemctl is-active -q systemd-oomd &&
      u="user@$(id -u).service" &&
      oomctl | grep -A3 "Swap Monitored CGroups" | grep -q "$u" &&
      ! oomctl | grep -A3 "Swap Monitored CGroups" | grep -qx "[[:space:]]*Path: /" &&
      oomctl | grep -A6 "Memory Pressure Monitored CGroups" | grep -q "$u"'
  check "zram active" on_vm 'swapon --show | grep -q zram0'
  check "no failed units" on_vm 'test -z "$(systemctl --failed --no-legend)"'
}

# what install.sh optimized
check_install_tuning() {
  check "initramfs built only once" test "$(grep -ac 'Creating .*initcpio image' "$VMDIR/install.log")" -eq 1
  check "no sd-vconsole warning during install" bash -c "! grep -aq 'vconsole.conf\" not found' '$VMDIR/install.log'"
  check "no fallback image" on_vm 'S test ! -e /boot/initramfs-linux-fallback.img'
  check "amdgpu in initramfs" on_vm 'S lsinitcpio /boot/initramfs-linux.img | grep -q amdgpu.ko'
  check "lean firmware (no linux-firmware meta)" on_vm '! pacman -Q linux-firmware && pacman -Q linux-firmware-amdgpu'
  check "nowatchdog on cmdline" on_vm 'grep -q nowatchdog /proc/cmdline'
  check "sp5100_tco blacklisted" on_vm 'test -f /etc/modprobe.d/blacklist-watchdog.conf'
  check "GRUB menu hidden, 1 s timeout, in the generated config too" on_vm '
      grep -qx GRUB_TIMEOUT=1 /etc/default/grub &&
      grep -qx GRUB_TIMEOUT_STYLE=hidden /etc/default/grub &&
      S grep -q "set timeout_style=hidden" /efi/grub/grub.cfg'
  check "GRUB on the ESP (+ removable path), reinstalled on grub upgrades" on_vm '
      S test -f /efi/EFI/GRUB/grubx64.efi &&
      S test -f /efi/EFI/BOOT/BOOTX64.EFI &&
      S test -f /efi/grub/grub.cfg &&
      test -f /etc/pacman.d/hooks/95-grub-update.hook &&
      efibootmgr | grep -q GRUB'
  check "pipewire-alsa installed" on_vm 'pacman -Q pipewire-alsa'
  check "paccache.timer enabled" on_vm 'systemctl is-enabled -q paccache.timer'
  check "TRIM by btrfs (discard=async in fstab), no fstrim.timer" on_vm '
      findmnt -no OPTIONS / | grep -q discard=async &&
      grep -q "discard=async" /etc/fstab &&
      ! systemctl is-enabled -q fstrim.timer'
  check "session.slice (niri, PipeWire) weighted ahead of apps: CPU and IO 500" on_vm '
      test "$(systemctl --user show session.slice -p CPUWeight --value)" = 500 &&
      test "$(systemctl --user show session.slice -p IOWeight --value)" = 500 &&
      grep -q app.slice /proc/$(pgrep -xo eww)/cgroup'
  check "native daemons (src/): ptt-daemon and polkit-agent are ELF, under 8 MB RSS each, no pw-dump, no python-evdev" on_vm '
      for b in ptt-daemon polkit-agent; do
        test "$(head -c4 /usr/local/bin/$b | od -An -c | tr -d " ")" = "177ELF" || exit 1
        p=$(pgrep -xo "$b") || exit 1
        r=$(awk "/^VmRSS:/{print \$2}" /proc/$p/status); echo "$b ${r} kB"; test "$r" -lt 8192 || exit 1
      done
      ! pgrep -x pw-dump && ! pacman -Q python-evdev'
  check "makepkg builds with every core (MAKEFLAGS -j\$(nproc))" on_vm 'test "$(bash -c "source /etc/makepkg.conf; for f in /etc/makepkg.conf.d/*.conf; do source \$f; done; echo \$MAKEFLAGS")" = "-j$(nproc)"'
  check "makepkg: no debug packages (!debug), no *-debug installed" on_vm '
      test -z "$(pacman -Qq | grep -- "-debug$")" &&
      bash -c "source /etc/makepkg.conf; for f in /etc/makepkg.conf.d/*.conf; do source \$f; done; [[ \" \${OPTIONS[*]} \" == *\" !debug \"* ]]"'
  check "JACK through PipeWire (pipewire-jack, no jack2)" on_vm 'pacman -Q pipewire-jack && ! pacman -Q jack2'
  check "initramfs hooks: no keymap, no fsck" on_vm 'h=$(grep -h ^HOOKS /etc/mkinitcpio.conf.d/hooks.conf) && [[ $h != *keymap* && $h != *fsck* ]]'
  check "pacman cache empty after install" on_vm 'test -z "$(ls -A /var/cache/pacman/pkg)"'
  check "sudoers valid" on_vm 'S visudo -c'
  check "sshd: no passwords, no root" on_vm 'S /usr/bin/sshd -T | grep -qix "passwordauthentication no" && S /usr/bin/sshd -T | grep -qix "permitrootlogin no"'
  # the dotfiles copy in the home re-applies cleanly and changes nothing (idempotent)
  check "~/.dotfiles/setup.sh re-applies cleanly, installed files match the repo" on_vm '
      test -O ~/.dotfiles/setup.sh &&
      S ~/.dotfiles/setup.sh >/tmp/setup.log 2>&1 &&
      cd ~/.dotfiles/system &&
      for f in $(find . -type f); do S cmp -s "$f" "/${f#./}" || exit 1; done &&
      cd ~/.dotfiles/home &&
      for f in $(find . -type f); do cmp -s "$f" "$HOME/${f#./}" || exit 1; done &&
      test "$(S stat -c %a /etc/sudoers.d/10-wheel)" = 440 &&
      test -O ~/.config/niri/config.kdl &&
      S nft list chain inet filter input | grep -q "dport 22 accept"'
  check "install log is 600 and complete" on_vm 'S bash -c "test \$(stat -c %a /var/log/arch-install.log) = 600 && tail -n 3 /var/log/arch-install.log | grep -q \"Installation complete\""'
}

# btrfs layout, snapper, scrub
check_btrfs() {
  check "root is btrfs subvol @ with zstd, rootflags on cmdline" on_vm '
      test "$(findmnt -no FSTYPE /)" = btrfs &&
      findmnt -no OPTIONS / | grep -q "compress=zstd:1" &&
      findmnt -no OPTIONS / | grep -q "subvol=/@\(,\|$\)" &&
      grep -q "rootflags=subvol=@" /proc/cmdline'
  check "fstab mounts subvolumes by name (no subvolid)" on_vm '! grep -q subvolid= /etc/fstab && grep -q "subvol=/@home" /etc/fstab'
  check "subvolumes mounted (@home @log @pkg @flatpak @snapshots)" on_vm 'for m in /home:@home /var/log:@log /var/cache/pacman/pkg:@pkg /var/lib/flatpak:@flatpak /.snapshots:@snapshots; do findmnt -no OPTIONS "${m%%:*}" | grep -q "subvol=/${m#*:}\(,\|$\)" || exit 1; done'
  check "/boot is inside @ (kernel in snapshots), ESP on /efi" on_vm '
      findmnt -no SOURCE -T /boot | grep -q "\[/@\]$" &&
      test "$(findmnt -no FSTYPE /efi)" = vfat'
  check "~/.cache is its own subvolume (out of home snapshots)" on_vm 'S btrfs subvolume show "$HOME/.cache" >/dev/null && test -O "$HOME/.cache"'
  check "boot menu: recovery entry + snapshots (grub-btrfs), grub-btrfsd running" on_vm '
      S grep -q "arch-recovery" /efi/grub/grub.cfg &&
      S grep -q "fresh install" /efi/grub/grub-btrfs.cfg &&
      systemctl is-active -q grub-btrfsd'
  check "btrfs available at boot (built into the kernel or in the initramfs)" on_vm 'test "$(modinfo -n btrfs)" = "(builtin)" || S lsinitcpio /boot/initramfs-linux.img | grep -q "btrfs.ko"'
  check "grub-btrfs-overlayfs hook in the initramfs" on_vm 'S lsinitcpio /boot/initramfs-linux.img | grep -q "grub-btrfs-overlayfs"'
  check "snapper configs root + home, fresh-install baselines" on_vm '
      S snapper list-configs | grep -q "^root " &&
      S snapper list-configs | grep -q "^home " &&
      S snapper -c root list | grep -q "fresh install" &&
      snapper -c home list | grep -q "fresh install"'
  check "snap-pac: pacman transaction makes a pre/post pair" on_vm '
      S pacman -S --noconfirm tree >/dev/null &&
      S pacman -Rns --noconfirm tree >/dev/null &&
      test "$(S snapper -c root list | grep -c "tree")" -ge 2'
  check "home has only Documents and Downloads (other XDG dirs disabled, repo in ~/.dotfiles)" on_vm '
      for d in Desktop Pictures Videos Templates Public Projects Music dotfiles; do test ! -e ~/$d || exit 1; done &&
      test -d ~/Documents &&
      test -d ~/Downloads &&
      test "$(xdg-user-dir MUSIC)" = "$HOME/" &&
      test "$(xdg-user-dir PICTURES)" = "$HOME/" &&
      test -x ~/.dotfiles/setup.sh'
  check "user restores a deleted home file from a snapshot (no sudo)" on_vm '
      echo keep-me > ~/snaptest;
      n=$(snapper -c home create --print-number -d vm-test) &&
      rm ~/snaptest &&
      snapper -c home undochange "$n..0" "$HOME/snaptest" &&
      grep -qx keep-me ~/snaptest;
      r=$?;
      rm -f ~/snaptest;
      exit $r'
  check "snapper + scrub timers enabled" on_vm 'systemctl is-enabled -q snapper-timeline.timer snapper-cleanup.timer btrfs-scrub@-.timer'
  check "scrub finds no errors" on_vm 'S btrfs scrub start -B / | grep -qi "no errors found"'
}

# lock, firewall, sysctl, unused services
check_security() {
  check "swayidle running in session" on_vm 'pgrep -x swayidle'
  check "swaylock PAM file present" on_vm 'test -f /etc/pam.d/swaylock'
  check "Super+Alt+L bind -> swaylock" on_vm 'grep -q "Super+Alt+L.*spawn \"swaylock\" \"-f\"" ~/.config/niri/config.kdl'
  check "nftables loaded with policy drop" on_vm '
      systemctl is-enabled -q nftables &&
      test "$(systemctl show -P Result nftables)" = success &&
      S nft list chain inet filter input | grep -q "policy drop"'
  check "outbound network ok with firewall (https + pacman)" on_vm 'curl -fsS --max-time 15 -o /dev/null https://archlinux.org && S pacman -Sy >/dev/null'
  on_vm 'nohup python3 -m http.server 8080 >/dev/null 2>&1 & sleep 1; curl -fsS --max-time 3 -o /dev/null http://127.0.0.1:8080' >/dev/null 2>&1 || true
  check "port 8080 open locally (control)" on_vm 'curl -fsS --max-time 3 -o /dev/null http://127.0.0.1:8080'
  check "port 8080 blocked from outside" bash -c '! curl -fsS --max-time 5 -o /dev/null http://127.0.0.1:2280'
  on_vm 'pkill -f "http.server 8080"' || true
  check "sysctl kptr_restrict=2 and kexec off" on_vm '
      test "$(sysctl -n kernel.kptr_restrict)" = 2 &&
      test "$(sysctl -n kernel.kexec_load_disabled)" = 1 &&
      test "$(sysctl -n net.ipv4.conf.all.accept_redirects)" = 0'
  check "ksu without setuid" on_vm 'test ! -u /usr/bin/ksu'
  check "localsearch masked" on_vm 'test "$(systemctl --user is-enabled localsearch-3.service)" = masked'
  check "localsearch not running" on_vm '! pgrep -x localsearch-3'
  check "gtk portal present (gnome dependency)" on_vm 'pacman -Q xdg-desktop-portal-gtk'
  check "crash is logged but its core is not stored" on_vm '
      ulimit -c unlimited;
      bash -c "kill -SEGV \$\$";
      sleep 4;
      coredumpctl -q --no-pager info --since=-1min | grep -q "Storage: none" &&
      test -z "$(S ls -A /var/lib/systemd/coredump)"'
  check "resolv.conf -> resolved stub, router DNS unused" on_vm '
      readlink /etc/resolv.conf | grep -q stub-resolv.conf &&
      ! resolvectl dns | grep -q "10\.0\.2\.3"'
  check "DNS over TLS active and resolving" on_vm '
      resolvectl status | grep -q "+DNSOverTLS" &&
      resolvectl query --cache=no example.org >/dev/null &&
      ss -tnH state established "( dport = :853 )" | grep -q .'
}

# no errors beyond the known VM ones
check_journal() {
  log "journalctl -p 3 -b:"
  on_vm 'journalctl -p 3 -b --no-pager' | tee "$VMDIR/journal-p3.txt"
  # self-inflicted: the polkit check cancels its own password prompt, the coredump check
  # crashes a bash on purpose. gkr-pam at the tty login: PAM's auth step runs before the user
  # session (and the keyring daemon) exists; the session step starts it and unlocks the keyring
  # (the keyring check proves it)
  if grep -v -e '^-- ' -e 'TDX not supported' -e 'polkit-agent-helper-1\[[0-9]*\]: pam_unix(polkit-1:auth)' \
       -e 'login\[[0-9]*\]: gkr-pam: unable to locate daemon control file' \
       -e 'systemd-coredump\[[0-9]*\]: Process [0-9]* (bash) of user [0-9]* terminated abnormally without generating a coredump' \
       "$VMDIR/journal-p3.txt" | grep -q .; then
    log "FAIL  journal has errors beyond the known VM ones"; FAIL=1
  else log "OK    journal without relevant errors"; fi
}

# a leaking app (compressible data, ~100 MB/s, like real heaps) fills RAM + zram;
# oomd must kill it before the kernel OOM killer, and niri must survive
check_oomd_kill() {
  on_vm 'systemd-run --user --unit=hog -q python3 -c "
import os, time
a = []
while True:
    a.append(os.urandom(8 << 20) + bytes(24 << 20))
    time.sleep(0.3)
"' || true
  check "oomd kills a memory hog" on_vm '
      for i in $(seq 1 90); do systemctl --user is-active -q hog || break; sleep 2; done;
      ! systemctl --user is-active -q hog &&
      journalctl -b -u systemd-oomd --no-pager | grep -q "hog.service"'
  check "niri survives the hog" on_vm 'pgrep -x niri && systemctl --user is-active -q niri.service'
}

# one-shot GRUB entry (grubenv lives on the ESP, so GRUB can clear it after one boot)
reboot_to() {
  on_vm "S grub-reboot --boot-directory=/efi '$1' && (S systemctl reboot)" || true
  sleep 10
  wait_ssh "$TEST_USER" 240 || FAIL=1
}
plain_reboot() { on_vm '(S systemctl reboot)' || true; sleep 10; wait_ssh "$TEST_USER" 240 || FAIL=1; }

# grub-btrfs's first snapshot entry, as a one-shot entry with id test-snap (grub-reboot does not
# reliably walk into grub-btrfs's submenu, which is loaded with configfile)
add_snapshot_test_entry() {
  local b64
  b64=$(on_vm 'S cat /efi/grub/grub-btrfs.cfg' | python3 -c '
import base64, re, sys
t = sys.stdin.read()
m = re.search(r"^[ \t]*menuentry [^\n]*--class snapshots[^\n]*\{\n.*?^[ \t]*\}[ \t]*$", t, re.S | re.M)
block = re.sub(r"menuentry\s+\x27[^\x27]*\x27", "menuentry \x27test snapshot\x27", m.group(0), count=1)
block = re.sub(r"\$menuentry_id_option\s+\x27[^\x27]*\x27", "--id test-snap", block, count=1)
print(base64.b64encode(("#!/bin/sh\ncat <<\x27EOF\x27\n" + block + "\nEOF\n").encode()).decode())')
  on_vm "S sh -c 'echo $b64 | base64 -d > /etc/grub.d/17_test_snapshot && chmod 755 /etc/grub.d/17_test_snapshot && grub-mkconfig -o /efi/grub/grub.cfg >/dev/null 2>&1'"
}

# recovery entry, snapshot boot, rollback, emergency shell with root locked
check_reboots() {
  log "rebooting into the recovery entry (nomodeset)"
  reboot_to arch-recovery
  check "recovery boots with nomodeset" on_vm 'grep -q nomodeset /proc/cmdline && systemctl is-system-running --wait | grep -qx running'
  log "plain reboot: the one-shot entry must not stick"
  plain_reboot
  check "next boot is the default entry again" on_vm '! grep -q nomodeset /proc/cmdline && findmnt -no OPTIONS / | grep -q "subvol=/@\(,\|$\)"'

  log "booting a snapshot entry generated by grub-btrfs"
  if add_snapshot_test_entry; then reboot_to test-snap; else log "FAIL  could not add the snapshot test entry"; FAIL=1; fi
  # only systemd-remount-fs may fail there: it cannot apply fstab's btrfs options to an overlay
  check "snapshot boots (read-only + overlay), system up" on_vm '
      test "$(findmnt -no FSTYPE /)" = overlay &&
      grep -q "subvol=\"\?@snapshots/" /proc/cmdline &&
      st=$(systemctl is-system-running --wait);
      { [ "$st" = running ] || [ "$st" = degraded ]; } &&
      test -z "$(systemctl --failed --no-legend --plain | awk "{print \$1}" | grep -vx systemd-remount-fs.service)"'
  plain_reboot

  log "rollback-root: a snapshot becomes / from the next boot"
  local n
  n=$(on_vm 'S snapper -c root create --print-number -d rollback-test' | tr -dc 0-9)
  on_vm "S touch /etc/after-snapshot && S rollback-root $n" >/dev/null || FAIL=1
  plain_reboot
  check "rollback-root: / is snapshot $n (later file gone), old / kept as @broken-*" on_vm '
      test ! -e /etc/after-snapshot &&
      S btrfs subvolume list / | grep -q "@broken-" &&
      systemctl is-system-running --wait | grep -qx running'

  log "rebooting into emergency.target (locked root must still give a shell)"
  on_vm 'S sh -c "sed -e \"s/arch-recovery/test-emerg/\" -e \"s/recovery: nomodeset/test emergency/\" -e \"s/ nomodeset/ systemd.unit=emergency.target/\" /etc/grub.d/15_recovery_nomodeset > /etc/grub.d/16_test_emergency && chmod 755 /etc/grub.d/16_test_emergency && grub-mkconfig -o /efi/grub/grub.cfg >/dev/null 2>&1 && grub-reboot --boot-directory=/efi test-emerg && systemctl reboot"' || true
  local i
  for ((i=0; i<90; i+=3)); do grep -aqE "Press Enter for system maintenance|root account is locked" "$SERIAL_LOG" && break; sleep 3; done
  check "emergency shell reachable" grep -aq "Press Enter for system maintenance" "$SERIAL_LOG"
  check "no 'root account is locked'" bash -c "! grep -aq 'root account is locked' '$SERIAL_LOG'"
}

cmd_validate() { # boots the installed disk and checks the definition of done
  FAIL=0
  mkdir -p "$VMDIR/shots"
  cmd_boot
  check_session
  check_audio
  check_shell_dev
  check_push_to_talk
  check_desktop
  check_flatpak
  check_updates_notifier
  check_docker
  check_aur
  check_maintenance
  check_install_tuning
  check_btrfs
  check_security
  check_journal
  check_oomd_kill
  check_reboots
  stop_vm
  return $FAIL
}

# quick: for changes to the dotfiles (configs, scripts, themes) and package additions. Changes to
# install.sh's own steps (partitions, boot, users...) still need `all`.
cmd_quick() {
  FAIL=0
  mkdir -p "$VMDIR/shots"
  cmd_boot
  log "repo -> ~/.dotfiles, new packages, setup.sh"
  tar -C "$REPO/.." --exclude=.git -cz . | ssh "${SSH_OPTS[@]}" "$TEST_USER@127.0.0.1" 'rm -rf ~/.dotfiles && mkdir ~/.dotfiles && tar -xz -C ~/.dotfiles'
  local pkgs
  pkgs=$(bash -c 'eval "$(sed -n "/^PACKAGES=(/,/^)/p" "$1")"; echo "${PACKAGES[*]}"' _ "$REPO/install.sh")
  on_vm "S pacman -S --needed --noconfirm $pkgs >/dev/null" || { log "FAIL  installing the package list"; FAIL=1; }
  # install.sh leaves an empty package cache (checked); packages added here, and the ones later
  # checks of an earlier run installed, would fill it
  on_vm 'S sh -c "rm -rf /var/cache/pacman/pkg/*"' || true
  on_vm 'S ~/.dotfiles/setup.sh >/tmp/setup.log 2>&1' || { log "FAIL  setup.sh (see /tmp/setup.log on the VM)"; FAIL=1; }
  log "rebooting: the session starts with the new configs"
  plain_reboot
  check_session
  check_audio
  check_shell_dev
  check_push_to_talk
  check_desktop
  check_flatpak
  check_updates_notifier
  check_docker
  check_aur
  check_maintenance
  check_install_tuning
  check_btrfs
  check_security
  check_journal
  check_oomd_kill
  log "SKIP  reboot checks (recovery, snapshot boot, rollback, emergency): run all or reboots"
  stop_vm
  return $FAIL
}

case "${1:-}" in
  quick) cmd_quick ;;
  live) cmd_live ;;
  install) cmd_install ;;
  boot) cmd_boot ;;
  validate) cmd_validate ;;
  reboots) FAIL=0; cmd_boot; check_reboots; stop_vm; exit $FAIL ;;   # reboot checks only, on the installed disk
  all) cmd_install && cmd_validate ;;
  stop) stop_vm ;;
  ssh) shift; u=$1; shift; vm_ssh "$u" "$@" ;;
  mon) shift; monitor "$@" ;;
  type) shift; type_text "$1" ;;
  shot) shift; screenshot "$1" ;;
  *) echo "usage: $0 live|install|boot|validate|all|quick|reboots|stop|ssh <user> <cmd>|mon <hmp>|type <text>|shot <file.png>"; exit 2 ;;
esac
