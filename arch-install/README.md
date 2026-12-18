# Arch Linux + niri — minimal installer

## Usage on the PC (from the official Arch ISO USB stick)

```bash
iwctl / or an ethernet cable   # internet is required
curl -fsSLO <raw URL of install.sh>   # -f: an HTTP error never gets saved as the script
bash install.sh --help         # usage and variables
lsblk                          # confirm the disk (e.g. /dev/nvme0n1)
DISK=/dev/nvme0n1 bash install.sh
```

The whole script is wrapped in functions and only `main` (last line) runs anything, so a
truncated download fails with a syntax error instead of running half an install.

The script asks, up front and before touching the disk:

1. username (Enter = `kaik`) and hostname (Enter = `arch`), both validated;
2. user password (twice, hidden);
3. git name and email (Enter skips);
4. a summary, then `ERASE` to confirm wiping the disk.

After that it runs unattended. Any of these can be preset through the environment
(`INSTALL_USER`, `INSTALL_HOSTNAME`, `USER_PASSWORD`, `GIT_NAME`, `GIT_EMAIL`) to skip the question.
Log: `/root/install.log` on the live system and `/var/log/arch-install.log` on the installed one.

After rebooting: log in on tty1 → niri starts by itself (`~/.config/fish/config.fish` → `niri-session`).

Basic shortcuts (niri default config): `Mod+T` foot, `Mod+D` fuzzel,
`Mod+Shift+/` shortcut list, `Mod+Shift+E` quit.

## What gets installed

| Area | Choice |
|---|---|
| Boot | UEFI, GPT, systemd-boot, `linux` kernel |
| Disk | 1 GiB ESP (FAT32) + ext4 root with `noatime`; `fstrim.timer` |
| Memory | zram (½ of RAM, zstd), zswap off, ArchWiki sysctl tuning; no disk swap; `systemd-oomd` kills a runaway app before the desktop freezes (never niri) |
| CPU | `amd-ucode` (embedded in the initramfs), `amd_pstate=active`, `nowatchdog` + `sp5100_tco` blacklisted |
| GPU | `mesa`, `vulkan-radeon`, `amdgpu` forced into the initramfs (early KMS) |
| Firmware | only `linux-firmware-amd`, `-amdgpu`, `-realtek` (37 MiB instead of ~420 MiB) |
| Initramfs | built once, default image only (no fallback) |
| Session | niri, xwayland-satellite, gnome portal (+ gtk as a dependency), polkit |
| Bar | `waybar`: workspaces, window title, clock, `PTT` state (click toggles), volume (click mutes, scroll changes), network, CPU, RAM, tray. Config in `~/.config/waybar/` |
| Theme | dark by default: GTK 3 `Adwaita-dark`, `color-scheme=prefer-dark` for GTK 4 and portal-aware apps (browsers, Electron), Qt via the gtk3 platform theme. Back to light: `gsettings set org.gnome.desktop.interface color-scheme default` |
| Browser | **Ladybird** (`ladybird-bin` from the AUR: the official signed build, alpha), default browser; `qt6-wayland`, `ffmpeg` for video |
| Lock | swaylock + swayidle: locks after 10 min, turns monitors off after 15 min, locks before suspend; `Super+Alt+L` locks immediately |
| Audio | pipewire, pipewire-pulse, pipewire-alsa, wireplumber, rtkit (realtime priority); push-to-talk for Discord on the mouse side button (`ptt.service`) |
| Apps | foot, fuzzel, nano (default `EDITOR`, also for `visudo`/`sudoedit`), less, man-db + man-pages, DejaVu (fallback) |
| Font | **OpenMono Nerd** everywhere: fontconfig default for monospace, sans-serif, serif and system-ui (GTK, Qt/Ladybird, fuzzel, niri, web pages), plus foot (size 11), waybar, mako and GTK's font settings. Downloaded from the upstream GitHub release, pinned by `OPENMONO_VERSION` + `OPENMONO_SHA256` at the top of `install.sh` (update both to move to a new release). The tty console keeps its bitmap font; Discord uses its own bundled font |
| Development | `git` (identity from the prompts, `init.defaultBranch=main`), `base-devel` (gcc, make, fakeroot… for `makepkg`/AUR), `paru` (AUR helper: `paru -S <pkg>`, `paru` alone updates everything) |
| Claude Code | official native installer (`~/.local/bin/claude`, self-updating); config in `~/.ai/claude` (`CLAUDE_CONFIG_DIR`, set for fish, bash and the niri session) with `model: opus`, dark theme, fullscreen TUI. Log in on the first `claude` run |
| Shell | `fish` (login shell, own prompt with git branch), `fzf`, `zoxide`, `eza`, `bat` |
| Runtimes | `mise`, activated in fish (no runtime preinstalled) |
| Maintenance | `pacman-contrib` + `paccache.timer` (keeps 3 versions in the cache), `systemd-boot-update`, `reflector.timer` (refreshes the Brazilian mirrorlist weekly, `/etc/xdg/reflector/reflector.conf`) |
| Network | NetworkManager (`nmtui` for Wi-Fi); DNS through systemd-resolved, encrypted (see Security) |
| Flatpak | Flathub (system-wide). **Discord** comes from there (official, verified publisher), sandboxed away from the rest of the home; `flatpak-update.timer` updates apps and runtimes daily. Other apps: `flatpak install flathub <id>` |
| Updates | waybar shows `upd N` (pending pacman + AUR + Flatpak updates) and, in red, `sec N` (packages whose update fixes a known CVE, from `arch-audit`); hidden when up to date, refreshed hourly. Click it to run `sys-upgrade` (`paru -Syu` + `flatpak update`) in foot |
| Locale | America/Porto_Velho, en_US.UTF-8, `us` keyboard (console, niri and XWayland) |

Root is locked; administration via `sudo` (`wheel` group).

**Ladybird is alpha.** Many sites work, but complex web apps (Google Meet, Discord web) may
break or lack features such as WebRTC. If one does not work, install a second browser for it,
e.g. `sudo pacman -S firefox`. The AUR step needs internet at install time; if the AUR is down
the install still finishes and prints what to run later (`paru -S ladybird-bin`).

## Shell (fish)

Config: `~/.config/fish/config.fish`. Logging in on tty1 starts niri from there.

| Command | What it does |
|---|---|
| `Ctrl+R` / `Ctrl+T` / `Alt+C` | fzf: search history / pick a file / cd into a directory |
| `z <name>` / `zi` | zoxide: jump to a frequent directory / pick one interactively |
| `ls`, `ll`, `la`, `tree` | eza (dirs first; `ll`/`la` show git status) |
| `cat` | bat without paging (highlighted); `man` pages also go through bat |
| `mise use -g node@lts` | install a runtime globally; inside a project, `mise use python@3.13` writes `mise.toml` |

Scripts with `#!/bin/bash` keep running with bash. To switch back: `chsh -s /bin/bash`
(the bash fallback in `~/.bash_profile` also starts niri on tty1).

## Security

- **Firewall (nftables):** drops every inbound connection the machine did not start.
  Outbound is unrestricted. To open a port (e.g. a dev server), edit `/etc/nftables.conf`,
  add `tcp dport <port> accept` to the `input` chain and run
  `sudo systemctl restart nftables`. Show rules: `sudo nft list ruleset`.
  (The service shows as `inactive` after loading the rules; that is normal.)
- **sysctl** (`/etc/sysctl.d/90-hardening.conf`): kernel pointers hidden, `kexec` disabled,
  ICMP redirects ignored.
- **`ksu`** (Kerberos su, pulled in as a `curl` dependency) has its setuid bit removed,
  including after upgrades (hook `/etc/pacman.d/hooks/ksu-nosuid.hook`).
- **`localsearch` indexer** (comes with nautilus from the gnome portal) is masked: it never
  indexes your home. To re-enable: `systemctl --user unmask localsearch-3.service`.
- **Core dumps** are never written to disk (`/etc/systemd/coredump.conf.d/50-no-storage.conf`):
  they hold the crashed program's memory (passwords, tokens). The crash is still logged:
  `coredumpctl list`.
- **Encrypted DNS:** every lookup goes over TLS (strict, no plaintext fallback) to Quad9,
  or Cloudflare as backup (`/etc/systemd/resolved.conf.d/50-dns-over-tls.conf`).
  NetworkManager no longer hands the router's DNS to the system (`dns=none`, `systemd-resolved=false`). Check:
  `resolvectl status`. On a network that blocks port 853 (some corporate or hotel networks)
  DNS stops working: set `DNSOverTLS=opportunistic` there and `sudo systemctl restart systemd-resolved`.
- **Known vulnerabilities:** `arch-audit` lists installed packages with a CVE; `arch-audit -u`
  only those an update already fixes (the waybar `sec N` count).
- **Physical access:** unencrypted disk and emergency shell allowed. Whoever has the PC in
  hand has the data (no LUKS, by decision).

## RX 9070 XT (RDNA4)

Not testable in the VM. What the script guarantees: current kernel and mesa from the
repositories, `linux-firmware-amdgpu` and `amdgpu` in the initramfs.

**If the screen goes black on first boot:** in the systemd-boot menu, choose
*Arch Linux (recovery: nomodeset)*. That entry boots without a video driver and always gives
you a tty. Then check `journalctl -b -1 -k | grep -i amdgpu`.

## BIOS (MSI B550 Gaming Plus)

- **Integrated Graphics = Disabled**: frees the RAM reserved for the 5700G iGPU and keeps
  niri from using the wrong GPU.
- **CPPC = Enabled** (OC → Advanced CPU Configuration → AMD CBS → NBIO/SMU): without it
  `amd_pstate` does not load and the kernel falls back to `acpi-cpufreq`. Check with
  `cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver` (should be `amd-pstate-epp`).
- **Secure Boot = Disabled**: the Arch ISO does not boot with it on, and the installed
  systemd-boot is not signed. If you enabled Secure Boot for Windows 11, turn it off before
  starting. It can be re-enabled later with your own keys via `sbctl`.

## If something goes wrong at boot

- **Black screen (amdgpu):** choose the *recovery: nomodeset* entry in the menu.
- **Boot drops into "emergency mode"** (fstab, fsck): press Enter to get a root shell,
  even with root locked (`SYSTEMD_SULOGIN_FORCE=1`). This costs no security because the disk
  is not encrypted.
- Last resort: USB stick → `mount /dev/nvme0n1p2 /mnt && mount /dev/nvme0n1p1 /mnt/boot && arch-chroot /mnt`.

## New hardware

The installed firmware only covers AMD (CPU/GPU) and Realtek (onboard network). If you add a
Wi-Fi or Bluetooth card, install the vendor's firmware, e.g. `linux-firmware-intel`,
`linux-firmware-mediatek` or `linux-firmware-atheros`. `sudo pacman -S linux-firmware`
installs everything.

## Monitors

niri picks each output's preferred mode. At the end of `~/.config/niri/config.kdl` there is a
commented block for 144 Hz + VRR (FreeSync). Run `niri msg outputs`, replace `"DP-1"` with the
name shown and uncomment:

```kdl
output "DP-1" {
    mode "2560x1440@143.998"
    variable-refresh-rate on-demand=true
}
```

`on-demand=true` only enables VRR for windows that ask for it (e.g. video, via the
`variable-refresh-rate true` window rule), avoiding flicker on the desktop.

## Discord and push-to-talk

On Wayland only the compositor receives global input, so Discord's own push-to-talk only fires
while an X11 window is focused. This install does push-to-talk **in PipeWire, for Discord only**:

- `ptt.service` (user service) mutes **Discord's microphone stream** as soon as it appears
  (you join a voice channel) and unmutes it only while the **first mouse side button**
  (`BTN_SIDE`) is held. The mouse is read below the compositor, so it works with any window
  focused.
- **Other apps are not affected**: Meet, Zoom, recorders use the mic normally, no button needed.
- In Discord: **Input mode = Voice Activity** (not Push to Talk), sensitivity automatic.
- `Mod+Shift+M` (or `ptt-toggle` in a terminal) pauses/resumes it. Paused = Discord's mic
  always on.
- Which apps are gated: `PTT_APPS=discord,vesktop` (matched against the app and binary name).
  Check Discord shows up muted with `wpctl status` (under *Streams*) while in a voice channel.
- niri swallows the side button (`MouseBack` bind), so browsers do not go "Back" while you talk.
  Not testable in the VM; to get "Back" in browsers again, remove that line from
  `~/.config/niri/config.kdl`.
- Privacy: a udev rule lets the logged-in user read **mice only** (never keyboards); the
  daemon runs as you, not as root.

**If the button does nothing** (some mice report the first side button differently):

```bash
sudo python -m evdev.evtest          # pick the mouse, press the side button, note the code
systemctl --user edit ptt            # add:  [Service]  Environment=PTT_KEY=BTN_EXTRA  (your code)
                                     # or another app list: Environment=PTT_APPS=discord,vesktop,teamspeak
systemctl --user restart ptt
journalctl --user -u ptt -b          # shows "watching <mouse>" and the key in use
```

Gaming mice with macro keys sometimes expose the side buttons on a device flagged as a
keyboard, which the udev rule deliberately skips. If `journalctl` shows no "watching" line for
your mouse, that is the case: grant access to that one device only (find its name with
`sudo python -m evdev.evtest`):

```bash
echo 'SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="<device name>", TAG+="uaccess"' \
  | sudo tee /etc/udev/rules.d/71-ptt-extra.rules
sudo udevadm control --reload && sudo udevadm trigger --subsystem-match=input
systemctl --user restart ptt
```

## How install.sh is organized

Configuration (packages, locale, mirrors) at the top, then helpers, then one function per step
in install order (`preflight_checks`, `ask_settings`, `confirm_erase`, `partition_disk`,
`install_packages`, `configure_system`, `configure_security`, `configure_boot`,
`configure_memory`, `create_user`, `configure_shell`, `configure_desktop`, `setup_push_to_talk`,
`install_aur_apps`, `enable_services`, `finish`); `main` lists them. Edits to upstream default
files (niri config, pacman.conf, locale.gen) go through `patch_file`/`require`, which abort if
an upstream change makes an edit stop applying, instead of silently skipping it.

## Tests (VM)

`tests/vm.sh` creates a QEMU/KVM VM (OVMF, virtio, 30 GB) in `~/arch-vm`, boots the ISO,
runs `install.sh --test` over SSH (cloud-init injects the key), then boots the installed disk
and checks everything (`tests/vm.sh all`). `--test` is only accepted inside a VM.
