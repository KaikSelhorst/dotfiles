# Arch Linux + niri — minimal installer

## Usage on the PC (from the official Arch ISO USB stick)

```bash
iwctl / or an ethernet cable   # internet is required
# the whole dotfiles repo, not just install.sh (it applies ../setup.sh, ../system, ../home)
curl -fL https://github.com/KaikSelhorst/dotfiles/archive/main.tar.gz | tar xz
mv dotfiles-main dotfiles      # the ISO has no git; the whole repo is needed, not just install.sh
bash dotfiles/arch-install/install.sh --help         # usage and variables
bash dotfiles/arch-install/install.sh   # lists the disks, you pick one by number
# or, skipping the question: DISK=/dev/nvme0n1 bash dotfiles/arch-install/install.sh
```

The whole script is wrapped in functions and only `main` (last line) runs anything, so a
truncated file fails with a syntax error instead of running half an install.

`install.sh` only installs Arch: disk, packages, boot, user, services. Every config file, for the
system (`/etc`, `/usr/local/bin`) and for the user (`~/.config`, ...), lives in the dotfiles repo
one level up and is applied by its `setup.sh` (see the [repo README](../README.md)). A copy of the
repo is left in `~/.dotfiles` on the installed system.

The script asks, up front and before touching the disk:

0. which disk to erase (unless `DISK` is set): a numbered list with size, model, bus and current
   partitions; the live USB stick is never listed;
1. username (Enter = `kaik`) and hostname (Enter = `arch`), both validated;
2. user password (twice, hidden);
3. git name and email (Enter skips);
4. a summary, then `ERASE` to confirm wiping the disk.

After that it runs unattended. Any of these can be preset through the environment
(`INSTALL_USER`, `INSTALL_HOSTNAME`, `USER_PASSWORD`, `GIT_NAME`, `GIT_EMAIL`) to skip the question.
Log: `/root/install.log` on the live system and `/var/log/arch-install.log` on the installed one.

After rebooting: log in on tty1 → niri starts by itself (`~/.config/fish/config.fish` → `niri-session`).

Basic shortcuts (niri default config): `Mod+T` foot, `Mod+D` fuzzel, `Mod+Space` status panel,
`Mod+Shift+/` shortcut list, `Mod+Shift+E` quit.

## What gets installed

| Area | Choice |
|---|---|
| Boot | UEFI, GPT, **GRUB** (on the ESP, mounted at `/efi`; also at the removable fallback path), `linux` kernel in `/boot` **inside the root snapshots**; boot menu lists the snapshots (grub-btrfs). The menu is hidden (boots after 1 s): **press Esc repeatedly right after power-on** (or F4) to show it |
| Disk | 1 GiB ESP (FAT32, `/efi`) + **btrfs** root (`noatime,compress=zstd:1,discard=async`), subvolumes `@` `/`, `@home`, `@log` `/var/log`, `@pkg` (pacman cache), `@flatpak` `/var/lib/flatpak`, `@docker` `/var/lib/docker`, `@containerd` `/var/lib/containerd`, `@snapshots`, plus `~/.cache` as its own subvolume (out of the home snapshots); TRIM by btrfs as it frees blocks (`discard=async`, no `fstrim.timer`), monthly `btrfs scrub` (checks every block's checksum). Snapshots: see below |
| Memory | zram (½ of RAM, zstd), zswap off, ArchWiki sysctl tuning; no disk swap; `systemd-oomd` kills a runaway app before the desktop freezes (never niri) |
| CPU | `amd-ucode` (embedded in the initramfs), `amd_pstate=active`, `nowatchdog` + `sp5100_tco` blacklisted |
| GPU | `mesa`, `vulkan-radeon`, `amdgpu` forced into the initramfs (early KMS) |
| Firmware | only `linux-firmware-amd`, `-amdgpu`, `-realtek` (37 MiB instead of ~420 MiB) |
| Initramfs | built once, default image only (no fallback) |
| Session | niri, xwayland-satellite, gnome portal (+ gtk as a dependency), polkit. Admin password prompts (an app asking for root) open in fuzzel, in the theme's colors (`/usr/local/bin/polkit-agent`, native: built from `src/` by `setup.sh`): Escape cancels, a wrong password asks again (3 tries) |
| Panel | No bar. `Mod+Space` (or `panel`) opens and closes a status panel in the bottom-right corner of the focused monitor ([eww](https://github.com/elkowar/eww), AUR, built from source at install): time and date (click it: calendar); volume (slider, icon mutes, the gear opens the audio mixer, `wiremix` in a floating window in the middle of the screen: output device, per-app volume, mic; `q` or the gear again closes); tray (Discord...); a row with lock, suspend, log out (niri asks to confirm), reboot and power off (these two need a second click). Shown only when they matter: `upd N` / `sec N` (click upgrades) and *push-to-talk paused* (click resumes). Its values change the moment the volume, the update count or push-to-talk changes (`panel-status`, event driven: nothing runs while nothing changes). eww starts hidden with the session and keeps the tray alive, so apps started later still get their icon. Config in `~/.config/eww/` |
| Home | only `Documents` and `Downloads`: the other XDG dirs (Desktop, Pictures, Music, Videos, Templates, Public, Projects) are disabled in `~/.config/user-dirs.dirs`; screenshots in `~/Documents/Screenshots`; the repo copy in `~/.dotfiles` |
| Monitors | `monitors` lists the outputs (current and best mode); `monitors --apply` writes `~/.config/niri/outputs.kdl` with each one at its native resolution and highest refresh rate (niri alone takes the "preferred" mode, often 60 Hz on 144 Hz monitors), plus variable refresh rate (FreeSync) where the monitor supports it, always on (`--no-vrr` leaves it off, if the monitor flickers with it: brightness pumping in dark scenes or on an idle desktop). Machine-specific file, included by niri's config, never overwritten by `setup.sh`. Run it once on the real PC and after swapping monitors |
| Theme | `theme` lists the themes, `theme <name>` switches: the panel, mako, niri's focus ring, fuzzel, wallpaper, GTK accent and Zed at once, the lock screen at the next lock; foot, fish and GTK 4 apps (Nautilus, the file chooser: libadwaita colors and 6 px corners through `~/.config/gtk-4.0/gtk.css`) in new windows. A theme is a folder in `home/.config/themes/` with one file per app (see `themes/mono/README`); each app's config includes `~/.config/themes/current/…`, a link to the active one, so the configs stay complete files. Default **mono**: greys from `#121212` to `#f5f5f5`, no accent color, GTK accent `slate`, alerts by inversion, its own wallpaper and Zed theme. The terminal keeps its 16 ANSI colors. The launcher hides apps pulled in as dependencies (`~/.local/share/applications`). Dark by default: GTK 3 `Adwaita-dark`, `color-scheme=prefer-dark` for GTK 4 and portal-aware apps (browsers, Electron), Qt via the gtk3 platform theme. Cursor: **macOS** style ([apple_cursor](https://github.com/ful1e5/apple_cursor), GPL-3.0, pinned release + sha256 in `install.sh`), size 24, set in niri's `cursor {}` (exported to apps), dconf and `~/.local/share/icons/default`. Back to light: `gsettings set org.gnome.desktop.interface color-scheme default` |
| Browser | **Ladybird** (`ladybird-bin` from the AUR: the official signed build, alpha), default browser; `qt6-wayland`, `ffmpeg` for video |
| Keyring | `gnome-keyring` as the Secret Service: apps (Discord, browsers, `git credential libsecret`) keep logins encrypted; the tty login unlocks it with your password (PAM), `passwd` keeps both in step. SSH agent from gcr (`SSH_AUTH_SOCK`): `ssh-add` once per session |
| Wallpaper | `swaybg`, started by niri: `wallpaper <image>` sets it (a copy goes to `~/.config/wallpaper`), otherwise the current theme's `wallpaper.*` (mono: `home/.config/themes/mono/wallpaper.jpg`), `wallpaper --clear` goes back to it; also behind the overview |
| Lock | swaylock + swayidle: locks after 10 min, turns monitors off after 15 min, locks before suspend; `Super+Alt+L` locks immediately. Lock screen in the theme's colors (`themes/<name>/swaylock`, linked from `~/.config/swaylock/config`); a wrong password inverts the circle |
| Clipboard | history of text and images (`cliphist`, filled by niri): `Mod+Alt+V` opens it in fuzzel, type to filter, Enter copies the entry back (then Ctrl+V). `clipboard --wipe` clears it. Copies marked sensitive by password managers are not kept |
| Audio | pipewire, pipewire-pulse, pipewire-alsa, pipewire-jack (JACK apps through PipeWire, no jack2), wireplumber, rtkit (realtime priority); push-to-talk for Discord on the mouse side button (`ptt.service`) |
| Apps | foot, fuzzel, nano (default `EDITOR`, also for `visudo`/`sudoedit`), less, man-db + man-pages, `unzip`/`zip`, `7z` (.7z, .rar, .iso...), DejaVu (fallback) |
| Font | **Maple Mono NF** (Maple Mono with Nerd Font icons) everywhere: fontconfig default for monospace, sans-serif, serif and system-ui (GTK, Qt/Ladybird, fuzzel, niri, web pages), plus foot (size 11), the panel, mako and GTK's font settings. Downloaded from the upstream GitHub release (`subframe7536/maple-font`, 16 weights, OFL-1.1), pinned by `MAPLE_VERSION` + `MAPLE_SHA256` at the top of `install.sh` (update both to move to a new release). Chinese/Japanese/Korean via Noto Sans CJK. Emoji in color (Noto Color Emoji right after Maple Mono, ahead of DejaVu, whose emoji are black and white; digits and ©/™ stay in Maple Mono). The tty console keeps its bitmap font; Discord uses its own bundled font |
| Development | `git` (identity from the prompts, `init.defaultBranch=main`), `base-devel` (gcc, make, fakeroot… for `makepkg`/AUR), `paru` (AUR helper: `paru -S <pkg>`, `paru` alone updates everything) |
| Claude Code | official native installer (`~/.local/bin/claude`, self-updating); config in `~/.ai/claude` (`CLAUDE_CONFIG_DIR`, set for fish, bash and the niri session) with `model: opus`, dark theme, fullscreen TUI. Log in on the first `claude` run |
| Shell | `fish` (login shell), minimal monochrome prompt `~/p/dotfiles main ›` (exit code only on failure) and grey syntax colors (errors underlined), `fzf`, `zoxide`, `eza`, `bat` |
| Runtimes | `mise`, activated in fish (no runtime preinstalled) |
| Containers | **Docker** (`docker`, `docker compose`, `docker buildx`), no sudo: the user is in the `docker` group (root-equivalent, as usual for Docker). `docker.socket` starts the daemon on the first `docker` command, so containers with `restart: always` come back only after one; `sudo systemctl enable docker` starts it at boot. Images and volumes live in their own subvolumes (`@docker`, `@containerd`), out of the root snapshots. Firewall: containers reach the internet; ports published with `-p` answer on the machine itself (`localhost`) but stay closed to the network until you allow them (see Security) |
| Editor | `zed` (official package, `zeditor`; started without `DISPLAY` by `/usr/local/bin/zeditor`, so it stays a pure Wayland client and does not wake Xwayland, ~65 MB; its terminal gets `DISPLAY` back): Maple Mono NF in the editor, UI and terminal, theme "Dotfiles" (the current theme's `zed.json`), telemetry off, auto-update off (pacman updates it). Config in `~/.config/zed/settings.json` |
| Priority | the desktop (niri, PipeWire, WirePlumber in `session.slice`) has 5x the CPU and IO weight of the apps (`app.slice`, where niri starts everything): no stutter in the cursor or audio during a build; weights only matter under contention. PipeWire's audio thread is already real-time through rtkit. `makepkg` builds with every core (`/etc/makepkg.conf.d/jobs.conf`) and makes no `*-debug` packages (`options.conf`) |
| Maintenance | `pacman-contrib` + `paccache.timer` (keeps 3 versions in the cache), `grub-update` after every `grub` upgrade (pacman hook), `reflector.timer` (refreshes the Brazilian mirrorlist weekly, `/etc/xdg/reflector/reflector.conf`) |
| Network | NetworkManager (`nmtui` for Wi-Fi); DNS through systemd-resolved, encrypted (see Security) |
| Flatpak | Flathub (system-wide). **Discord** comes from there (official, verified publisher), sandboxed away from the rest of the home, as a native Wayland client (screen sharing through the portal sees every window; flags in `~/.var/app/com.discordapp.Discord/config/discord-flags.conf`, delete it to go back to XWayland); `flatpak-update.timer` updates apps and runtimes daily. Other apps: `flatpak install flathub <id>` |
| Updates | `sys-updates.timer` checks hourly (user unit, first run 2 min after login): the panel shows `upd N` (pending pacman + AUR updates; Flatpaks update themselves daily) and, inverted, `sec N` (packages whose update fixes a known CVE, from `arch-audit`); nothing when up to date. A notification pops up when new security fixes appear. Click it in the panel to run `sys-upgrade` (`paru -Syu` + `flatpak update`) in foot |
| Locale | America/Porto_Velho, en_US.UTF-8, `us` keyboard (console, niri and XWayland) |

Root is locked; administration via `sudo` (`wheel` group).

**Ladybird is alpha.** Many sites work, but complex web apps (Google Meet, Discord web) may
break or lack features such as WebRTC. If one does not work, install a second browser for it,
e.g. `sudo pacman -S firefox`. The AUR step needs internet at install time; if the AUR is down
the install still finishes and prints what to run later (`paru -S ladybird-bin eww`); until then
there is no status panel.

## Snapshots (btrfs + snapper)

| Config | What | Kept |
|---|---|---|
| `root` (`/`) | before and after **every pacman transaction** (snap-pac), plus "fresh install" | last 10 |
| `home` (`/home`) | every hour, plus "fresh install" | 6 hourly + 7 daily |

**Get a file back** (no sudo, for your home):

```
snapper -c home list                               # pick the snapshot number N
snapper -c home undochange N..0 ~/path/to/file     # or copy it from /home/.snapshots/N/snapshot/
```

**Undo an update that broke something.** The kernel lives in `/boot`, inside the root
snapshots, so a snapshot is always a matching kernel + modules + system.

1. `sudo snapper -c root list`: the `pre` snapshot of the bad `pacman` transaction is N.
2. If the system still boots: `rollback-root N`, then reboot.
3. If it does not boot: in the GRUB menu (hidden: press Esc right after power-on) open *Arch Linux snapshots*, pick snapshot N and
   boot it (read-only with a throwaway overlay). Check that it works, then run
   `rollback-root N` there and reboot. (In that mode `systemd-remount-fs` shows as failed and
   the system as *degraded*: expected, the overlay root cannot take btrfs mount options.)

`rollback-root` keeps the broken system as `@broken-<date>` and prints the command to delete
it once everything works. Logs, the pacman cache, Flatpaks and the snapshots are separate
subvolumes, so a rollback never rewinds them.

Small breakage (a config file): `sudo snapper -c root undochange N..0 /etc/that/file`.

Snapshots live on the same disk: they do not replace a backup.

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
  `sudo systemctl restart nftables`. Show rules: `sudo nft list ruleset`. Docker containers may
  go out (the `forward` chain lets their bridges through); a port published with `-p` is reachable
  from the network only after `oifname "docker0" tcp dport <container port> accept` (or `br-*`
  for compose networks) is added to the `forward` chain.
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
  only those an update already fixes (the panel's `sec N` count, also notified).
- **Physical access:** unencrypted disk and emergency shell allowed. Whoever has the PC in
  hand has the data (no LUKS, by decision).

## RX 9070 XT (RDNA4)

Not testable in the VM. What the script guarantees: current kernel and mesa from the
repositories, `linux-firmware-amdgpu` and `amdgpu` in the initramfs.

**If the screen goes black on first boot:** in the GRUB menu (press Esc right after power-on), choose
*Arch Linux (recovery: nomodeset)*. That entry boots without a video driver and always gives
you a tty. Then check `journalctl -b -1 -k | grep -i amdgpu`.

## BIOS (MSI B550 Gaming Plus)

- **Integrated Graphics = Disabled**: frees the RAM reserved for the 5700G iGPU and keeps
  niri from using the wrong GPU.
- **CPPC = Enabled** (OC → Advanced CPU Configuration → AMD CBS → NBIO/SMU): without it
  `amd_pstate` does not load and the kernel falls back to `acpi-cpufreq`. Check with
  `cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver` (should be `amd-pstate-epp`).
- **Secure Boot = Disabled**: the Arch ISO does not boot with it on, and the installed
  GRUB is not signed. If you enabled Secure Boot for Windows 11, turn it off before
  starting. It can be re-enabled later with your own keys via `sbctl`.

## If something goes wrong at boot

- **Black screen (amdgpu):** choose the *recovery: nomodeset* entry in the menu.
- **Boot drops into "emergency mode"** (fstab, fsck): press Enter to get a root shell,
  even with root locked (`SYSTEMD_SULOGIN_FORCE=1`). This costs no security because the disk
  is not encrypted.
- **An update broke the boot:** pick an earlier snapshot in the GRUB menu (*Arch Linux
  snapshots*; Esc at power-on shows the menu), then `rollback-root N` (see Snapshots).
- **GRUB itself is broken:** USB stick → `mount -o subvol=@ /dev/nvme0n1p2 /mnt &&
  mount /dev/nvme0n1p1 /mnt/efi && arch-chroot /mnt grub-update`.
- **Boot menu:** regenerate with `grub-update` (not `grub-mkconfig -o /boot/grub/...`: GRUB's
  config is on the ESP, `/efi/grub`). The editor (`e` in the menu) is open: anyone at the
  keyboard can change kernel options, which adds nothing to what physical access to an
  unencrypted disk already gives.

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
- `Mod+Shift+M` (or `ptt-toggle` in a terminal) pauses/resumes it, with a notification. Paused =
  Discord's mic always on; the panel (`Mod+Space`) says so until it is resumed.
- Which apps are gated: `PTT_APPS=discord,vesktop` (matched against the app and binary name).
  Check Discord shows up muted with `wpctl status` (under *Streams*) while in a voice channel.
- niri swallows the side button (`MouseBack` bind), so browsers do not go "Back" while you talk.
  Not testable in the VM; to get "Back" in browsers again, remove that line from
  `~/.config/niri/config.kdl`.
- Privacy: a udev rule lets the logged-in user read **mice only** (never keyboards); the
  daemon runs as you, not as root.

**If the button does nothing** (some mice report the first side button differently):

```bash
sudo libinput debug-events          # press the side button: shows e.g. "BTN_EXTRA (276)"
systemctl --user edit ptt            # add:  [Service]  Environment=PTT_KEY=BTN_EXTRA  (your code)
                                     # names: BTN_SIDE/EXTRA/FORWARD/BACK/MIDDLE/TASK, or the number
                                     # or another app list: Environment=PTT_APPS=discord,vesktop,teamspeak
systemctl --user restart ptt
journalctl --user -u ptt -b          # shows "watching <mouse>" and the key in use
```

Gaming mice with macro keys sometimes expose the side buttons on a device flagged as a
keyboard, which the udev rule deliberately skips. If `journalctl` shows no "watching" line for
your mouse, that is the case: grant access to that one device only (find its name with
`sudo libinput list-devices`):

```bash
echo 'SUBSYSTEM=="input", KERNEL=="event*", ATTRS{name}=="<device name>", TAG+="uaccess"' \
  | sudo tee /etc/udev/rules.d/71-ptt-extra.rules
sudo udevadm control --reload && sudo udevadm trigger --subsystem-match=input
systemctl --user restart ptt
```

## How install.sh is organized

Configuration (packages, locale, mirrors) at the top, then helpers, then one function per step
in install order (`preflight_checks`, `ask_settings`, `confirm_erase`, `partition_disk`,
`preconfigure_initramfs`, `install_packages`, `install_font`, `configure_system`,
`configure_security`, `configure_boot`, `create_user`, `apply_dotfiles`, `install_aur_apps`,
`install_claude_code`, `install_flatpaks`, `configure_snapshots`, `enable_services`, `finish`);
`main` lists them. No config file is written here beyond what depends on the install answers
(hostname, locale, keymap) or edits upstream defaults (pacman.conf, locale.gen, GRUB): those go
through `patch_file`/`require`, which abort if an upstream change makes an edit stop applying,
instead of silently skipping it.

## Tests (VM)

`tests/vm.sh` creates a QEMU/KVM VM (OVMF, virtio, 30 GB) in `~/arch-vm`, boots the ISO,
copies the whole repo in and runs `install.sh --test` over SSH (cloud-init injects the key), then boots the installed disk
and checks everything (`tests/vm.sh all`). `--test` is only accepted inside a VM.

`tests/vm.sh quick` skips the reinstall (about 5 minutes instead of 12): on the disk already
installed it puts this repo in `~/.dotfiles`, installs any package added to `install.sh`, runs
`setup.sh`, reboots and runs every check except the reboot ones (recovery, snapshot boot,
rollback, emergency shell). Good for changes to configs, scripts, themes and the package list;
changes to `install.sh`'s own steps still need `all`.

With WSLg (or any desktop) the VM gets a 3D GPU (virgl, drawn by the host GPU): QEMU opens a
window, niri drives a real monitor, and the checks include niri's own screenshots
(`~/arch-vm/shots/validate-niri.png`, `validate-discord.png`) and Discord running as a native
Wayland client. `VM_GPU=none tests/vm.sh all` runs without a window (niri then has no output,
so those checks are skipped). The newest `archlinux-*-x86_64.iso` in `~/arch-vm/iso` is used,
checked against the `sha256sums.txt` next to it.
