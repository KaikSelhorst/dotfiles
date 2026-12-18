#
# ~/.bashrc
#

# Claude Code: config in ~/.ai/claude (same as fish and the niri session)
export CLAUDE_CONFIG_DIR="$HOME/.ai/claude"
export PATH="$HOME/.local/bin:$PATH"

# If not running interactively, don't do anything
[[ $- != *i* ]] && return

alias ls='ls --color=auto'
alias grep='grep --color=auto'
PS1='[\u@\h \W]\$ '
