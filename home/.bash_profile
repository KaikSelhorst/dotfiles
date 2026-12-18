#
# ~/.bash_profile (fish is the login shell; this is the fallback if it is ever switched back)
#

[[ -f ~/.bashrc ]] && . ~/.bashrc

# Start niri when logging in on tty1
if [[ $- == *i* && -z ${WAYLAND_DISPLAY:-} && $(tty) == /dev/tty1 ]]; then
  exec niri-session -l
fi
