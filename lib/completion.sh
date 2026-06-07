#!/usr/bin/env bash
#
# lib/completion.sh — shell completion scripts for bash, zsh, and fish.
#   pcfcensus completion bash >> ~/.bashrc
#   pcfcensus completion zsh  > ~/.zfunc/_pcfcensus
#   pcfcensus completion fish > ~/.config/fish/completions/pcfcensus.fish
#
# Sourced by pcfcensus; requires lib/common.sh.

_COMPLETION_COMMANDS="scan configure config doctor demo profiles upload schedule upgrade completion version help"
_COMPLETION_FLAGS="--profile --dry-run --config --org --space --deployment --app --perf-days --output --dest --format --insecure --fixtures --quiet --verbose --no-color --no-progress --help --version"

cmd_completion() {
  case "${1:-}" in
    bash) _completion_bash ;;
    zsh)  _completion_zsh ;;
    fish) _completion_fish ;;
    *) usage_error "completion needs a shell: bash|zsh|fish" ;;
  esac
}

_completion_bash() {
  cat <<EOF
# pcfcensus bash completion
_pcfcensus() {
  local cur prev cmds flags
  cur="\${COMP_WORDS[COMP_CWORD]}"; prev="\${COMP_WORDS[COMP_CWORD-1]}"
  cmds="${_COMPLETION_COMMANDS}"
  flags="${_COMPLETION_FLAGS}"
  case "\$prev" in
    --format) COMPREPLY=( \$(compgen -W "table json" -- "\$cur") ); return ;;
    --profile|-p) COMPREPLY=( \$(compgen -W "\$(ls "\${XDG_CONFIG_HOME:-\$HOME/.config}/pcfcensus/profiles" 2>/dev/null | sed 's/\.env\$//')" -- "\$cur") ); return ;;
    completion) COMPREPLY=( \$(compgen -W "bash zsh fish" -- "\$cur") ); return ;;
  esac
  if [ "\$COMP_CWORD" -eq 1 ]; then COMPREPLY=( \$(compgen -W "\$cmds" -- "\$cur") )
  else COMPREPLY=( \$(compgen -W "\$flags" -- "\$cur") ); fi
}
complete -F _pcfcensus pcfcensus
EOF
}

_completion_zsh() {
  cat <<EOF
#compdef pcfcensus
# pcfcensus zsh completion
_pcfcensus() {
  local -a cmds flags
  cmds=(${_COMPLETION_COMMANDS})
  flags=(${_COMPLETION_FLAGS})
  if (( CURRENT == 2 )); then compadd -- \$cmds
  else
    case "\$words[CURRENT-1]" in
      --format) compadd -- table json ;;
      completion) compadd -- bash zsh fish ;;
      *) compadd -- \$flags ;;
    esac
  fi
}
compdef _pcfcensus pcfcensus
EOF
}

_completion_fish() {
  local c
  cat <<EOF
# pcfcensus fish completion
complete -c pcfcensus -f
EOF
  for c in $_COMPLETION_COMMANDS; do
    printf "complete -c pcfcensus -n '__fish_use_subcommand' -a '%s'\n" "$c"
  done
  cat <<'EOF'
complete -c pcfcensus -l profile -d 'use a profile'
complete -c pcfcensus -l dry-run -d 'read-only connectivity check'
complete -c pcfcensus -l format -a 'table json' -d 'output format'
complete -c pcfcensus -l org -d 'scope to org'
complete -c pcfcensus -l space -d 'scope to space'
complete -c pcfcensus -l deployment -d 'scope to BOSH deployment'
complete -c pcfcensus -l app -d 'scope apps by glob'
complete -c pcfcensus -l dest -d 'upload destination'
EOF
}
