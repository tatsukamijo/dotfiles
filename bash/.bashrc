# ~/.bashrc: executed by bash(1) for non-login shells.

# If not running interactively, don't do anything
case $- in
    *i*) ;;
      *) return;;
esac

# Linger keeps the per-user systemd manager and /run/user/$UID alive after the
# last logout. Without it both are torn down when the last SSH connection drops
# (e.g. the Mac sleeps), killing everything under the manager. The socket move
# and the cgroup cap below each tie tmux to the manager, so both require linger;
# with linger off we fall back to defaults and tmux survives (losing the cap).
# Enable per node: `loginctl enable-linger`.
_linger=no
command -v loginctl >/dev/null 2>&1 \
    && _linger=$(loginctl show-user "$USER" -p Linger --value 2>/dev/null)

# tmux socket in the per-user runtime dir, not /tmp: on shared login nodes
# (NYU Torch) something prunes /tmp, the server's socket vanishes, and the
# still-running sessions become unreachable. /run/user/$UID is private and,
# with linger, outlives logout. Lost a socket anyway?
# `kill -USR1 <tmux server pid>` makes the server recreate it.
if [ "$_linger" = yes ] && [ -n "$XDG_RUNTIME_DIR" ] && [ -d "$XDG_RUNTIME_DIR" ] && [ -w "$XDG_RUNTIME_DIR" ]; then
    export TMUX_TMPDIR="$XDG_RUNTIME_DIR"
fi

# ============================================================
# Login node protection
#
# On login hosts (aic-login-*), interactive shells get:
#   1. cgroup hard cap via systemd --user scope (CPU/memory/pids)
#   2. auto-nice on build/install tools so child compiles inherit
#   3. status banner showing load + own footprint
#
# Escape hatches:
#   NO_CAP=1 bash       — start one bypass shell (cap off)
#   command pip ...     — invoke a tool without the nice wrapper
# Inspect:  systemctl --user status login-cap.slice
# ============================================================
if [[ "$(hostname)" == *login* ]]; then

    # --- Tier 1: cgroup hard cap (re-exec interactive shell) ---
    # CPUQuota=400% = max 4 cores; MemoryMax=48G hard ceiling.
    # OOMPolicy=continue: when the OOM killer takes one process, the rest of the
    # scope (tmux, editors) survives; systemd's default (stop) kills them all.
    # Skipped without linger: the scope belongs to the per-user systemd, which
    # otherwise exits with the last session and takes tmux down with it.
    # Prevents accidental login-node overload (rogue parallel compiles,
    # pip building wheels with cc1plus x N, etc.). Child processes inherit.
    if [ -z "$CGROUP_CAPPED" ] && [ -z "$NO_CAP" ] \
       && [ -z "$BASH_EXECUTION_STRING" ] \
       && [ "$_linger" = yes ] \
       && command -v systemd-run >/dev/null 2>&1 \
       && case "$(systemctl --user is-system-running 2>/dev/null)" in
              running|degraded) true ;; *) false ;; esac; then  # degraded = a unit failed (e.g. OOM)
        export CGROUP_CAPPED=1
        shopt -q login_shell && _lflag=-l || _lflag=-i
        exec systemd-run --user --scope --quiet \
            --slice=login-cap.slice \
            -p CPUQuota=400% \
            -p MemoryHigh=24G \
            -p MemoryMax=48G \
            -p OOMPolicy=continue \
            -p TasksMax=4096 \
            bash $_lflag
    fi

    # --- Tier 2: auto-nice heavy build/install tools ---
    # Aliases only fire for direct invocation; child gcc/cc1plus inherit
    # niceness from the parent (make/cmake/pip/uv), which is what we want.
    for _cmd in pip pip3 uv pdm poetry conda mamba \
                make cmake ninja cargo \
                npm pnpm yarn bazel meson; do
        alias "$_cmd"="nice -n 19 ionice -c3 command $_cmd"
    done
    unset _cmd

fi
unset _linger

# --- Shell-start status banner (all hosts) ---
# Shows host load + own footprint on every interactive shell start.
# Compute-node-aware: cap badge and "switch nodes" hint only fire on login.
_status_banner() {
    local load1 ncpu myproc mycpu myrss mystale
    load1=$(awk '{print int($1)}' /proc/loadavg)
    ncpu=$(nproc 2>/dev/null || echo 1)
    myproc=$(ps -u "$USER" --no-headers 2>/dev/null | wc -l)
    mycpu=$(ps -u "$USER" -o pcpu= 2>/dev/null | awk '{s+=$1} END{print int(s)}')
    myrss=$(ps -u "$USER" -o rss= 2>/dev/null | awk '{s+=$1} END{printf "%.0f", s/1024/1024}')
    mystale=$(ps -u "$USER" -o etimes= 2>/dev/null | awk '$1>86400 {n++} END{print n+0}')
    printf '\033[90m[%s] load=%d/%d  mine: %d procs / %d%%CPU / %sG RAM' \
        "$(hostname -s)" "$load1" "$ncpu" "$myproc" "$mycpu" "$myrss"
    [ "$mystale" -gt 0 ] && printf '  WARN: %d stale>24h' "$mystale"
    printf '\033[0m\n'
    if [[ "$(hostname)" == *login* ]]; then
        [ "$load1" -gt 15 ] && \
            printf '\033[33m! high load — consider another login node\033[0m\n'
        [ -n "$CGROUP_CAPPED" ] && \
            printf '\033[90mshell capped: 4 CPU / 48G mem  (NO_CAP=1 bash to bypass)\033[0m\n'
    fi
}
_status_banner
unset -f _status_banner

# --- Cross-host helpers ---
# Inspect own processes; clean up stale ones.
myprocs() {
    case "${1:-top}" in
        top)
            ps -u "$USER" -o pid,etime,pcpu,pmem,stat,comm --no-headers --sort=-pcpu | head -20 ;;
        old)
            # show only procs older than 24h (etime contains '-' for days, or HH:MM:SS form)
            ps -u "$USER" -o pid,etime,pcpu,stat,comm --no-headers --sort=-etime \
                | awk '$2~/-/ || $2~/^[0-9]+:[0-9]{2}:[0-9]{2}$/' ;;
        kill-stale)
            local days=${2:-3} secs pids
            secs=$((days*86400))
            pids=$(ps -u "$USER" -o pid,etimes,comm --no-headers \
                | awk -v t="$secs" '$2>t && $3!~/^(tmux:|sshd|bash|systemd|\(sd-pam\))/ {print $1}')
            if [ -z "$pids" ]; then
                echo "no procs older than ${days}d"
                return 0
            fi
            echo "TERM-ing these in 3s (Ctrl-C to abort):"
            ps -p "$(echo $pids | tr ' ' ',')" -o pid,etime,comm
            sleep 3
            echo "$pids" | xargs kill -TERM
            echo "sent SIGTERM to $(echo $pids | wc -w) procs" ;;
        *)
            echo "usage: myprocs {top|old|kill-stale [days]}" >&2
            return 2 ;;
    esac
}

# History settings
HISTCONTROL=ignoreboth:erasedups
shopt -s histappend
HISTSIZE=10000
HISTFILESIZE=20000

# Check window size after each command
shopt -s checkwinsize

# Make less more friendly for non-text input files
[ -x /usr/bin/lesspipe ] && eval "$(SHELL=/bin/sh lesspipe)"

# Chroot prompt
if [ -z "${debian_chroot:-}" ] && [ -r /etc/debian_chroot ]; then
    debian_chroot=$(cat /etc/debian_chroot)
fi

# Enable color support
if [ -x /usr/bin/dircolors ]; then
    test -r ~/.dircolors && eval "$(dircolors -b ~/.dircolors)" || eval "$(dircolors -b)"
    alias ls='ls --color=auto'
    alias grep='grep --color=auto'
    alias fgrep='fgrep --color=auto'
    alias egrep='egrep --color=auto'
fi

# Aliases
alias ll='ls -alF'
alias la='ls -A'
alias l='ls -CF'
alias cls='clear'
# open(): a function, defined with the other DISPLAY-aware helpers below.

# Directory navigation
alias ..='cd ..'
alias ...='cd ../..'
alias ....='cd ../../..'
alias dot='cd ~/dotfiles'

# Alert alias for long running commands
alias alert='notify-send --urgency=low -i "$([ $? = 0 ] && echo terminal || echo error)" "$(history|tail -n1|sed -e '\''s/^\s*[0-9]\+\s*//;s/[;&|]\s*alert$//'\'')"'

# Load bash aliases if exists
if [ -f ~/.bash_aliases ]; then
    . ~/.bash_aliases
fi

# Git branch name visualization
function parse_git_branch {
    git branch --no-color 2> /dev/null | sed -e '/^[^*]/d' -e 's/* \(.*\)/ [\1]/'
}

function promps {
    local BLUE="\[\e[1;34m\]"
    local GREEN="\[\e[1;32m\]"
    local WHITE="\[\e[00m\]"
    # Terminal title is set by __clipimg_prompt below (hostname, not cwd) so
    # the Mac-side Hammerspoon clipboard router can identify the remote.
    local BASE="\u@\h"
    PS1="${GREEN}${BASE}${WHITE}:${BLUE}\w${GREEN}\$(parse_git_branch)${BLUE}\$${WHITE} "
}
promps

gc() {
  # Flags:
  #   -y, --yes           : skip the interactive prompt, auto-accept generated message
  #   -m, --message MSG   : skip AI generation, use literal MSG as the commit message
  #   -i, --intent  TEXT  : pass intent to the generator (skips interactive intent prompt)
  #   -h, --help          : show this help
  # Non-TTY stdin (piped / agent) implies -y.
  local literal_msg=""
  local intent_arg=""
  local auto_yes=0
  while (( $# )); do
    case "$1" in
      -y|--yes)     auto_yes=1; shift ;;
      -m|--message) literal_msg="$2"; auto_yes=1; shift 2 ;;
      -i|--intent)  intent_arg="$2"; shift 2 ;;
      -h|--help)
        cat <<'GC_HELP'
Usage: gc [OPTIONS]

  Stage-aware commit helper. Generates a conventional-commits message
  via Claude Haiku from the staged diff, then prompts for confirmation.

Options:
  -y, --yes           Skip the interactive prompt; auto-accept.
  -m, --message MSG   Skip AI generation; use MSG as the commit message.
  -i, --intent TEXT   Pass intent to the generator (skips interactive intent
                      prompt). Combine with -y for non-interactive runs.
  -h, --help          Show this help.

Notes:
  - When stdin is not a TTY (piped / agent invocation), behaves as if -y.
  - Without flags, runs the original interactive flow.
GC_HELP
        return 0 ;;
      *) echo "gc: unknown flag: $1" >&2; return 2 ;;
    esac
  done

  # If stdin isn't a tty, we can't prompt — auto-accept.
  [[ ! -t 0 ]] && auto_yes=1

  local diff=$(git diff --cached)
  if [[ -z "$diff" ]]; then
    echo "Nothing staged"
    return 1
  fi

  # Literal-message path: skip AI entirely.
  if [[ -n "$literal_msg" ]]; then
    git commit -m "$literal_msg"
    return $?
  fi

  local ANTHROPIC_API_KEY
  if [[ -f ~/.anthropic_api_key ]]; then
    ANTHROPIC_API_KEY=$(tr -d '[:space:]' < ~/.anthropic_api_key)
  fi
  # Without an API key, fall back to the Claude Code CLI (subscription login,
  # e.g. CLAUDE_CODE_OAUTH_TOKEN from `claude setup-token` for unattended use).
  local use_claude_cli=0
  if [[ -z "$ANTHROPIC_API_KEY" ]]; then
    if command -v claude >/dev/null 2>&1; then
      use_claude_cli=1
    else
      echo "No API key found at ~/.anthropic_api_key and no claude CLI on PATH"
      return 1
    fi
  fi

  # Limit diff but keep motivation clues
  local diff_excerpt=$(
    echo "$diff" | awk '
      NR<=200 {print}
      {buf[NR%200]=$0}
      END{
        if (NR>400) {
          print "\n--- snip ---\n"
          for (i=NR-199;i<=NR;i++) print buf[i%200]
        }
      }'
  )

  generate_msg() {
    local intent="$1"

    local prompt="You are generating a git commit message.

Internally infer the primary motivation behind this change (problem, improvement, or reason),
but DO NOT include that reasoning in the output.

Output ONLY a single conventional commit message line.

Commit format:
type(scope): description

Commit types:
- feat: new behavior or capability
- fix: incorrect or broken behavior
- perf: performance improvement
- style: formatting, whitespace, indentation or visual-only UI changes with no behavior or UX impact
- refactor: behavior-preserving internal change
- chore: tooling, config, dependencies, CI, scripts, non-product code
- docs: documentation only
- test: tests only

Type selection guide:
- feat/fix/perf: observable behavior or performance change
- refactor: structural or clarity improvement with no behavior change
- style: purely formatting, no semantic meaning
- chore: non-product code or tooling
- docs/test: documentation or tests only

Rules:
- Output exactly ONE line
- No preface, no explanation, no labels
- No markdown, no quotes, no backticks
- Describe the problem being addressed or benefit achieved
- Prefer architectural or behavioral meaning over raw diff summary
- Scope is optional; omit it if it does not clearly add information
- If present, scope must be conceptual, not a filename or directory
- Use abstraction level appropriate for git history
- If unsure, choose the most user-impacting type

Examples (for style and abstraction only, do not copy content):
- perf(controller): reduce control loop latency
- refactor(policy): clarify action timing semantics
- fix: prevent crash on empty input
- style(nvim): adjust statusline color scheme"

    if [[ -n "$intent" ]]; then
      prompt="$prompt

User-provided intent:
$intent"
    fi

    if (( use_claude_cli )); then
      # Run outside the repo so the CLI does not load project context; no tools needed.
      printf '%s\n\nDiff:\n%s\n' "$prompt" "$diff_excerpt" \
        | (cd /tmp && claude -p --model haiku --tools "" 2>/dev/null) \
        | sed 's/^```//;s/```$//;s/`//g' \
        | grep -v '^[[:space:]]*$' \
        | head -1
      return
    fi

    curl -s https://api.anthropic.com/v1/messages \
      -H "x-api-key: $ANTHROPIC_API_KEY" \
      -H "anthropic-version: 2023-06-01" \
      -H "content-type: application/json" \
      -d "$(jq -n \
        --arg prompt "$prompt" \
        --arg diff "$diff_excerpt" \
        '{
          model: "claude-haiku-4-5-20251001",
          max_tokens: 80,
          messages: [
            {role: "user", content: ($prompt + "\n\nDiff:\n" + $diff)}
          ]
        }')" \
      | jq -r '.content[0].text // .error.message' \
      | sed 's/^```//;s/```$//;s/`//g' \
      | head -1
  }

  local start=$(date +%s.%N)
  local msg=$(generate_msg "$intent_arg")
  local elapsed=$(echo "$(date +%s.%N) - $start" | bc)

  # Non-interactive path: print the message + commit directly.
  if (( auto_yes )); then
    echo -e "\033[90m(${elapsed}s)\033[0m"
    echo -e "\033[38;5;159m$msg\033[0m"
    git commit -m "$msg"
    return $?
  fi

  while true; do
    echo -e "\033[90m(${elapsed}s)\033[0m"
    echo -e "\033[38;5;159m$msg\033[0m"
    read -n1 -p "[Enter/e/i/n] " k
    echo

    case $k in
      "")  git commit -m "$msg"; break ;;
      e)   git commit -e -m "$msg"; break ;;
      n)   break ;;
      i)
        read -p "Intent: " intent
        [[ -z "$intent" ]] && continue
        start=$(date +%s.%N)
        msg=$(generate_msg "$intent")
        elapsed=$(echo "$(date +%s.%N) - $start" | bc)
        ;;
    esac
  done
}



# Utility functions
mkcd() { mkdir -p "$1" && cd "$1"; }

# Fallback Ollama: the CUDA build on :11435 used by the Claude Code fallback.
# Bare `ollama` is the old system binary/server (:11434); this targets the
# right binary + host. See dotfiles/docs/claude-code-fallback.md.
ollama-fb() { OLLAMA_HOST=127.0.0.1:11435 "$HOME/.ollama-cuda/bin/ollama" "$@"; }

extract() {
  if [ -z "$1" ]; then
    echo "Usage: extract <archive-file>"
    return 1
  fi

  # Get archive basename without extension
  local archive="$1"
  local dirname="${archive%.*}"

  # For double extensions like .tar.gz, remove both
  case "$archive" in
    *.tar.gz|*.tar.bz2|*.tar.xz)
      dirname="${archive%.tar.*}"
      ;;
  esac

  # Create target directory and extract into it
  mkdir -p "$dirname"

  case $1 in
    *.tar.gz|*.tgz)  tar xzf "$archive" -C "$dirname" ;;
    *.tar.bz2|*.tbz) tar xjf "$archive" -C "$dirname" ;;
    *.tar.xz)        tar xJf "$archive" -C "$dirname" ;;
    *.tar)           tar xf "$archive" -C "$dirname" ;;
    *.zip)           unzip -q "$archive" -d "$dirname" ;;
    *.gz)            gunzip -c "$archive" > "$dirname/${archive%.gz}" ;;
    *.bz2)           bunzip2 -c "$archive" > "$dirname/${archive%.bz2}" ;;
    *.rar)           unrar x "$archive" "$dirname/" ;;
    *.7z)            7z x "$archive" -o"$dirname" ;;
    *)               echo "Unknown archive format: $1"; rmdir "$dirname" 2>/dev/null; return 1 ;;
  esac

  echo "Extracted to: $dirname/"
}

# OSC 52 clipboard copy for tmux over SSH (used by tmux.conf)
yank() {
  local data=$(cat)
  local tty=$(tmux display-message -p '#{pane_tty}')
  printf '\033Ptmux;\033\033]52;c;%s\007\033\\' "$(echo -n "$data" | base64 -w 0)" > "$tty"
}

# Virtual Desktop Docker (vdd) - Smart wrapper for rdp-ssh
VDD_DEFAULT_SESSION="desktop-$USER"
VDD_BASE_PORT=6090

# Check if a session is already running on the remote host
_vdd_is_running() {
  local host="$1"
  local session="$2"
  rdp-ssh -a "$host" list 2>/dev/null | grep -q "^$session"
}

# Check if a local port is already in use
_vdd_port_in_use() {
  local port="$1"
  lsof -i ":$port" -sTCP:LISTEN -t >/dev/null 2>&1
}

# Find next available port starting from base port
_vdd_find_free_port() {
  local base_port="${1:-$VDD_BASE_PORT}"
  local port=$base_port
  while _vdd_port_in_use "$port"; do
    ((port++))
  done
  echo "$port"
}

# Smart wrapper for rdp-ssh that auto-detects whether to start or connect
# Usage:
#   vdd <ssh-host> [session-name] [extra-rdp-ssh-options...]
#   vdd -n <ssh-host> [session-name]  # no port forwarding (for 2nd+ terminal)
vdd() {
  local no_forward=false
  local host=""
  local session=""
  local extra_opts=""

  # Parse -n flag for no port forwarding
  if [[ "$1" == "-n" ]]; then
    no_forward=true
    shift
  fi

  host="${1:?SSH host required}"
  session="${2:-$VDD_DEFAULT_SESSION}"
  shift 2 2>/dev/null || shift 1
  extra_opts="$@"

  # Auto-detect: connect if running, start if not
  local action=""
  if _vdd_is_running "$host" "$session"; then
    action="connect"
  else
    action="start"
  fi

  # Handle port forwarding
  local port_opts=""
  if $no_forward; then
    echo "→ ${action}ing session '$session' on $host (no port forwarding)..."
  else
    # Check if default port is in use, find alternative if needed
    if _vdd_port_in_use "$VDD_BASE_PORT"; then
      local free_port=$(_vdd_find_free_port)
      echo "→ ${action}ing session '$session' on $host (port $VDD_BASE_PORT in use, using $free_port)..."
      port_opts="-p $free_port"
    else
      echo "→ ${action}ing session '$session' on $host..."
    fi
  fi

  rdp-ssh -n "$session" -a "$host" $port_opts $extra_opts "$action"
}

# Open files in parent nvim from :terminal
# - nvim FILE       → open in a new vertical split (like neo-tree 's')
# - nvim -e FILE    → reuse an existing editor window
#                     (skips :terminal and Claude Code panes); else new vsplit
if [[ -n "$NVIM" ]]; then
  nvim() {
    local mode='split'
    if [[ "$1" == "-e" || "$1" == "--edit" ]]; then
      mode='edit'
      shift
    fi
    if [[ $# -eq 0 ]]; then
      return 0
    fi
    local f abs
    for f in "$@"; do
      case "$f" in
        /*) abs="$f" ;;
        *)  abs="$PWD/$f" ;;
      esac
      command nvim --server "$NVIM" --remote-send \
        "<Cmd>lua _G.OpenFromTerm([==[${abs}]==], [==[${mode}]==])<CR>" 2>/dev/null
    done
  }
fi

# Bash completion
if ! shopt -oq posix; then
  if [ -f /usr/share/bash-completion/bash_completion ]; then
    . /usr/share/bash-completion/bash_completion
  elif [ -f /etc/bash_completion ]; then
    . /etc/bash_completion
  fi
fi

# Cargo (Rust)
[ -f "$HOME/.cargo/env" ] && . "$HOME/.cargo/env"

# SSH agent forwarding fix for tmux
if [ -n "$SSH_AUTH_SOCK" ] && [ "$SSH_AUTH_SOCK" != "$HOME/.ssh/ssh_auth_sock" ]; then
    ln -sf "$SSH_AUTH_SOCK" "$HOME/.ssh/ssh_auth_sock"
fi
export SSH_AUTH_SOCK="$HOME/.ssh/ssh_auth_sock"

# miyabi HPC: auto-answer the TOTP "Verification code:" prompt for plain
# ssh/scp/sftp. Commands whose args reference the miyabi host are routed through
# ssh-totp (a pty driver that types the current code); everything else falls
# straight through to the real binary. Needs the secret at ~/.config/miyabi/secret.
if [ -x "$HOME/.local/bin/ssh-totp" ]; then
    _miyabi_wrap() {
        local bin="$1"; shift
        local a
        for a in "$@"; do
            case "$a" in
                miyabi|miyabi:*|miyabi-g*|*@miyabi*|*miyabi*.jcahpc.jp*)
                    command ssh-totp "$bin" "$@"; return ;;
            esac
        done
        command "$bin" "$@"
    }
    ssh()  { _miyabi_wrap ssh  "$@"; }
    scp()  { _miyabi_wrap scp  "$@"; }
    sftp() { _miyabi_wrap sftp "$@"; }
    # rsync can't use the pty (its protocol needs clean pipes over ssh), so route
    # miyabi transfers through ssh with an SSH_ASKPASS helper instead.
    rsync() {
        local a
        for a in "$@"; do
            case "$a" in
                miyabi:*|miyabi-g*:*|*@miyabi*:*|*miyabi*.jcahpc.jp:*)
                    local rsh=ssh
                    command -v setsid >/dev/null 2>&1 && rsh="setsid -w ssh"
                    SSH_ASKPASS="$HOME/.local/bin/miyabi-askpass" \
                    SSH_ASKPASS_REQUIRE=force \
                    DISPLAY="${DISPLAY:-:0}" \
                    command rsync -e "$rsh" "$@"
                    return ;;
            esac
        done
        command rsync "$@"
    }
fi

# Pixi
export PATH="$HOME/.pixi/bin:$PATH"
export PATH="$HOME/.pixi/envs/nodejs/bin:$PATH"
# if command -v pixi &> /dev/null; then
#     eval "$(pixi completion --shell bash)"
# fi

if command -v pixi >/dev/null 2>&1; then
    # Cache under XDG cache dir, not /tmp: on shared login nodes (e.g. NYU
    # torch) /tmp is a small tmpfs that fills up, so the write failed, the
    # 0-byte file was never -s, and every shell start re-ran `pixi completion`
    # (a multi-second hang). XDG_CACHE_HOME falls back to ~/.cache.
    _pixi_comp="${XDG_CACHE_HOME:-$HOME/.cache}/pixi-completion.bash"
    if [ ! -s "$_pixi_comp" ]; then
        mkdir -p "$(dirname "$_pixi_comp")" 2>/dev/null
        timeout 3 pixi completion --shell bash > "$_pixi_comp" 2>/dev/null || true
    fi
    [ -s "$_pixi_comp" ] && source "$_pixi_comp"
fi

# Local bin
export PATH="$HOME/.local/bin:$PATH"

# ANTHROPIC_API_KEY is intentionally NOT exported to the environment
# (so tools like happy don't auto-prefer the API over a subscription).
# The `gc` function reads it on demand from ~/.anthropic_api_key (key only, no `export`).

# Claude Code: enable experimental Agent Teams feature
export CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1

# Mac-side Hammerspoon (Cmd+Ctrl+V) routes a clipboard image to the focused
# SSH host via `pngpaste - | ssh <alias> clipimg-recv`. To make that work:
#  1. Title the outer terminal with `hostname -s` so HS can detect the target.
#  2. Persist the current $DISPLAY (which changes across virtual_desktop_docker
#     sessions) to a file the receiver script reads.
__clipimg_prompt() {
    printf '\033]0;%s\007' "$(hostname -s)"
    [ -n "$DISPLAY" ] && {
        mkdir -p "$HOME/.cache"
        printf '%s' "$DISPLAY" > "$HOME/.cache/current-display"
    }
}
case "$TERM" in
    xterm*|rxvt*|tmux*|screen*|alacritty*|ghostty*|wezterm*)
        PROMPT_COMMAND="__clipimg_prompt${PROMPT_COMMAND:+;$PROMPT_COMMAND}"
        ;;
esac

# Sanity check: dump current X clipboard image to a file and echo the path.
clipimg() {
    local out="${1:-/tmp/clip-$(date +%s).png}"
    if xclip -selection clipboard -t image/png -o > "$out" 2>/dev/null && [ -s "$out" ]; then
        echo "$out"
    else
        echo "no image in clipboard" >&2
        rm -f "$out"
        return 1
    fi
}

# `open FILE|URL` — xdg-open, but with an X display resolved first.
# A shell started by `vdd` / rdp-ssh gets `DISPLAY=:N` exported; a plain
# `ssh <host>` shell does not, and xdg-open still exits 0 while the viewer dies
# on stderr with "cannot open display" — so `open fig.png` looks like it did
# nothing. Candidates, first live one wins:
#   $DISPLAY → $VDD_SESSION's container → a desktop-* container named after
#   $USER → ~/.cache/current-display (last display a shell of ours saw)
# Liveness is checked, so a stale entry left by a stopped container does not
# swallow the window. An unrelated desktop-* container is never picked: that
# would throw the window onto someone else's noVNC session. Pin the desktop in
# ~/.bashrc.local when it is not named after the remote account
# (vdd names it desktop-$USER of the *Mac*, e.g. `export VDD_SESSION=desktop-tatsuya`).
# Viewers are detached; their stderr goes to ~/.cache/open.log.
#   open fig.png          auto-resolve
#   open -d :3 fig.png    force a display
_x_display_live() {
    local n="${1#:}"; n="${n%%.*}"
    [ -S "/tmp/.X11-unix/X$n" ] || return 1
    command -v xdpyinfo >/dev/null 2>&1 || return 0
    if command -v timeout >/dev/null 2>&1; then
        DISPLAY=":$n" timeout 3 xdpyinfo >/dev/null 2>&1
    else
        DISPLAY=":$n" xdpyinfo >/dev/null 2>&1
    fi
}

_x_container_display() {
    command -v docker >/dev/null 2>&1 || return 1
    docker inspect "$1" --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
        | sed -n 's/^DISPLAY=//p' | head -n 1
}

# Echoes the display, plus a tab and the container name when one was matched.
_x_display() {
    local name disp
    if [ -n "$DISPLAY" ] && _x_display_live "$DISPLAY"; then
        printf '%s' "$DISPLAY"; return 0
    fi
    for name in ${VDD_SESSION:-} $(docker ps --filter name=desktop- --format '{{.Names}}' 2>/dev/null | grep -F "$USER"); do
        disp=$(_x_container_display "$name")
        [ -n "$disp" ] && _x_display_live "$disp" && { printf '%s\t%s' "$disp" "$name"; return 0; }
    done
    if [ -r "$HOME/.cache/current-display" ]; then
        disp=$(cat "$HOME/.cache/current-display")
        [ -n "$disp" ] && _x_display_live "$disp" && { printf '%s' "$disp"; return 0; }
    fi
    return 1
}

open() {
    local disp="" via="" found f running
    [ "$1" = "-d" ] && { disp="$2"; shift 2; }
    [ $# -gt 0 ] || { echo "usage: open [-d :N] FILE|URL..." >&2; return 2; }

    for f in "$@"; do
        case "$f" in
            *://*) ;;  # URL: xdg-open routes it by scheme
            *) [ -e "$f" ] || { echo "open: no such file: $f" >&2; return 1; } ;;
        esac
    done

    mkdir -p "$HOME/.cache"
    if [ -z "$disp" ]; then
        if ! found=$(_x_display); then
            echo "open: no live X display." >&2
            echo "  start one from the Mac:  vdd $(hostname -s)" >&2
            running=$(docker ps --filter name=desktop- --format '{{.Names}}' 2>/dev/null | paste -sd' ' -)
            [ -n "$running" ] && echo "  desktops here:           $running  (pin with VDD_SESSION=<name>)" >&2
            echo "  or force one:            open -d :N $1" >&2
            return 1
        fi
        disp=${found%%$'\t'*}
        via=${found#*$'\t'}; [ "$via" = "$disp" ] && via=""
        [ "$disp" != "$DISPLAY" ] &&
            echo "open: -> $disp${via:+ ($via)}  (export DISPLAY=$disp to make it stick)"
        printf '%s' "$disp" > "$HOME/.cache/current-display"
    fi

    DISPLAY="$disp" setsid xdg-open "$@" </dev/null >/dev/null 2>>"$HOME/.cache/open.log" &
    disown 2>/dev/null
}

# Load local overrides
[ -f ~/.bashrc.local ] && . ~/.bashrc.local

# NYU Torch: $HOME has a 30k-file quota — keep caches/tmp on scratch
if [ -d "/scratch/$USER" ]; then
    export PIXI_CACHE_DIR=/scratch/$USER/cache/rattler
    export XDG_CACHE_HOME=/scratch/$USER/cache
    export CLAUDE_CODE_TMPDIR=/scratch/$USER/claude_tmp
fi
