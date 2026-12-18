#!/usr/bin/env bash
# Test harness: runs install.sh ONLY inside a QEMU/KVM VM.
# Usage: tests/vm.sh live      -> boots the ISO (disk recreated), waits for SSH
#        tests/vm.sh install   -> live + runs install.sh --test + powers off
#        tests/vm.sh boot      -> boots the installed disk (no ISO)
#        tests/vm.sh validate  -> boots the installed disk and checks everything
#        tests/vm.sh all       -> install + validate, from scratch
#        tests/vm.sh stop      -> shuts the VM down
set -euo pipefail

VMDIR="${VMDIR:-$HOME/arch-vm}"
ISO="$VMDIR/iso/archlinux-2026.12.01-x86_64.iso"
DISK_IMG="$VMDIR/disk.qcow2"
VARS="$VMDIR/OVMF_VARS.fd"
KEY="$VMDIR/ssh/id_ed25519"
SSH_PORT=2222
HTTP_PORT=8765
MON="$VMDIR/monitor.sock"
SERIAL_LOG="$VMDIR/serial.log"
PIDFILE="$VMDIR/qemu.pid"
REPO="$(cd "$(dirname "$0")/.." && pwd)"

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
  (cd "$VMDIR/seed" && nohup python3 -m http.server "$HTTP_PORT" --bind 127.0.0.1 >/dev/null 2>&1 &)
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
    -device virtio-vga -display none \
    -audiodev none,id=snd0 -device ich9-intel-hda -device hda-duplex,audiodev=snd0 \
    -device qemu-xhci -device usb-kbd -device usb-tablet -device virtio-mouse-pci,id=vmouse \
    -serial file:"$SERIAL_LOG" -monitor unix:"$MON",server,nowait -qmp unix:"$VMDIR/qmp.sock",server,nowait \
    -daemonize -pidfile "$PIDFILE" "$@")"
}

wait_ssh() { # user timeout
  local user=$1 t=${2:-300} i
  for ((i=0; i<t; i+=5)); do
    if ssh "${SSH_OPTS[@]}" "$user@127.0.0.1" true 2>/dev/null; then return 0; fi
    sleep 5
  done
  log "timeout waiting for SSH ($user)"; return 1
}

# The user's login shell is fish: send the command to bash over stdin so checks use bash syntax
vm_ssh() { local user=$1; shift; ssh "${SSH_OPTS[@]}" "$user@127.0.0.1" 'exec bash -s' <<<"$*"; }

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

cmd_live() {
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
  scp -q -i "$KEY" -P "$SSH_PORT" -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
    "$REPO/install.sh" root@127.0.0.1:/root/install.sh
  log "running install.sh --test"
  set +e
  vm_ssh root "DISK=/dev/vda INSTALL_USER=kaik INSTALL_HOSTNAME=arch USER_PASSWORD=teste123 GIT_NAME=\"Test User\" GIT_EMAIL=test@example.com SSH_PUBKEY='$(cat "$KEY.pub")' bash /root/install.sh --test"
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
  wait_ssh kaik 240
  log "installed system reachable over SSH (user kaik)"
}

cmd_validate() { # boots the installed disk and checks the definition of done
  local out="$VMDIR/shots" fail=0
  mkdir -p "$out"
  cmd_boot
  check() { local d=$1; shift; if "$@" >/dev/null 2>&1; then log "OK    $d"; else log "FAIL  $d"; fail=1; fi; }
  check "unattended boot / system running" vm_ssh kaik 'systemctl is-system-running --wait | grep -qx running'
  log "logging in on tty1 via virtual keyboard"
  type_text kaik; sleep 2; type_text teste123; sleep 12
  screenshot "$out/validate-tty1.png"
  check "tty1 login created a session" vm_ssh kaik 'loginctl list-sessions --no-legend | grep -q tty1'
  check "niri.service active" vm_ssh kaik 'systemctl --user is-active -q niri.service'
  check "niri process" vm_ssh kaik 'pgrep -x niri'
  check "xwayland-satellite (X11 :0)" vm_ssh kaik 'test -S /tmp/.X11-unix/X0'
  # pipewire is socket-activated: a client (wpctl) starts the service, like Discord would
  check "socket activates pipewire (wpctl client)" vm_ssh kaik 'wpctl status'
  sleep 3
  check "pipewire active" vm_ssh kaik 'systemctl --user is-active -q pipewire.service'
  check "wireplumber active" vm_ssh kaik 'systemctl --user is-active -q wireplumber.service'
  check "pipewire-pulse active" vm_ssh kaik 'systemctl --user is-active -q pipewire-pulse.socket'
  check "audio sink detected" vm_ssh kaik 'wpctl status | grep -A3 Sinks | grep -q "\["'
  check "no rtkit errors" vm_ssh kaik '! journalctl -b --no-pager | grep -q "RTKit error"'
  check "locale en_US + us keyboard (console, X11)" vm_ssh kaik 'localectl | grep -q "LANG=en_US.UTF-8" && localectl | grep -q "VC Keymap: us" && localectl | grep -q "X11 Layout: us"'
  check "niri xkb layout us" vm_ssh kaik 'grep -q "layout \"us\"" ~/.config/niri/config.kdl'
  check "git + base-devel installed" vm_ssh kaik 'pacman -Q git base-devel && command -v makepkg gcc make'
  check "git identity configured" vm_ssh kaik 'test "$(git config --global user.name)" = "Test User" && test "$(git config --global user.email)" = test@example.com && test "$(git config --global init.defaultBranch)" = main'
  check "login shell is fish" vm_ssh kaik 'test "$(getent passwd kaik | cut -d: -f7)" = /usr/bin/fish && grep -qx /usr/bin/fish /etc/shells'
  check "fish config loads clean (z, fzf, eza/bat aliases)" vm_ssh kaik 'out=$(fish -i -c "functions -q z zi ls ll cat fzf_key_bindings; and echo ok" 2>&1) && test "$out" = ok'
  check "fish prompt shows git branch" vm_ssh kaik 'mkdir -p /tmp/g && cd /tmp/g && git init -q && fish -i -c "fish_prompt" 2>/dev/null | grep -q main'
  check "mise installed and activated in fish" vm_ssh kaik 'mise --version && test "$(fish -i -c "echo \$MISE_SHELL" 2>/dev/null)" = fish'
  check "eza, bat, fzf, zoxide installed" vm_ssh kaik 'pacman -Q fish fzf zoxide eza bat'
  # push-to-talk: only Discord's mic stream is gated by BTN_SIDE (virtio mouse); fake apps via pw-record
  vm_ssh kaik 'cat > /tmp/mute_of <<"EOS"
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
  check "ptt.service active" vm_ssh kaik 'systemctl --user is-active -q ptt.service'
  check "ptt watching a mouse" vm_ssh kaik 'journalctl --user -u ptt -b --no-pager | grep -q watching'
  check "Discord mic muted at rest" vm_ssh kaik 'test "$(/tmp/mute_of Discord)" = MUTED'
  check "Meet (Chrome) mic NOT muted" vm_ssh kaik 'test "$(/tmp/mute_of "Google Chrome")" = LIVE'
  check "system mic NOT muted" vm_ssh kaik '! wpctl get-volume @DEFAULT_AUDIO_SOURCE@ | grep -q MUTED'
  ( press_side 4 >/dev/null 2>&1 & )
  sleep 2
  check "Discord mic live while side button held" vm_ssh kaik 'test "$(/tmp/mute_of Discord)" = LIVE'
  sleep 4
  check "Discord mic muted again after release" vm_ssh kaik 'test "$(/tmp/mute_of Discord)" = MUTED'
  check "Meet still live after PTT use" vm_ssh kaik 'test "$(/tmp/mute_of "Google Chrome")" = LIVE'
  check "ptt-toggle pauses (Discord mic on)" vm_ssh kaik 'ptt-toggle >/dev/null; sleep 2; test "$(/tmp/mute_of Discord)" = LIVE'
  press_side 0.5 >/dev/null 2>&1; sleep 1
  check "paused: button does not mute Discord" vm_ssh kaik 'test "$(/tmp/mute_of Discord)" = LIVE'
  check "ptt-toggle resumes (Discord muted)" vm_ssh kaik 'ptt-toggle >/dev/null; sleep 2; test "$(/tmp/mute_of Discord)" = MUTED'
  vm_ssh kaik 'pkill -x pw-record' || true
  check "keyboards not readable by user" vm_ssh kaik 'for d in /dev/input/by-path/*kbd*; do test -r "$(readlink -f "$d")" && exit 1; done; true'
  check "niri config: MouseBack swallowed + toggle bind, owned by user" vm_ssh kaik 'grep -q "MouseBack { spawn \"true\"; }" ~/.config/niri/config.kdl && grep -q "Mod+Shift+M.*ptt-toggle" ~/.config/niri/config.kdl && test -O ~/.config/niri/config.kdl'
  # waybar, dark theme
  check "waybar running (started by niri)" vm_ssh kaik 'pgrep -x waybar'
  check "waybar config is valid JSON" vm_ssh kaik 'python3 -c "import json;json.load(open(\"$HOME/.config/waybar/config.jsonc\"))"'
  check "dark theme: gsettings prefer-dark + Adwaita-dark" vm_ssh kaik 'gsettings get org.gnome.desktop.interface color-scheme | grep -q prefer-dark && gsettings get org.gnome.desktop.interface gtk-theme | grep -q Adwaita-dark'
  check "dark theme: portal reports color-scheme=dark to apps" vm_ssh kaik 'busctl --user call org.freedesktop.portal.Desktop /org/freedesktop/portal/desktop org.freedesktop.portal.Settings ReadOne ss org.freedesktop.appearance color-scheme | grep -qx "v u 1"'
  check "dark theme: Qt uses gtk3 platform theme" vm_ssh kaik 'systemctl --user show-environment | grep -qx QT_QPA_PLATFORMTHEME=gtk3'
  # AUR: paru + Ladybird
  check "paru installed" vm_ssh kaik 'paru --version'
  check "ladybird installed + default browser" vm_ssh kaik 'pacman -Q ladybird-bin qt6-wayland ffmpeg && grep -q "x-scheme-handler/https=.*\.desktop" ~/.config/mimeapps.list && test -e "/usr/share/applications/$(sed -n "s/^x-scheme-handler\/https=//p" ~/.config/mimeapps.list)"'
  check "temporary AUR sudo rule removed" vm_ssh kaik 'echo teste123 | sudo -S -p "" test ! -e /etc/sudoers.d/99-install-aur'
  # reflector, oomd
  check "reflector.timer enabled" vm_ssh kaik 'systemctl is-enabled -q reflector.timer && systemctl is-active -q reflector.timer'
  check "reflector.service refreshes the mirrorlist" vm_ssh kaik 'echo teste123 | sudo -S -p "" timeout 180 systemctl start reflector.service && grep -q "generated by Reflector" /etc/pacman.d/mirrorlist && grep -q "^Server = https" /etc/pacman.d/mirrorlist'
  check "systemd-oomd active, watching swap + user sessions" vm_ssh kaik 'systemctl is-active -q systemd-oomd && oomctl | grep -A3 "Swap Monitored CGroups" | grep -q "Path: /" && oomctl | grep -A6 "Memory Pressure Monitored CGroups" | grep -q "user@1000.service"'
  check "zram active" vm_ssh kaik 'swapon --show | grep -q zram0'
  check "no failed units" vm_ssh kaik 'test -z "$(systemctl --failed --no-legend)"'
  # optimizations
  check "initramfs built only once" test "$(grep -ac 'Creating .*initcpio image' "$VMDIR/install.log")" -eq 1
  check "no sd-vconsole warning during install" bash -c "! grep -aq 'vconsole.conf\" not found' '$VMDIR/install.log'"
  check "no fallback image" vm_ssh kaik 'echo teste123 | sudo -S -p "" test ! -e /boot/initramfs-linux-fallback.img'
  check "amdgpu in initramfs" vm_ssh kaik 'echo teste123 | sudo -S -p "" lsinitcpio /boot/initramfs-linux.img | grep -q amdgpu.ko'
  check "lean firmware (no linux-firmware meta)" vm_ssh kaik '! pacman -Q linux-firmware && pacman -Q linux-firmware-amdgpu'
  check "nowatchdog on cmdline" vm_ssh kaik 'grep -q nowatchdog /proc/cmdline'
  check "sp5100_tco blacklisted" vm_ssh kaik 'test -f /etc/modprobe.d/blacklist-watchdog.conf'
  check "systemd-boot-update enabled" vm_ssh kaik 'systemctl is-enabled -q systemd-boot-update'
  check "pipewire-alsa installed" vm_ssh kaik 'pacman -Q pipewire-alsa'
  check "paccache.timer enabled" vm_ssh kaik 'systemctl is-enabled -q paccache.timer'
  check "pacman cache empty after install" vm_ssh kaik 'test -z "$(ls -A /var/cache/pacman/pkg)"'
  check "sudoers valid" vm_ssh kaik 'echo teste123 | sudo -S -p "" visudo -c'
  check "sshd: no passwords, no root" vm_ssh kaik 'echo teste123 | sudo -S -p "" /usr/bin/sshd -T | grep -qix "passwordauthentication no" && echo teste123 | sudo -S -p "" /usr/bin/sshd -T | grep -qix "permitrootlogin no"'
  check "install log is 600 and complete" vm_ssh kaik 'echo teste123 | sudo -S -p "" bash -c "test \$(stat -c %a /var/log/arch-install.log) = 600 && grep -q \"Installation complete\" /var/log/arch-install.log"'
  # security
  check "swayidle running in session" vm_ssh kaik 'pgrep -x swayidle'
  check "swaylock PAM file present" vm_ssh kaik 'test -f /etc/pam.d/swaylock'
  check "Super+Alt+L bind -> swaylock" vm_ssh kaik 'grep -q "Super+Alt+L.*spawn \"swaylock\" \"-f\"" ~/.config/niri/config.kdl'
  check "nftables loaded with policy drop" vm_ssh kaik 'systemctl is-enabled -q nftables && test "$(systemctl show -P Result nftables)" = success && echo teste123 | sudo -S -p "" nft list chain inet filter input | grep -q "policy drop"'
  check "outbound network ok with firewall (https + pacman)" vm_ssh kaik 'curl -fsS --max-time 15 -o /dev/null https://archlinux.org && echo teste123 | sudo -S -p "" pacman -Sy >/dev/null'
  vm_ssh kaik 'nohup python3 -m http.server 8080 >/dev/null 2>&1 & sleep 1; curl -fsS --max-time 3 -o /dev/null http://127.0.0.1:8080' >/dev/null 2>&1 || true
  check "port 8080 open locally (control)" vm_ssh kaik 'curl -fsS --max-time 3 -o /dev/null http://127.0.0.1:8080'
  check "port 8080 blocked from outside" bash -c '! curl -fsS --max-time 5 -o /dev/null http://127.0.0.1:2280'
  vm_ssh kaik 'pkill -f "http.server 8080"' || true
  check "sysctl kptr_restrict=2 and kexec off" vm_ssh kaik 'test "$(sysctl -n kernel.kptr_restrict)" = 2 && test "$(sysctl -n kernel.kexec_load_disabled)" = 1 && test "$(sysctl -n net.ipv4.conf.all.accept_redirects)" = 0'
  check "ksu without setuid" vm_ssh kaik 'test ! -u /usr/bin/ksu'
  check "localsearch masked" vm_ssh kaik 'test "$(systemctl --user is-enabled localsearch-3.service)" = masked'
  check "localsearch not running" vm_ssh kaik '! pgrep -x localsearch-3'
  check "gtk portal present (gnome dependency)" vm_ssh kaik 'pacman -Q xdg-desktop-portal-gtk'
  log "journalctl -p 3 -b:"
  vm_ssh kaik 'journalctl -p 3 -b --no-pager' | tee "$VMDIR/journal-p3.txt"
  if grep -v -e '^-- ' -e 'TDX not supported' "$VMDIR/journal-p3.txt" | grep -q .; then
    log "FAIL  journal has errors beyond the known VM ones"; fail=1
  else log "OK    journal without relevant errors"; fi
  # oomd: a leaking app (compressible data, ~100 MB/s, like real heaps) fills RAM + zram;
  # oomd must kill it before the kernel OOM killer, and niri must survive
  vm_ssh kaik 'systemd-run --user --unit=hog -q python3 -c "
import os, time
a = []
while True:
    a.append(os.urandom(8 << 20) + bytes(24 << 20))
    time.sleep(0.3)
"' || true
  check "oomd kills a memory hog" vm_ssh kaik 'for i in $(seq 1 90); do systemctl --user is-active -q hog || break; sleep 2; done; ! systemctl --user is-active -q hog && journalctl -b -u systemd-oomd --no-pager | grep -q "hog.service"'
  check "niri survives the hog" vm_ssh kaik 'pgrep -x niri && systemctl --user is-active -q niri.service'
  log "rebooting into the recovery entry (nomodeset)"
  vm_ssh kaik 'echo teste123 | sudo -S -p "" bootctl set-oneshot arch-recovery.conf && (echo teste123 | sudo -S -p "" systemctl reboot)' || true
  sleep 10
  wait_ssh kaik 240 || fail=1
  check "recovery boots with nomodeset" vm_ssh kaik 'grep -q nomodeset /proc/cmdline && systemctl is-system-running --wait | grep -qx running'
  log "rebooting into emergency.target (locked root must still give a shell)"
  vm_ssh kaik 'echo teste123 | sudo -S -p "" bash -c "sed -e \"s/^title.*/title emerg/\" -e \"/^options/s/\$/ systemd.unit=emergency.target/\" /boot/loader/entries/arch.conf > /boot/loader/entries/zz-emerg.conf && bootctl set-oneshot zz-emerg.conf && systemctl reboot"' || true
  local i
  for ((i=0; i<90; i+=3)); do grep -aqE "Press Enter for system maintenance|root account is locked" "$SERIAL_LOG" && break; sleep 3; done
  check "emergency shell reachable" grep -aq "Press Enter for system maintenance" "$SERIAL_LOG"
  check "no 'root account is locked'" bash -c "! grep -aq 'root account is locked' '$SERIAL_LOG'"
  stop_vm
  return $fail
}

case "${1:-}" in
  live) cmd_live ;;
  install) cmd_install ;;
  boot) cmd_boot ;;
  validate) cmd_validate ;;
  all) cmd_install && cmd_validate ;;
  stop) stop_vm ;;
  ssh) shift; u=$1; shift; vm_ssh "$u" "$@" ;;
  mon) shift; monitor "$@" ;;
  type) shift; type_text "$1" ;;
  shot) shift; screenshot "$1" ;;
  *) echo "usage: $0 live|install|boot|validate|all|stop|ssh <user> <cmd>|mon <hmp>|type <text>|shot <file.png>"; exit 2 ;;
esac
