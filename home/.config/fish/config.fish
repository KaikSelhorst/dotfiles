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
