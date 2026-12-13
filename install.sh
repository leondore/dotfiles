#!/usr/bin/env bash
# Leon's dev environment: idempotent setup for Ubuntu (containers, VMs, WSL, desktops).
# Safe to re-run: anything already installed is skipped, dotfiles are re-linked.
#
#   bash install.sh                        # the profile's default tools
#   bash install.sh --link-only            # re-link dotfiles & local config only (offline)
#   CLAUDE_PROFILE=work bash install.sh    # work profile, with its smaller tool set
#   TOOLS="go php docker" bash install.sh  # pick the optional tools yourself ("" for none)
#   NODE_VERSION=24 bash install.sh        # pin a Node major instead of latest LTS
#   TAILSCALE_AUTHKEY=... bash install.sh  # join Tailscale unattended (optional TAILSCALE_TAGS)
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: install.sh [--link-only] [-h|--help]

Options:
  --link-only   Only link dotfiles, T3 Antigravity config, git hook, and ~/.gitconfig.local
                (fast, offline; skips package/tool installs and skill syncs)
  -h, --help    Show this help

Environment variables:
  CLAUDE_PROFILE      personal (default) or work; remembered in ~/.config/dotfiles/profile
  TOOLS               space-separated optional tools ("" for none); remembered per machine
  NODE_VERSION        Node version for fnm (default: lts)
  PHP_VERSION         PHP version for herd-lite (default: 8.5)
  TAILSCALE_AUTHKEY   optional Tailscale auth key for unattended join
  TAILSCALE_TAGS      optional comma-separated tags (e.g. tag:dev) when joining with auth key
  TAILSCALE_HOSTNAME  optional tailnet hostname override (default: $(hostname))
  FORCE_TAILSCALE=1   install/join Tailscale even on WSL
EOF
}

LINK_ONLY=0
while [ $# -gt 0 ]; do
  case "$1" in
    --link-only) LINK_ONLY=1 ;;
    -h|--help)   usage; exit 0 ;;
    *) echo "Unknown option '$1' (use --help)" >&2; exit 1 ;;
  esac
  shift
done

DOTFILES="${DOTFILES:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
NODE_VERSION="${NODE_VERSION:-lts}"          # "lts" or any fnm version spec (24, 22.23.3, ...)
PHP_VERSION="${PHP_VERSION:-8.5}"            # php.new / herd-lite build (falls back to 8.4 if unavailable)
NPM_GLOBAL="$HOME/.local/share/npm-global"   # npm globals live outside fnm's per-version dirs
BACKUP_DIR="$HOME/.dotfiles-backup/$(date +%Y%m%d-%H%M%S)"
IS_WSL=0
grep -qi microsoft /proc/version 2>/dev/null && IS_WSL=1

# Claude profile: "personal" links claude/ and agents/AGENTS.md; "work" keeps settings.json
# and user-level agent instructions out of the repo (see the linking step). It also picks the
# default TOOLS below. Remembered per machine so a plain re-run never swaps a work env back to personal.
PROFILE_FILE="$HOME/.config/dotfiles/profile"
SAVED_PROFILE="$(cat "$PROFILE_FILE" 2>/dev/null || true)"
CLAUDE_PROFILE="${CLAUDE_PROFILE:-${SAVED_PROFILE:-personal}}"
case "$CLAUDE_PROFILE" in
  personal|work) ;;
  *) echo "CLAUDE_PROFILE must be 'personal' or 'work', got '$CLAUDE_PROFILE'" >&2; exit 1 ;;
esac

if [ -n "${TAILSCALE+x}" ]; then
  echo "TAILSCALE was replaced by 'tailscale' in TOOLS (and TAILSCALE_AUTHKEY for unattended join)." >&2
  exit 1
fi
if [ -n "${EXTRAS+x}" ]; then
  echo "EXTRAS was renamed to TOOLS, which also covers runtimes (see Profiles in the README)." >&2
  exit 1
fi

# Optional tools: runtimes, services and extras. Everything else (shell setup, gh, neovim,
# Node, Claude Code, agy, browsers, dotfiles) is always installed. The default comes from
# the profile; an explicit TOOLS (even "") wins, and is remembered per machine like the
# profile. A saved list is dropped when the profile changes.
# Opt-in tools (not in default profiles, add to TOOLS when needed): docker, uv, ssh.
TOOLS_KNOWN="go php rust uv docker opencode bat lsd herdr hc t3 executor tailscale ssh"
TOOLS_PERSONAL="go php rust opencode bat lsd herdr hc t3 executor tailscale"
TOOLS_WORK="go php bat lsd herdr hc tailscale"
TOOLS_FILE="$HOME/.config/dotfiles/tools"

if [ -z "${TOOLS+x}" ]; then
  if [ "$CLAUDE_PROFILE" = "$SAVED_PROFILE" ] && [ -f "$TOOLS_FILE" ]; then TOOLS="$(cat "$TOOLS_FILE")"
  elif [ "$CLAUDE_PROFILE" = work ]; then TOOLS="$TOOLS_WORK"
  else TOOLS="$TOOLS_PERSONAL"; fi
fi
read -ra tool_list <<< "$TOOLS"
for t in ${tool_list[@]+"${tool_list[@]}"}; do
  [[ " $TOOLS_KNOWN " == *" $t "* ]] || { echo "Unknown tool '$t' in TOOLS (known: $TOOLS_KNOWN)" >&2; exit 1; }
done
TOOLS="${tool_list[*]+"${tool_list[*]}"}"
if [ "$CLAUDE_PROFILE" = work ] && [[ " $TOOLS " == *" executor "* ]]; then
  echo "executor is personal-only; drop it from TOOLS for CLAUDE_PROFILE=work." >&2
  exit 1
fi

log()  { printf '\n\033[1;34m==>\033[0m %s\n' "$*"; }
skip() { printf '    \033[2m%s already installed, skipping\033[0m\n' "$1"; }
has()  { command -v "$1" >/dev/null 2>&1; }
want() { [[ " $TOOLS " == *" $1 "* ]]; }
ts_joined() { has tailscale && tailscale status --json 2>/dev/null | jq -e '.BackendState == "Running"' >/dev/null; }

# Lines of a packages/*.txt list that apply here, minus comments and blank lines. A line
# tagged only:<profile> or only:<tool> (e.g. only:work, only:php) is kept only for that
# profile, or when that tool is in TOOLS; the tag itself is dropped from the output.
pkg_lines() {
  local line w tag words fields
  while read -r line; do
    read -ra words <<< "${line%%#*}"
    tag="" fields=()
    for w in ${words[@]+"${words[@]}"}; do
      if [[ "$w" == only:* ]]; then tag="${w#only:}"; else fields+=("$w"); fi
    done
    [ ${#fields[@]} -gt 0 ] || continue
    if [ -z "$tag" ] || [ "$tag" = "$CLAUDE_PROFILE" ] || want "$tag"; then
      printf '%s\n' "${fields[*]}"
    fi
  done < "$1"
}

# One flaky download shouldn't stop the rest of the setup: non-critical steps go
# through `try`, failures are collected and reported at the end.
FAILED=()
try() { "$@" || { FAILED+=("$*"); printf '    \033[1;33m! failed:\033[0m %s\n' "$*"; }; }

# Third-party installers love appending to ~/.zshrc / ~/.bashrc. Running them
# with SHELL=/bin/sh makes most of them leave rc files alone; the dotfiles are
# linked last anyway, so anything they write gets backed up and replaced.
installer() { curl -fsSL "$1" | SHELL=/bin/sh "${2:-bash}" -s -- "${@:3}"; }

if [ "$(id -u)" -eq 0 ]; then
  echo "Run this as your normal user (it uses sudo where needed), not as root." >&2
  exit 1
fi

mkdir -p "$HOME/.local/bin" "$HOME/.zsh/completion" "$NPM_GLOBAL"
export PATH="$HOME/.local/bin:$NPM_GLOBAL/bin:$HOME/.cargo/bin:$HOME/go/bin:/usr/local/go/bin:$HOME/.opencode/bin:$PATH"

case "$(uname -m)" in
  x86_64)  GOARCH=amd64 ;;
  aarch64) GOARCH=arm64 ;;
  *) echo "Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

log "Profile: $CLAUDE_PROFILE, tools: ${TOOLS:-(none)}$([ "$LINK_ONLY" -eq 1 ] && echo ' (link-only)' || true)"

if [ "$LINK_ONLY" -eq 0 ]; then

# --- System packages ---------------------------------------------------------
log "System packages"
APT_PKGS=(zsh git git-delta neovim less curl ca-certificates unzip build-essential pkg-config libssl-dev jq ripgrep fd-find)
want bat && APT_PKGS+=(bat)
want lsd && APT_PKGS+=(lsd)
want ssh && APT_PKGS+=(openssh-server)
missing=()
for p in "${APT_PKGS[@]}"; do
  [ "$(dpkg-query -W -f='${Status}' "$p" 2>/dev/null)" = "install ok installed" ] || missing+=("$p")
done
if [ ${#missing[@]} -gt 0 ]; then
  sudo apt-get update -qq
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold "${missing[@]}"
else
  skip "apt packages"
fi
# Ubuntu ships bat as `batcat` and fd as `fdfind`
if want bat && has batcat && ! has bat; then ln -sf "$(command -v batcat)" "$HOME/.local/bin/bat"; fi
if has fdfind && ! has fd; then ln -sf "$(command -v fdfind)" "$HOME/.local/bin/fd"; fi

if want ssh; then
  if [ "$IS_WSL" -eq 1 ]; then
    printf '    \033[2mWSL detected: openssh-server installed without enabling sshd\033[0m\n'
  elif [ -d /run/systemd/system ]; then
    sudo systemctl enable --now ssh >/dev/null 2>&1 || true
  fi
fi

# --- GitHub CLI (gh) ---------------------------------------------------------
log "GitHub CLI (gh)"
install_gh() {
  sudo mkdir -p -m 755 /etc/apt/keyrings &&
  curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg |
    sudo tee /etc/apt/keyrings/githubcli-archive-keyring.gpg >/dev/null &&
  sudo chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg &&
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main\n' \
    "$(dpkg --print-architecture)" |
    sudo tee /etc/apt/sources.list.d/github-cli.list >/dev/null &&
  sudo apt-get update -qq &&
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq gh
}
if has gh; then skip "gh ($(gh --version | head -1 | awk '{print $3}'))"; else try install_gh; fi

# --- zsh -----------------------------------------------------------------------
log "zsh"
ZSH_BIN="$(command -v zsh)"
if [ "$(getent passwd "$(id -un)" | cut -d: -f7)" != "$ZSH_BIN" ]; then
  sudo chsh -s "$ZSH_BIN" "$(id -un)"
else
  skip "zsh as login shell"
fi
if [ -d "$HOME/.zsh/zsh-autosuggestions/.git" ]; then
  git -C "$HOME/.zsh/zsh-autosuggestions" pull -q --ff-only || true
else
  try git clone -q --depth 1 https://github.com/zsh-users/zsh-autosuggestions "$HOME/.zsh/zsh-autosuggestions"
fi

# --- starship --------------------------------------------------------------------
log "starship"
if has starship; then skip starship; else
  try installer https://starship.rs/install.sh sh -y -b "$HOME/.local/bin"
fi

# --- fzf -------------------------------------------------------------------------
# From GitHub releases: Ubuntu's package is too old for `fzf --zsh` (needs 0.48+).
# Lands in ~/.local/bin, which shadows an apt-installed /usr/bin/fzf.
log "fzf"
install_fzf() {
  local ver
  ver="$(curl -fsSL https://api.github.com/repos/junegunn/fzf/releases/latest | jq -r .tag_name)" &&
  curl -fsSL "https://github.com/junegunn/fzf/releases/download/${ver}/fzf-${ver#v}-linux_${GOARCH}.tar.gz" |
    tar -xz -C "$HOME/.local/bin" fzf
}
if has fzf && fzf --zsh >/dev/null 2>&1; then skip "fzf ($(fzf --version | cut -d' ' -f1))"; else try install_fzf; fi

# --- Node via fnm ------------------------------------------------------------------
log "fnm + Node ($NODE_VERSION)"
if has fnm; then skip fnm; else
  try installer https://fnm.vercel.app/install bash --install-dir "$HOME/.local/bin" --skip-shell
fi
# (errexit is off inside functions run via `try`, hence the && chain)
setup_node() {
  local alias="$NODE_VERSION"
  eval "$(fnm env --shell bash)" &&
  if [ "$NODE_VERSION" = "lts" ]; then fnm install --lts && alias=lts-latest
  else fnm install "$NODE_VERSION"; fi &&
  fnm default "$alias" &&
  fnm use default >/dev/null &&
  fnm completions --shell zsh > "$HOME/.zsh/completion/_fnm" &&
  echo "    node $(node --version)" &&
  # Keep npm globals in one fixed prefix so they survive switching Node versions
  # (this is what Volta did for you implicitly).
  npm config set prefix "$NPM_GLOBAL" &&
  # Only install versions published at least a day ago: most malicious releases are
  # pulled within hours. pnpm does the same by default. Needs npm 11+.
  { npm config set min-release-age 1 2>/dev/null || echo "    npm $(npm --version) has no min-release-age, skipped"; }
}
if has fnm && try setup_node && has npm; then
  log "npm globals"
  while read -r pkg bin _; do
    if has "${bin:-$pkg}"; then skip "$pkg"; else try npm install -g --no-fund --no-audit "$pkg"; fi
  done < <(pkg_lines "$DOTFILES/packages/node-globals.txt")
fi

# --- Go ----------------------------------------------------------------------------
install_go() {
  local ver
  ver="$(curl -fsSL 'https://go.dev/VERSION?m=text' | head -1)" &&
  curl -fsSL "https://go.dev/dl/${ver}.linux-${GOARCH}.tar.gz" -o /tmp/go.tgz &&
  sudo rm -rf /usr/local/go && sudo tar -C /usr/local -xzf /tmp/go.tgz && rm /tmp/go.tgz
}
if want go; then
  log "Go"
  if has go; then skip "go ($(go version | awk '{print $3}'))"; else try install_go; fi
  if has go; then
    while read -r mod bin _; do
      if has "$bin"; then skip "$bin"; else echo "    go install $mod"; try go install "$mod"; fi
    done < <(pkg_lines "$DOTFILES/packages/go-tools.txt")
  fi
fi

# --- PHP (php.new) -------------------------------------------------------------------
# Static PHP + Composer + Laravel installer from the same downloads php.new uses. Done
# by hand because the php.new script calls `clear` (fatal without a TTY under set -e),
# doesn't fail on HTTP errors, and edits rc files. PATH/PHP_INI_SCAN_DIR are in .zshenv.
HERD_LITE="$HOME/.config/herd-lite/bin"
install_php() {
  local base=https://download.herdphp.com arch=x64 v
  [ "$GOARCH" = arm64 ] && arch=arm64
  mkdir -p "$HERD_LITE" &&
  for v in "$PHP_VERSION" 8.4; do
    curl -fsSL "$base/herd-lite/linux/$arch/$v/php" -o "$HERD_LITE/php" && break
  done && [ -s "$HERD_LITE/php" ] &&
  curl -fsSL "$base/herd-lite/composer" -o "$HERD_LITE/composer" &&
  curl -fsSL "$base/resources/laravel" -o "$HERD_LITE/laravel" &&
  curl -fsSL https://curl.se/ca/cacert.pem -o "$HERD_LITE/cacert.pem" &&
  chmod +x "$HERD_LITE/php" "$HERD_LITE/composer" "$HERD_LITE/laravel" &&
  if [ ! -f "$HERD_LITE/php.ini" ]; then
    printf 'curl.cainfo=%s\nopenssl.cafile=%s\npcre.jit=0\n' "$HERD_LITE/cacert.pem" "$HERD_LITE/cacert.pem" > "$HERD_LITE/php.ini"
  fi &&
  echo "    $("$HERD_LITE/php" -r 'echo "php ", PHP_VERSION;')" &&
  # herd-lite's Composer build lags behind; bring it to the latest stable
  "$HERD_LITE/php" "$HERD_LITE/composer" self-update --stable -q
}
if want php; then
  log "PHP, Composer, Laravel installer"
  export PATH="$HERD_LITE:$PATH" PHP_INI_SCAN_DIR="$HERD_LITE"
  if has php && has composer; then skip "php ($(php -r 'echo PHP_VERSION;'))"; else try install_php; fi
fi

# --- Rust ----------------------------------------------------------------------------
if want rust; then
  log "Rust"
  if has rustup; then skip rustup; else
    try installer https://sh.rustup.rs sh -y --no-modify-path --profile default
  fi
  if has rustup; then rustup component add rust-analyzer clippy rustfmt >/dev/null 2>&1 || true; fi
fi

# --- uv (Python) ---------------------------------------------------------------------
install_uv() { curl -fsSL https://astral.sh/uv/install.sh | UV_NO_MODIFY_PATH=1 sh; }
if want uv; then
  log "uv"
  if has uv; then skip "uv ($(uv --version | awk '{print $2}'))"; else try install_uv; fi
fi

# --- Docker --------------------------------------------------------------------------
# Installs native Docker Engine (works on Linux, WSL2 with systemd, and Incus containers
# configured with `security.nesting=true`).
install_docker() {
  local codename
  codename="$(. /etc/os-release && echo "${UBUNTU_CODENAME:-$VERSION_CODENAME}")" &&
  sudo mkdir -p -m 755 /etc/apt/keyrings &&
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg |
    sudo tee /etc/apt/keyrings/docker.asc >/dev/null &&
  sudo chmod a+r /etc/apt/keyrings/docker.asc &&
  printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' \
    "$(dpkg --print-architecture)" "$codename" |
    sudo tee /etc/apt/sources.list.d/docker.list >/dev/null &&
  sudo apt-get update -qq &&
  sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
    docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin &&
  sudo usermod -aG docker "$(id -un)" &&
  { [ ! -d /run/systemd/system ] || sudo systemctl enable --now docker; }
}
if want docker; then
  log "Docker"
  if has docker; then skip "docker ($(docker --version | awk '{print $3}' | tr -d ','))"; else try install_docker; fi
fi
# Generate docker zsh completion into ~/.zsh/completion when docker is installed.
if has docker && docker completion zsh > "$HOME/.zsh/completion/_docker.tmp" 2>/dev/null; then
  mv "$HOME/.zsh/completion/_docker.tmp" "$HOME/.zsh/completion/_docker"
else
  rm -f "$HOME/.zsh/completion/_docker.tmp"
fi

# --- AI coding tools -------------------------------------------------------------------
log "Claude Code"
if has claude; then skip claude; else try installer https://claude.ai/install.sh bash; fi

if want opencode; then
  log "opencode"
  if has opencode; then skip opencode; else try installer https://opencode.ai/install bash; fi
fi

log "Antigravity CLI (agy)"
if has agy; then skip agy; else try installer https://antigravity.google/cli/install.sh bash; fi

# --- Browsers for agents and e2e ---------------------------------------------------------
# agent-browser's Chrome (Chrome for Testing) plus the system libraries headless Chromium
# needs. Playwright's browser binaries are per-project (tied to its version), but its
# install-deps covers the apt side once so e2e runs don't stop at a sudo prompt.
if has agent-browser; then
  log "agent-browser Chrome + system deps"
  if compgen -G "$HOME/.agent-browser/browsers/*" >/dev/null; then skip "agent-browser Chrome"
  else try agent-browser install --with-deps; fi
fi
if has pnpm && [ ! -f "$HOME/.cache/.playwright-deps-done" ]; then
  log "Playwright system deps"
  try bash -c 'pnpm dlx playwright install-deps chromium && mkdir -p ~/.cache && touch ~/.cache/.playwright-deps-done'
fi
# chrome-devtools MCP for Claude Code. It starts its own Chrome (agent-browser's Chrome for
# Testing, through ~/.local/bin/agent-chrome) with a profile of its own, never a desktop
# browser through a debugging port: headed where there's a display (WSLg), headless elsewhere.
setup_chrome_devtools_mcp() {
  local mode=()
  [ -S /tmp/.X11-unix/X0 ] || mode=(--headless)
  claude mcp add --scope user chrome-devtools -- npx -y chrome-devtools-mcp@latest \
    --executablePath "$HOME/.local/bin/agent-chrome" "${mode[@]}"
}
if has claude && has npx; then
  log "chrome-devtools MCP"
  if jq -e '.mcpServers["chrome-devtools"]' "$HOME/.claude.json" >/dev/null 2>&1; then
    skip "chrome-devtools MCP"
  else
    try setup_chrome_devtools_mcp
  fi
fi

# --- Extras ------------------------------------------------------------------------------
if want herdr; then
  # Agent-aware multiplexer. The installer verifies the binary's SHA-256 and drops it in
  # ~/.local/bin; `herdr update` updates it.
  log "herdr"
  if has herdr; then skip herdr; else try installer https://herdr.dev/install.sh sh; fi
fi
if want hc; then
  # herdr-core: terminals that outlive the connection, and the API the herdr phone app
  # speaks over SSH (`hc connect`). Separate from herdr. Its installer verifies the
  # SHA-256, puts herdr-core in ~/.local/bin and links `hc` to it unless an `hc` already
  # exists (some window managers ship one), hence checking for herdr-core. `hc update`
  # updates it; the server starts on demand in transient systemd user units.
  log "herdr-core (hc)"
  if has herdr-core; then skip herdr-core; else try installer https://releases.herdr.dev/core/install.sh sh; fi
fi

# T3 Code runs as a systemd user service on 0.0.0.0:3773, reachable locally or over
# Tailscale (`t3 pair --tailscale` pairs devices and maps HTTPS via Tailscale Serve).
setup_t3_service() {
  # bootstrap.sh may run under `sudo -u` with no login session: without these,
  # systemctl --user can't reach the user manager (same fix as in .zshenv).
  export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
  export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"
  # Lingering keeps the service running with nobody logged in.
  if [ "$(loginctl show-user "$(id -un)" -p Linger --value 2>/dev/null)" != yes ]; then
    sudo loginctl enable-linger "$(id -un)" || return 1
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -S "$XDG_RUNTIME_DIR/bus" ] && break; sleep 1; done
  fi
  if ! systemctl --user show-environment >/dev/null 2>&1; then
    echo "    no systemd user manager here (WSL without systemd?); run 't3 serve' instead" >&2
    return 1
  fi
  if [ ! -f "$HOME/.t3/service.env" ]; then
    mkdir -p "$HOME/.t3" && printf 'T3CODE_HOST=0.0.0.0\nT3CODE_PORT=3773\n' > "$HOME/.t3/service.env"
  fi
  if t3 status --json 2>/dev/null | jq -e '.service.installed' >/dev/null; then
    skip "T3 service"
  else
    t3 service install
  fi
}
if want t3; then
  log "T3 Code"
  if has t3; then skip t3; else try installer https://t3.codes/install.sh sh; fi
  if has t3; then try setup_t3_service; fi
fi
if want executor; then
  # Unified MCP gateway / agent apps CLI; personal profile only (the TOOLS check at the top
  # rejects it on work). Drops a symlink in ~/.local/bin.
  log "executor"
  if has executor; then skip executor; else try installer https://executor.sh/docs/install.sh sh; fi
fi

# --- Tailscale ---------------------------------------------------------------------------
# Per-machine / per-container tailnet join with Tailscale SSH (used by `herdr`/`hc` and
# `t3 pair --tailscale`). Skipped on WSL by default, where Tailscale runs on Windows.
# Pass TAILSCALE_AUTHKEY (and optional TAILSCALE_TAGS, e.g. tag:dev) for unattended join;
# otherwise Tailscale is installed and you run `sudo tailscale up --ssh --operator=$USER`.
ts_join() {
  local args=(
    --auth-key="$TAILSCALE_AUTHKEY"
    --ssh
    --operator="$(id -un)"
    --hostname="${TAILSCALE_HOSTNAME:-$(hostname)}"
  )
  [ -z "${TAILSCALE_TAGS:-}" ] || args+=(--advertise-tags="$TAILSCALE_TAGS")
  sudo tailscale up "${args[@]}"
}
if want tailscale; then
  log "Tailscale"
  if [ "$IS_WSL" -eq 1 ] && [ "${FORCE_TAILSCALE:-0}" != 1 ]; then
    printf '    \033[2mWSL detected, skipping (run Tailscale on Windows, or set FORCE_TAILSCALE=1)\033[0m\n'
  else
    if has tailscale; then skip tailscale; else try installer https://tailscale.com/install.sh sh; fi
    if has tailscale; then
      if [ ! -c /dev/net/tun ]; then
        FAILED+=("tailscale: /dev/net/tun not available (in Incus, expose /dev/net/tun as a unix-char device)")
        printf '    \033[1;33m! failed:\033[0m /dev/net/tun missing; cannot start tailscaled\n'
      else
        if [ -d /run/systemd/system ]; then
          try sudo systemctl enable --now tailscaled
        fi
        if ts_joined; then
          if tailscale debug prefs 2>/dev/null | jq -e --arg u "$(id -un)" '.RunSSH == true and .OperatorUser == $u' >/dev/null; then
            printf '    \033[2malready on the tailnet with SSH + operator enabled, skipping\033[0m\n'
          else
            try sudo tailscale set --ssh --operator="$(id -un)"
          fi
        elif [ -n "${TAILSCALE_AUTHKEY:-}" ]; then
          try ts_join
        else
          printf '    \033[2minstalled; run `sudo tailscale up --ssh --operator=%s` to join your tailnet\033[0m\n' "$(id -un)"
        fi
      fi
    fi
  fi
fi

fi # end LINK_ONLY == 0

# --- Dotfiles ------------------------------------------------------------------------------
# Symlink every file under home/ into $HOME and every file under claude/ into ~/.claude.
# Existing real files are moved to ~/.dotfiles-backup/<timestamp>/ first. Paths listed
# after the two roots are skipped, and a stale link from an earlier run is removed.
backup() {
  mkdir -p "$BACKUP_DIR/$(dirname "${1#"$HOME"/}")"
  mv "$1" "$BACKUP_DIR/${1#"$HOME"/}"
  echo "    backed up ~/${1#"$HOME"/}"
}
link_file() {
  local src="$1" dst="$2"
  mkdir -p "$(dirname "$dst")"
  if [ -L "$dst" ] && [ "$(readlink "$dst")" = "$src" ]; then return; fi
  if [ -e "$dst" ] || [ -L "$dst" ]; then backup "$dst"; fi
  ln -s "$src" "$dst"
  echo "    linked ~/${dst#"$HOME"/}"
}
link_tree() {
  local src_root="$1" dst_root="$2" src rel dst
  local skip=" ${*:3} "
  while IFS= read -r -d '' src; do
    rel="${src#"$src_root"/}"
    dst="$dst_root/$rel"
    if [[ "$skip" == *" $rel "* ]]; then
      if [ "$(readlink "$dst" 2>/dev/null)" = "$src" ]; then backup "$dst"; fi
      continue
    fi
    mkdir -p "$(dirname "$dst")"
    if [ -L "$dst" ] && [ "$(readlink "$dst")" = "$src" ]; then continue; fi
    if [ -e "$dst" ] || [ -L "$dst" ]; then backup "$dst"; fi
    ln -s "$src" "$dst"
    echo "    linked ~/${dst#"$HOME"/}"
  done < <(find "$src_root" -type f -print0)
}

log "Linking dotfiles (Claude profile: $CLAUDE_PROFILE)"
mkdir -p "$(dirname "$PROFILE_FILE")" && echo "$CLAUDE_PROFILE" > "$PROFILE_FILE" && echo "$TOOLS" > "$TOOLS_FILE"
# ~/.claude must be a real directory (Claude Code keeps state there), not a symlink.
if [ -L "$HOME/.claude" ]; then mkdir -p "$BACKUP_DIR"; mv "$HOME/.claude" "$BACKUP_DIR/.claude-link"; fi
mkdir -p "$HOME/.claude" "$HOME/.gemini/config/skills" "$HOME/.gemini/config/plugins"
if ! want executor; then
  # No Executor (always the case on work): skip its opencode and Antigravity MCP configs.
  link_tree "$DOTFILES/home" "$HOME" .config/opencode/opencode.jsonc .gemini/config/mcp_config.json
else
  link_tree "$DOTFILES/home" "$HOME"
fi
AGENT_INSTRUCTION_TARGETS=(
  "$HOME/.claude/CLAUDE.md"
  "$HOME/.config/opencode/AGENTS.md"
  "$HOME/.grok/AGENTS.md"
  "$HOME/.gemini/config/AGENTS.md"
)
if [ "$CLAUDE_PROFILE" = work ]; then
  # Work settings are edited locally and never tracked: auto mode and other tools write
  # org details (internal hosts, secret names) into them, and this repo is public. They're
  # seeded once from claude-work/settings.json. Work agent instructions are per repo.
  link_tree "$DOTFILES/claude" "$HOME/.claude" settings.json
  for dst in "${AGENT_INSTRUCTION_TARGETS[@]}"; do
    if [ "$(readlink "$dst" 2>/dev/null)" = "$DOTFILES/agents/AGENTS.md" ]; then backup "$dst"; fi
  done
  if [ -f "$HOME/.claude/settings.json" ] && [ ! -L "$HOME/.claude/settings.json" ]; then
    echo "    kept local ~/.claude/settings.json"
  else
    if [ -L "$HOME/.claude/settings.json" ]; then backup "$HOME/.claude/settings.json"; fi
    cp "$DOTFILES/claude-work/settings.json" "$HOME/.claude/settings.json"
    echo "    seeded ~/.claude/settings.json from claude-work/"
  fi
else
  link_tree "$DOTFILES/claude" "$HOME/.claude"
  for dst in "${AGENT_INSTRUCTION_TARGETS[@]}"; do
    link_file "$DOTFILES/agents/AGENTS.md" "$dst"
  done
fi
# Own skills: agents/skills/<name>/ goes to ~/.agents/skills (Codex, opencode),
# ~/.claude/skills (Claude Code, Grok Build) and ~/.gemini/config/skills (Antigravity).
if [ -d "$DOTFILES/agents/skills" ]; then
  link_tree "$DOTFILES/agents/skills" "$HOME/.agents/skills"
  link_tree "$DOTFILES/agents/skills" "$HOME/.claude/skills"
  link_tree "$DOTFILES/agents/skills" "$HOME/.gemini/config/skills"
fi

# Seed ~/.gitconfig.local with gh's git-credential helper (and SSH->HTTPS rewrite) so
# `gh auth login` with a fine-grained PAT is all each environment needs for GitHub.
# Kept in ~/.gitconfig.local because ~/.gitconfig is symlinked to this repo.
setup_git_local() {
  local cfg="$HOME/.gitconfig.local" gh_bin
  if [ -f "$cfg" ] && grep -q 'github\.com' "$cfg"; then
    skip "~/.gitconfig.local (GitHub credential config)"
    return 0
  fi
  gh_bin="$(command -v gh)"
  {
    [ -s "$cfg" ] && echo ""
    cat <<EOF
# GitHub HTTPS auth via \`gh auth login\` (fine-grained PAT per environment).
[credential "https://github.com"]
	helper =
	helper = !$gh_bin auth git-credential
[url "https://github.com/"]
	insteadOf = git@github.com:
	insteadOf = ssh://git@github.com/
EOF
  } >> "$cfg"
  echo "    seeded GitHub credential helper in ~/.gitconfig.local"
}
if has gh; then setup_git_local; fi

# Pre-commit guard against committing work config to this public repo.
git -C "$DOTFILES" config core.hooksPath githooks

# T3 Code runs Antigravity ACP with an isolated GEMINI_HOME
# (~/.t3/userdata/providers/antigravity/<sha256(instanceId)>) and does not symlink
# config/skills, config/plugins, config/AGENTS.md or config/mcp_config.json, so mirror them from ~/.gemini/config/.
link_t3_antigravity_config() {
  local name="$1" label="${2:-$1}"
  local src="$HOME/.gemini/config/$name"
  local base="$HOME/.t3/userdata/providers/antigravity"
  # sha256("antigravity"): T3 Code's default Antigravity provider instance directory.
  local default_dir="$base/ac0a3dfd6dddb20962cecff6ee5fe65e19d3923be20e52c5ab52ff877f7e4c32/config"
  local dirs=() dir dst seen=0
  for dir in "$base"/*/config; do
    [ -d "$dir" ] || continue
    dirs+=("$dir")
    [ "$dir" = "$default_dir" ] && seen=1
  done
  if [ "$seen" -eq 0 ] && { want t3 || has t3; }; then
    mkdir -p "$default_dir"
    dirs+=("$default_dir")
  fi
  for dir in "${dirs[@]}"; do
    dst="$dir/$name"
    if [ -L "$dst" ] && [ "$(readlink "$dst")" = "$src" ]; then
      skip "$label (T3 Antigravity: ${dir#"$base"/})"
      continue
    fi
    if [ -d "$dst" ] && [ ! -L "$dst" ] && [ -z "$(ls -A "$dst" 2>/dev/null)" ]; then
      rmdir "$dst"
    elif [ -e "$dst" ] || [ -L "$dst" ]; then
      backup "$dst"
    fi
    ln -s "$src" "$dst"
    echo "    linked ~/${dst#"$HOME"/} -> ~/.gemini/config/$name"
  done
}
if [ "$CLAUDE_PROFILE" != work ] && [ -e "$HOME/.gemini/config/AGENTS.md" ]; then
  try link_t3_antigravity_config AGENTS.md "Antigravity instructions"
fi
try link_t3_antigravity_config skills "Antigravity skills"
try link_t3_antigravity_config plugins "Antigravity plugins"
if want executor && [ -e "$HOME/.gemini/config/mcp_config.json" ]; then
  try link_t3_antigravity_config mcp_config.json "executor MCP"
fi

if [ "$LINK_ONLY" -eq 1 ]; then
  if [ ${#FAILED[@]} -gt 0 ]; then
    log "Finished with ${#FAILED[@]} failure(s):"
    printf '    - %s\n' "${FAILED[@]}"
    exit 1
  fi
  log "Done (dotfiles linked)"
  exit 0
fi

# Third-party global skills from packages/skills.txt:
# - Lines with `prefix:<pfx>` are cloned, prefixed, cross-reference-rewritten, and linked
#   by sync-skill-packs (into ~/.agents/skills, ~/.claude/skills, ~/.gemini/config/skills).
# - Plain lines go through the skills CLI with the same three targets.
# Links left dangling by skills removed from this repo are cleared first, so installs can
# overwrite them. A whole-repo line is skipped once the CLI's lock has any skill from that
# repo (so a skill removed with `skills remove -g` stays removed); named skills are checked
# one by one and collected per source, so each source is fetched once. A renamed skill
# needs its own call (the CLI's --rename takes one skill).
SKILL_AGENTS=(claude-code codex antigravity-cli)
install_skills() {
  local -A missing=()
  local sources=() renames=() names=() have_sources line src skill as name key r calls
  find "$HOME/.claude/skills" "$HOME/.agents/skills" "$HOME/.gemini/config/skills" \
    -maxdepth 2 -xtype l -delete 2>/dev/null || true
  have_sources=" $(skills ls -g --json < /dev/null 2>/dev/null | node -e '
    let s = ""; process.stdin.on("data", d => s += d).on("end", () => {
      try { console.log([...new Set(JSON.parse(s).map(e => e.source))].join(" ")); } catch {}
    });' || true) "
  while read -r line; do
    [[ " $line " == *" prefix:"* ]] && continue
    read -r src skill as _ <<< "$line"
    [[ -z "${src:-}" || "$src" == \#* ]] && continue
    [[ -v "missing[$src]" ]] || { sources+=("$src"); missing[$src]=""; }
    name="${as:-${skill:-}}"
    if [ -z "${skill:-}" ]; then
      key="${src#https://github.com/}"; key="${key%.git}"
      [[ "$have_sources" == *" $key "* ]] || missing[$src]="*"
    elif [ -e "$HOME/.agents/skills/$name/SKILL.md" ] &&
         [ -e "$HOME/.claude/skills/$name/SKILL.md" ] &&
         [ -e "$HOME/.gemini/config/skills/$name/SKILL.md" ]; then
      continue
    elif [ -n "${as:-}" ]; then
      renames+=("$src $skill $as")
    elif [ "${missing[$src]}" != "*" ]; then
      missing[$src]+=" $skill"
    fi
  done < <(pkg_lines "$DOTFILES/packages/skills.txt")
  calls=${#renames[@]}
  for src in "${sources[@]}"; do
    [ -n "${missing[$src]}" ] || continue
    calls=$((calls + 1))
    if [ "${missing[$src]}" = "*" ]; then
      try skills add "$src" -g -a "${SKILL_AGENTS[@]}" -y < /dev/null
    else
      read -ra names <<< "${missing[$src]}"
      try skills add "$src" --skill "${names[@]}" -g -a "${SKILL_AGENTS[@]}" -y < /dev/null
    fi
  done
  for r in "${renames[@]}"; do
    read -r src skill as <<< "$r"
    try skills add "$src" --skill "$skill" --rename "$as" -g -a "${SKILL_AGENTS[@]}" -y < /dev/null
  done
  [ "$calls" -gt 0 ] || skip "every listed skills-CLI skill"
}
if has node || has skills; then
  log "Agent skills"
  if has node; then
    try env CLAUDE_PROFILE="$CLAUDE_PROFILE" TOOLS="$TOOLS" DOTFILES="$DOTFILES" \
      "$DOTFILES/home/.local/bin/sync-skill-packs" --ensure
  fi
  if has skills; then
    install_skills
  fi
fi

# herdr agent-state integrations. Their config entries are tracked in this repo
# (Claude hook in claude/settings.json, opencode plugin in cli.json), so herdr must
# not write to the linked files: for Claude it would add a second hook with an
# absolute path, so only its hook script is taken, from a scratch HOME.
herdr_claude() {
  local scratch
  scratch="$(mktemp -d)" && mkdir -p "$scratch/.claude" &&
  HOME="$scratch" herdr integration install claude >/dev/null &&
  mkdir -p "$HOME/.claude/hooks" &&
  cp "$scratch/.claude/hooks/herdr-agent-state.sh" "$HOME/.claude/hooks/" &&
  rm -rf "$scratch"
}
if has herdr; then
  log "herdr integrations"
  try herdr_claude
  try herdr integration install opencode   # cli.json entry already present, left untouched
  mkdir -p "${CODEX_HOME:-$HOME/.codex}" && try herdr integration install codex
  herdr integration status 2>/dev/null | grep -E '^(claude|codex|opencode):' | sed 's/^/    /' || true
fi

# Executor MCP wiring (personal profile only). OpenCode (~/.config/opencode/opencode.jsonc)
# and standalone Antigravity (~/.gemini/config/mcp_config.json) come from home/; Claude Code
# and Codex keep state in untracked files so they're registered via CLI. T3 Code's isolated
# Antigravity gets mcp_config.json via link_t3_antigravity_config above.
if want executor && has executor; then
  log "Executor MCP"
  if has claude; then
    if jq -e '.mcpServers.executor' "$HOME/.claude.json" >/dev/null 2>&1; then
      skip "executor MCP (claude)"
    else
      try claude mcp add --scope user executor -- executor mcp
    fi
  fi
  if has codex; then
    mkdir -p "${CODEX_HOME:-$HOME/.codex}"
    if codex mcp get executor >/dev/null 2>&1; then
      skip "executor MCP (codex)"
    else
      try codex mcp add executor -- executor mcp
    fi
  fi
fi

# Figma (personal profile only). Its MCP server only accepts clients from Figma's catalog, so
# it can't go through Executor: each agent connects, and signs in, on its own. Claude Code's
# plugin is also enabled in claude/settings.json.
setup_figma_codex() {
  # Not `codex mcp add --url`: that starts an OAuth login, which would stall unattended runs.
  local dir="${CODEX_HOME:-$HOME/.codex}"
  mkdir -p "$dir" &&
  printf '\n[mcp_servers.figma]\nurl = "https://mcp.figma.com/mcp"\n' >> "$dir/config.toml"
}
if [ "$CLAUDE_PROFILE" = personal ]; then
  log "Figma"
  if has claude; then
    if jq -e '.plugins["figma@claude-plugins-official"]' "$HOME/.claude/plugins/installed_plugins.json" >/dev/null 2>&1; then
      skip "figma plugin (claude)"
    else
      try claude plugin install figma@claude-plugins-official
    fi
  fi
  if has agy; then
    # From GitHub: agy's own plugin marketplaces are unknown to it until you've signed in.
    if [ -d "$HOME/.gemini/config/plugins/figma" ]; then
      skip "figma plugin (agy)"
    else
      try agy plugin install https://github.com/figma/mcp-server-guide
    fi
  fi
  if has codex; then
    if codex mcp get figma >/dev/null 2>&1; then
      skip "figma MCP (codex)"
    else
      try setup_figma_codex
    fi
  fi
fi

if [ ${#FAILED[@]} -gt 0 ]; then
  log "Finished with ${#FAILED[@]} failure(s); re-run install.sh to retry:"
  printf '    - %s\n' "${FAILED[@]}"
  exit 1
fi

log "Done"
cat <<EOF
    Open a new shell (or run: exec zsh) to pick everything up.
    First-run logins: gh auth login (fine-grained PAT), claude, $(has opencode && echo 'opencode, ')agy.
EOF
if want tailscale && { [ "$IS_WSL" -eq 0 ] || [ "${FORCE_TAILSCALE:-0}" = 1 ]; } && ! ts_joined; then
  echo "    Tailscale: join with \`sudo tailscale up --ssh --operator=$(id -un)\` (add --advertise-tags=tag:dev if using ACL tags)."
fi
if want t3; then
  echo "    T3 Code: pair each device with \`t3 pair --tailscale\` (one-time link, expires in 5 minutes)."
fi
if want executor; then
  echo "    Executor: run \`executor login\` (or set a per-machine PAT in ~/.zshenv.local and ~/.t3/service.env)."
fi
if [ "$CLAUDE_PROFILE" = personal ]; then
  echo "    Figma: sign in once per agent: /mcp in claude, /plugin in agy$(has codex && echo ', codex mcp login figma' || true)."
fi
