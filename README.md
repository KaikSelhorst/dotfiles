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
cd ~/dotfiles
sudo ./setup.sh
```

`setup.sh` copies the files over the installed ones (executables keep 755, `sudoers.d` gets 440,
files under the home belong to you), checks the ones that could break something (firewall,
sudoers, niri config, waybar JSON, push-to-talk daemon) and reloads units, sysctl, udev rules and
the firewall. Running it again is safe. It never deletes anything: a file removed from the repo
stays on the system until you delete it there too. niri, waybar, fish and the session
environment pick up changes at the next login (niri also reloads its config on save).

Machine-specific firewall openings go in `/etc/nftables.d/*.nft` (not managed here), e.g.
`insert rule inet filter input tcp dport 8080 accept`.

## Installing a new machine

From the Arch ISO: clone this repo and run `arch-install/install.sh`. See
[arch-install/README.md](arch-install/README.md).
