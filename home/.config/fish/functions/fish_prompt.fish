# Minimal prompt:  ~/p/dotfiles main ›
# directory, git branch (dimmer, only inside a repo), exit code only when the last command failed.
# Colors: theme_prompt_* from the current theme (`theme` command).
function fish_prompt
    set -l last $status
    set_color $theme_prompt_dir
    echo -n (prompt_pwd)
    set_color $theme_prompt_git
    echo -n (fish_git_prompt ' %s')
    if test $last -ne 0
        set_color --bold $theme_prompt_status
        echo -n " $last"
    end
    set_color normal
    set_color $theme_prompt_mark
    echo -n ' › '
    set_color normal
end
