# dotfiles

My Arch Linux + niri setup: an installer and every config file it uses.

```
setup.sh        applies the config: system/ -> /  and  home/ -> ~
system/         system config, laid out like / (etc/..., usr/local/bin/...)
home/           user config, laid out like ~ (.config/niri, .config/fish, ...)
arch-install/   installs Arch itself (disk, packages, boot, user) and runs setup.sh at the end
```

## Changing the config

Edit the file under `system/` or `home/`, then apply it:

```bash
cd ~/.dotfiles
sudo ./setup.sh
```

`setup.sh` copies the files over the installed ones (executables keep 755, `sudoers.d` gets 440,
files under the home belong to you), checks the ones that could break something (firewall,
sudoers, niri config, push-to-talk daemon), enables the user units (push-to-talk, update check) and reloads units, sysctl, udev rules and
the firewall. Running it again is safe. It never deletes anything: a file removed from the repo
stays on the system until you delete it there too. niri, the panel, fish and the session
environment pick up changes at the next login (niri also reloads its config on save).

Machine-specific firewall openings go in `/etc/nftables.d/*.nft` (not managed here), e.g.
`insert rule inet filter input tcp dport 8080 accept`.

## Installing a new machine (from the Arch ISO)

**It erases the whole target disk.** UEFI only (no CSM/Legacy in the BIOS).

1. Write the official ISO ([archlinux.org/download](https://archlinux.org/download/)) to a USB
   stick, boot it, pick *Arch Linux install medium*. You get a root shell.
2. Internet. Ethernet works by itself. Wi-Fi:
   ```bash
   iwctl device list                               # the Wi-Fi name, usually wlan0
   iwctl station wlan0 scan
   iwctl station wlan0 get-networks
   iwctl station wlan0 connect "<network name>"   # asks for the password
   ping -c 2 archlinux.org
   ```
3. Get this repo (the ISO has curl but no git):
   ```bash
   curl -fL https://github.com/KaikSelhorst/dotfiles/archive/main.tar.gz | tar xz
   mv dotfiles-main dotfiles
   ```
4. Run the installer:
   ```bash
   bash dotfiles/arch-install/install.sh
   ```
   It lists the disks (size, model, bus, current partitions; the USB stick is left out) and you
   type the number of the one to erase; on the target PC, the 1 TB Kingston NVMe. Then it asks
   for username, hostname, password and git name/email, shows a summary and only touches the
   disk after you type `ERASE`. Then it runs unattended (~15 min, depends on the
   connection). Log: `/root/install.log`.
5. When it prints *Installation complete*: `reboot` and remove the USB stick. Log in on tty1:
   niri starts by itself. Your copy of this repo is in `~/.dotfiles`.

Options (`bash dotfiles/arch-install/install.sh --help`) and what gets installed:
[arch-install/README.md](arch-install/README.md).
