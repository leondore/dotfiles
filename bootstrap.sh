#!/usr/bin/env bash
# Generic first-boot bootstrap script for Ubuntu (cloud-init, Incus containers, VMs, WSL).
# Clones this repo into ~/.dotfiles and runs install.sh. Output is logged to
# ~/dotfiles-bootstrap.log.
#
# Examples:
#   curl -fsSL https://raw.githubusercontent.com/leondore/dotfiles/main/bootstrap.sh | bash
#   CLAUDE_PROFILE=work bash bootstrap.sh
#   DOTFILES_USER=ldore TOOLS="go php docker tailscale" bash bootstrap.sh
set -euo pipefail

REPO="${DOTFILES_REPO:-https://github.com/leondore/dotfiles.git}"
export CLAUDE_PROFILE="${CLAUDE_PROFILE:-personal}"

run() {
  set -euo pipefail
  export HOME="${HOME:-$(getent passwd "$(id -un)" | cut -d: -f6)}"
  cd "$HOME"
  {
    echo "[$(date -Is)] dotfiles bootstrap starting"
    if [ -d "$HOME/.dotfiles/.git" ]; then
      git -C "$HOME/.dotfiles" pull -q --ff-only
    else
      git clone -q --depth 1 "$1" "$HOME/.dotfiles"
    fi
    bash "$HOME/.dotfiles/install.sh"
    echo "[$(date -Is)] dotfiles bootstrap finished"
  } 2>&1 | tee -a "$HOME/dotfiles-bootstrap.log"
}

if [ "$(id -u)" -eq 0 ]; then
  if ! command -v git >/dev/null 2>&1 || ! command -v sudo >/dev/null 2>&1; then
    apt-get update -qq
    DEBIAN_FRONTEND=noninteractive apt-get install -y -qq git sudo ca-certificates
  fi

  TARGET_USER="${DOTFILES_USER:-}"
  if [ -z "$TARGET_USER" ]; then
    if id ubuntu >/dev/null 2>&1; then
      TARGET_USER=ubuntu
    else
      TARGET_USER="$(awk -F: '$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false)$/ { print $1; exit }' /etc/passwd)"
    fi
  fi
  if [ -z "$TARGET_USER" ] || ! id "$TARGET_USER" >/dev/null 2>&1; then
    echo "bootstrap.sh: could not determine target non-root user; set DOTFILES_USER=<user>" >&2
    exit 1
  fi

  # Forward configuration via environment (keeps secrets like TAILSCALE_AUTHKEY out of argv).
  preserve=(CLAUDE_PROFILE)
  for var in TOOLS NODE_VERSION PHP_VERSION TAILSCALE_AUTHKEY TAILSCALE_TAGS TAILSCALE_HOSTNAME FORCE_TAILSCALE; do
    if [ -n "${!var+x}" ]; then
      export "$var"
      preserve+=("$var")
    fi
  done
  preserve_csv="$(IFS=,; echo "${preserve[*]}")"

  sudo --preserve-env="$preserve_csv" -u "$TARGET_USER" -H \
    bash -c "$(declare -f run); run $(printf '%q' "$REPO")"
else
  run "$REPO"
fi
