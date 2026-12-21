#!/usr/bin/env bash
# Link this repo's claude/ config into ~/.claude. Existing real files/dirs are moved to <target>.bak-<date>, never deleted.
set -euo pipefail

repo=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
date=$(date +%F)

link() { # link <repo-relative source> <target>
  local src=$repo/$1 target=$2
  mkdir -p "$(dirname "$target")"
  if [[ -L $target && $(readlink "$target") == "$src" ]]; then
    echo "already linked: $target"
    return
  fi
  if [[ -e $target || -L $target ]]; then
    mv -v "$target" "$target.bak-$date"
  fi
  ln -sv "$src" "$target"
}

inform() { # inform <where> <what to add>
  local fmt_bold="\033[1m"
  local fmt_none="\033[0m"
  printf "${fmt_bold}Add this to %s: %s${fmt_none}\n\n" "$1" "$2"
}

link CLAUDE.md "$HOME/.claude/CLAUDE.me.md"
inform 'CLAUDE.md' '@CLAUDE.me.md'

link agents "$HOME/.claude/agents"
link scripts "$HOME/.claude/scripts"
for skill in "$repo"/skills/*/; do
  skill=$(basename "$skill")
  link "skills/$skill" "$HOME/.claude/skills/$skill"
done

link settings.json "$HOME/.claude/settings.me.json"
inform '~/.bashrc' 'claude() { command claude --settings ~/.claude/settings.me.json "$@"; }'

mkdir -p "$HOME/.config/user-tmpfiles.d/" && link tmpfiles.conf "$HOME/.config/user-tmpfiles.d/claude.conf"
cat <<'EOF'
Run this to enable the tmp cleanup
systemctl --user enable --now systemd-tmpfiles-clean.timer systemd-tmpfiles-setup.service
EOF

