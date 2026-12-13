# dotfiles

My Linux dev environment, reproducible in one command. Provider-agnostic Ubuntu
setup designed for local WSL2 distros, Linux machines, and per-project system
containers (e.g. Incus with cloud-init).

## What you get

| Area | Tools |
| --- | --- |
| Shell & Editor | zsh (login shell), zsh-autosuggestions, prefix history search on Up/Down, starship, fzf (keybindings), fd, ripgrep, neovim (`$EDITOR`) |
| Git & GitHub | `gh` (GitHub CLI) + auto-seeded `~/.gitconfig.local` credential helper; delta as the diff pager (Dracula theme, line numbers, `n` / `N` navigation, `git add -p`); `zdiff3` merge conflict style |
| Node | fnm, latest LTS as default, auto-switch on `.nvmrc`/`.node-version`; pnpm, TypeScript, TS/Vue language servers; vercel, wrangler (Cloudflare) and codex on `personal`, yarn on `work` |
| Other runtimes | Go (+ gopls, staticcheck, goose), Rust via rustup (+ rust-analyzer, clippy, rustfmt), PHP + Composer + Laravel installer via [php.new](https://php.new) (+ intelephense), optional `uv` (Python) |
| AI tools | Agent skills for Claude Code, Codex, opencode and Antigravity (`sync-skill-packs`, [skills CLI](https://github.com/vercel-labs/skills), `pick-skills`; see below); shared global agent instructions (`agents/AGENTS.md` linked into Claude Code, opencode, Grok Build and Antigravity); Claude Code (with my settings; plugins: typescript/gopls/rust-analyzer/php LSPs, and Figma on `personal`; ccstatusline with my config), opencode, Antigravity CLI (`agy`) |
| Browsers | agent-browser (+ Chrome for Testing; install its skill per project with `pick-skills`), chrome-devtools MCP for Claude Code (its own Chrome: headed through WSLg on WSL, headless elsewhere), Playwright system deps (browsers stay per-project) |
| Extras | bat, lsd, [herdr](https://herdr.dev) (agent-aware multiplexer), herdr-core (`hc`, for the herdr phone app), [T3 Code](https://t3.codes) (systemd user service), [Executor](https://executor.sh) (unified MCP gateway on `personal`), optional `docker` |
| Network | Tailscale + Tailscale SSH (per-container/host remote access for `herdr` and `t3 pair --tailscale`; skipped on WSL), optional `ssh` (`openssh-server`) |

That's the `personal` profile. Runtimes, services, and extras are optional
tools controlled by `TOOLS`, and the `work` profile gets a smaller default set
(see **Profiles** below).

## Use it

### Local machine or WSL

```sh
git clone https://github.com/leondore/dotfiles ~/.dotfiles
bash ~/.dotfiles/install.sh
```

Re-running is safe: installed tools are skipped and dotfiles re-linked. Individual
download failures don't stop the run; they're listed at the end, so just re-run.

If your repo lives elsewhere (e.g. `~/projects/dotfiles`), symlink `~/.dotfiles`
to it and run `bash ~/.dotfiles/install.sh --link-only` whenever you just want to
re-link dotfiles, T3 Antigravity config, the pre-commit hook, and `~/.gitconfig.local`
without running package installers or network skill syncs.

**Options:**
- `--link-only` — offline dotfile & config linking only
- `CLAUDE_PROFILE=work` — use the `work` profile (default: `personal`)
- `TOOLS="go php docker tailscale"` — override optional tools (`TOOLS=""` for none; see **Profiles**)
- `NODE_VERSION=24` — pin a Node major instead of latest LTS
- `PHP_VERSION=8.4` — pin a PHP version (default `8.5`, falls back to `8.4`)
- `TAILSCALE_AUTHKEY=...` — join Tailscale unattended (optional `TAILSCALE_TAGS`, `TAILSCALE_HOSTNAME`)
- `FORCE_TAILSCALE=1` — install/join Tailscale even on WSL

### First-boot provisioning (cloud-init / containers / VMs)

`bootstrap.sh` is a generic first-boot script that ensures `git`/`sudo` are
installed, drops privileges to a non-root user (`DOTFILES_USER`, defaulting to
`ubuntu` or the first UID >= 1000 user), clones `~/.dotfiles`, and runs
`install.sh`. Follow progress with `tail -f ~/dotfiles-bootstrap.log`.

One-liner on a fresh Ubuntu box:

```sh
curl -fsSL https://raw.githubusercontent.com/leondore/dotfiles/main/bootstrap.sh | bash
```

**Cloud-init example** (works with Incus `images:ubuntu/24.04/cloud`, Hetzner,
Multipass, etc.):

```yaml
#cloud-config
users:
  - name: ldore
    groups: sudo
    shell: /bin/bash
    sudo: ALL=(ALL) NOPASSWD:ALL
    ssh_authorized_keys:
      - ssh-ed25519 AAAA...

runcmd:
  - |
    DOTFILES_USER=ldore \
    CLAUDE_PROFILE=personal \
    curl -fsSL https://raw.githubusercontent.com/leondore/dotfiles/main/bootstrap.sh | bash
```

Pass `TOOLS="go php docker tailscale"` or `TAILSCALE_AUTHKEY="..." TAILSCALE_TAGS="tag:dev"`
in the environment block above as needed.

**Incus container notes:**
- **Tailscale** inside an unprivileged container requires `/dev/net/tun` exposed as a `unix-char` device on the container/profile (`path: /dev/net/tun`, `type: unix-char`).
- **Docker** inside an Incus container requires `security.nesting=true` on the container/profile.
- Use a cloud-enabled image (e.g. `images:ubuntu/24.04/cloud`) so `cloud-init` runs on first boot.

### First-run logins

After setup completes on a new environment, log in once:
- `gh auth login` — with a fine-grained PAT scoped to that environment's repo(s)
- `claude`, `opencode` (if installed), `agy`
- `sudo tailscale up --ssh --operator=$USER` — if you didn't pass `TAILSCALE_AUTHKEY`
- `t3 pair --tailscale` — pair each device with T3 Code (one-time link, expires in 5 minutes)
- `executor login` — on `personal` environments (or configure a per-machine PAT; see below)

## Services & integrations

### GitHub (per-environment PAT)

Each environment authenticates to GitHub with its own fine-grained PAT scoped
only to the repo(s) needed there, so you can revoke access per container when a
project ends.

Because `~/.gitconfig` is symlinked to this repo, `gh auth setup-git` would dirty
the working tree. Instead, `install.sh` automatically seeds `~/.gitconfig.local`
with `gh`'s credential helper and an SSH-to-HTTPS rewrite:

```ini
[credential "https://github.com"]
	helper =
	helper = !/usr/bin/gh auth git-credential
[url "https://github.com/"]
	insteadOf = git@github.com:
	insteadOf = ssh://git@github.com/
```

Once `gh auth login` is done, both `https://github.com/...` and `git@github.com:...`
remotes work over HTTPS without SSH keys on the container.

### Tailscale & SSH

When `tailscale` is in `TOOLS` (included by default on both profiles):
- On **WSL**, it is skipped by default since Tailscale normally runs on the Windows host (`FORCE_TAILSCALE=1` overrides).
- On **containers / VMs / Linux**, `install.sh` installs Tailscale, enables `tailscaled`, and turns on **Tailscale SSH** (`--ssh`) plus `--operator=$USER` (so `t3 pair --tailscale` can configure Tailscale Serve without sudo).
- Pass `TAILSCALE_AUTHKEY` (and optionally `TAILSCALE_TAGS=tag:dev`) during bootstrap to join unattended; otherwise run `sudo tailscale up --ssh --operator=$USER` once after boot.
- **Isolation:** joining containers with a tag (e.g. `tag:dev`) lets you restrict them in your Tailscale ACL policy so your devices can reach containers, while containers cannot initiate connections to your other tailnet devices, and any container can be revoked individually.
- **Tailscale SSH ACLs:** if you tag containers, the default `autogroup:self` SSH rule doesn't cover tagged devices — add an SSH rule for the tag:

```jsonc
{ "action": "accept", "src": ["autogroup:member"], "dst": ["tag:dev"], "users": ["ldore"] }
```

Use `accept` rather than `check`, because non-interactive clients (like the herdr
phone app) can't complete browser re-auth.

**herdr phone app** connects over Tailscale SSH and runs `hc connect`: address
`<host>.<tailnet>.ts.net`, port `22`, user `<your-user>`. Tailscale SSH handles
port 22 directly on the tailnet, so `openssh-server` isn't required — add `ssh`
to `TOOLS` only if you also want traditional `sshd` (e.g. for LAN access).

### T3 Code

T3 Code runs as a systemd user service on `0.0.0.0:3773` (with `loginctl enable-linger`
so it stays up without an active login session). Pair desktop and phone apps over
your tailnet via `t3 pair --tailscale`, which also maps
`https://<host>.<tailnet>.ts.net/` with Tailscale Serve. Don't add a host to the
desktop app as an **SSH** environment while the service is down: it starts its own
server, which then holds `~/.t3/userdata` and keeps the service from starting.

### Executor

[Executor](https://executor.sh) exposes personal connectors through a single stdio
MCP (`executor mcp`), installed and wired up on **`personal` only** (never on
`CLAUDE_PROFILE=work`, and skipped when `executor` is left out of `TOOLS`). One
`executor login` authenticates all four agents: Claude Code (`~/.claude.json`),
Codex (`~/.codex/config.toml`), opencode (`~/.config/opencode/opencode.jsonc`),
and Antigravity (`~/.gemini/config/mcp_config.json`). Because T3 Code runs
Antigravity ACP with an isolated `GEMINI_HOME`
(`~/.t3/userdata/providers/antigravity/<hash>`) and does not symlink
`config/mcp_config.json`, `install.sh` symlinks it to
`~/.gemini/config/mcp_config.json` (if T3 ever overwrites that file on first
init, re-run `bash ~/.dotfiles/install.sh --link-only`).

To identify and revoke environments individually instead of sharing generic
`Executor CLI` device logins, create a single-org Personal Access Token named
after the environment in Executor (**Connections → Personal access token → Manage tokens**)
and set it in both `~/.zshenv.local` (for shells) and `~/.t3/service.env` (for the
T3 Code systemd service, which doesn't source `~/.zshenv.local`), then restart T3 Code:

```sh
cat <<'EOF' >> ~/.zshenv.local
export EXECUTOR_HOST="https://mcp.executor.sh"
export EXECUTOR_ACCESS_TOKEN="<pat>"
EOF
cat <<'EOF' >> ~/.t3/service.env
EXECUTOR_HOST=https://mcp.executor.sh
EXECUTOR_ACCESS_TOKEN=<pat>
EOF
systemctl --user restart t3code.service
```

### Figma

Figma's MCP server only accepts clients from its [catalog](https://www.figma.com/mcp-catalog),
so it can't go through Executor. On `personal`, `install.sh` sets it up in each agent:

| Agent | Set up as | Sign in |
| --- | --- | --- |
| Claude Code | `figma@claude-plugins-official` plugin (enabled in `claude/settings.json`) | `/mcp` |
| Antigravity | plugin from [figma/mcp-server-guide](https://github.com/figma/mcp-server-guide) | `/plugin` |
| Codex | MCP server in `~/.codex/config.toml`, without Figma's skills | `codex mcp login figma` |

Sign in once per agent on each machine. T3 Code's isolated Antigravity gets the plugin
through a `config/plugins` symlink to `~/.gemini/config/plugins`, and may need its own sign-in.

### WSL

`install.sh` runs directly on WSL2 (Ubuntu with systemd). A few WSL-specific details:
- **Local repo workflow:** keep the repo wherever you work on it (e.g. `~/projects/dotfiles`), symlink `~/.dotfiles` to it, and use `bash ~/.dotfiles/install.sh --link-only` to refresh symlinks.
- **Tailscale & Docker:** `tailscale` skips automatically on WSL (use Tailscale on Windows); adding `docker` to `TOOLS` installs native Docker Engine inside the distro.
- **No Windows interop needed:** nothing in this repo invokes Windows `.exe` binaries, so it works with WSL interop disabled.
- **Headed browsers:** WSLg shows Linux windows on the Windows desktop. `.zshenv` sets `DISPLAY` for SSH and T3 sessions, and the chrome-devtools MCP opens its own Chrome there (`~/.local/bin/agent-chrome`). Don't point it at a Windows browser's debugging port: anything in WSL can reach Windows `localhost`, so that would hand your logged-in browser to every process in the distro.

## Layout

```
install.sh              installs tools, then symlinks the trees below (--link-only for offline relink)
bootstrap.sh            generic first-boot script (clone + install.sh; works with cloud-init)
home/                   mirrored into $HOME          (~/.zshrc, ~/.config/starship.toml, ...)
claude/                 mirrored into ~/.claude       (settings.json)
claude-work/            seed for ~/.claude/settings.json on work profile (copied, not linked)
agents/AGENTS.md        global agent instructions (personal profile), linked into Claude Code, opencode, Grok Build and Antigravity
agents/skills/          my own skills, mirrored into ~/.agents/skills, ~/.claude/skills and ~/.gemini/config/skills
githooks/               pre-commit guard for this repo (set as core.hooksPath by install.sh)
packages/node-globals.txt   npm globals
packages/go-tools.txt       go install targets
packages/skills.txt         global third-party skill packs (sync-skill-packs) and single skills (skills CLI)
packages/optional-skills.txt curated optional skills picked on demand with `pick-skills`
```

Files are **symlinked**, so editing `~/.zshrc` edits the repo; commit and push
from there. To add a dotfile, drop it in `home/` at its path relative to `~` and
re-run `install.sh --link-only`. Anything a link would overwrite goes to
`~/.dotfiles-backup/<timestamp>/`.

Per-machine tweaks that shouldn't be shared go in untracked files:
`~/.zshrc.local`, `~/.zshenv.local`, `~/.gitconfig.local` (e.g. a work email).

A yellow `⚙ N` in the prompt means `~/.dotfiles` has N uncommitted changes, often
from a tool writing to a linked file (e.g. `/model` or `/plugin` editing `settings.json`).

### Profiles: personal vs work

`install.sh` takes `CLAUDE_PROFILE=personal` (default) or `work` and remembers it in
`~/.config/dotfiles/profile`, so plain re-runs keep the machine's profile. The
profile picks the Claude/agent isolation setup and the default tool set.

**Tools.** The shell setup, `gh`, `neovim`, Node with its core globals, Claude Code,
`agy`, the browser pieces and the dotfiles are always installed. The rest are
optional tools, named in `TOOLS`:

| Profile | Default `TOOLS` |
| --- | --- |
| personal | `go php rust opencode bat lsd herdr hc t3 executor tailscale` |
| work | `go php bat lsd herdr hc tailscale` |

Additional opt-in tools (not in default profiles; include in `TOOLS` when needed):
`docker`, `uv`, `ssh` (`openssh-server`).

`go` brings gopls, staticcheck and goose; `php` brings Composer, the Laravel installer
and intelephense. Pass `TOOLS="go php docker tailscale"` to pick them yourself
(`TOOLS=""` for none). The list is remembered in `~/.config/dotfiles/tools`, so plain
re-runs keep it; switching the profile goes back to the new profile's default.
`install.sh` never uninstalls, so leaving a tool out only stops it from being
installed. `executor` is refused on `work`.

Package lists follow the same choices. A line in `packages/node-globals.txt` or
`packages/skills.txt` that ends in `only:<profile>` or `only:<tool>` applies only to
that profile, or when that tool is in `TOOLS`: `wrangler wrangler only:personal`,
`intelephense intelephense only:php`. That's how `work` gets yarn but not vercel,
wrangler, codex, or personal-only skill packs.

**Claude.**

- **personal**: everything in `claude/` and `agents/AGENTS.md` is linked.
- **work**: `claude/` is linked **except** `settings.json`, and `agents/AGENTS.md` is not linked.
  `~/.claude/settings.json` is a real file, seeded once from `claude-work/settings.json`
  (TypeScript, Go and PHP LSP plugins), then edited locally and never committed. Work
  settings collect org details (auto mode writes internal hosts, secret names and branches
  into them), and this repo is public. There's no user-level `AGENTS.md`/`CLAUDE.md`, since work repos
  carry their own. Connectors (Atlassian, Slack, ...) come with the work account login,
  and internal MCPs from each repo's `.mcp.json`. Executor is never installed or wired
  into any agent.

The pre-commit hook rejects staged lines adding an `autoMode` key, plus any regexes (one
per line) in the untracked `~/.config/dotfiles/blocked-patterns`. Put employer-specific
names there instead of in this repo. Bypass a false positive with `git commit --no-verify`.

### Agent skills

Global skills land in `~/.agents/skills` (Codex, opencode) and are symlinked into
`~/.claude/skills` (Claude Code, Grok Build) and `~/.gemini/config/skills` (Antigravity CLI,
plus T3 Code's isolated Antigravity via its `config/skills` symlink).

- **Prefixed global packs** (`prefix:<pfx>` lines in `packages/skills.txt`, e.g.
  `mattpocock/skills prefix:mp- plugin` and `emilkowalski/skills prefix:ek- only:personal`)
  are synced by `sync-skill-packs`: it clones each pack, prefixes folder names and
  `SKILL.md` frontmatter `name`, rewrites intra-pack sibling references (so packs that both
  ship a `prototype` skill don't collide and their cross-references keep working), and
  tracks installed skills in `~/.agents/.skill-packs.json`.
  - Update: `sync-skill-packs` (or `sync-skill-packs --diff` to inspect every rewritten line
    before updating; `--pack mp` for one pack). `install.sh` runs `sync-skill-packs --ensure`
    so re-runs skip already-installed packs and only repair missing symlinks.
- **Plain global skills** (non-`prefix:` lines in `packages/skills.txt`, e.g.
  `anthropics/skills frontend-design`) are installed by `install.sh` with the
  [skills CLI](https://github.com/vercel-labs/skills) (`-a claude-code codex antigravity-cli`).
  A line is either a whole repo, one skill (`owner/repo skill`), or one skill renamed
  (`owner/repo skill new-name`), optionally ending in an `only:` tag (see **Profiles**).
  - Update: `skills update -g` (`skills check -g` to see what's behind).
  - Remove: delete the line and run `skills remove -g <name>`; `install.sh` never uninstalls.
- **Optional per-project / per-machine skills** live in `packages/optional-skills.txt`
  (Cloudflare, Vercel, `agent-browser`, etc.). Run `pick-skills` in a project directory to
  `fzf`-select what you need and hand off to `skills add` (project-local by default into
  `./.agents/skills` and `./.claude/skills`; pass `-g` for global on a single-project container,
  or `--all` to install every skill in selected `*` packs without prompting).
- **My own skills** go in `agents/skills/<name>/SKILL.md` and are symlinked like the other
  dotfiles, so editing them edits the repo. Re-run `install.sh --link-only` after adding one.

## Notes

- **PATH lives in `.zshenv`, not `.zshrc`**, so non-interactive commands
  (`ssh host 'pnpm build'`, agents) see the same tools as your terminal.
- **fnm vs Volta:** fnm installs globals per Node version. To keep the Volta feel,
  npm's global prefix is set to `~/.local/share/npm-global`, so global CLIs survive
  switching versions. Change the default with `fnm default <v>`.
- **Package age:** npm is set to `min-release-age=1`, so it only installs versions published
  at least a day ago; current pnpm does the same by default (`minimumReleaseAge`). Most
  malicious releases are pulled within hours. For something released today, override once:
  `npm install --min-release-age=0 <pkg>`.
- **Turning a plugin off on one machine** (e.g. rust-analyzer-lsp on a personal container without
  `rust`): do it at project scope, in the repo's `.claude/settings.local.json`:
  `{"enabledPlugins": {"rust-analyzer-lsp@claude-plugins-official": false}}`.
  Disabling at user scope would edit the symlinked `settings.json` in this repo. (`work`
  environments can just edit `~/.claude/settings.json`, which isn't linked.)
- **herdr integrations** (agent state in the sidebar) are wired up by `install.sh`, not
  by running `herdr integration install` yourself: their config entries are tracked here
  (the hook in `claude/settings.json`, the plugin in opencode's `cli.json`), and herdr's
  own Claude installer would add a duplicate, absolute-path hook to the linked file. If
  `git status` ever shows herdr changes after a `herdr update`, discard them and re-run
  `install.sh`.
- **`systemctl --user` env in `.zshenv`**: processes daemonized outside a login session
  (the herdr server) lose `XDG_RUNTIME_DIR` and `DBUS_SESSION_BUS_ADDRESS`, so every shell
  under them fails with "Failed to connect to bus". `.zshenv` fills them in when missing.
- **Fonts** are rendered by the terminal you connect from, so the coding font only
  needs to be installed on your own computer.
- **No secrets in this repo** (it's public). Credentials, `~/.claude.json`,
  `~/.npmrc` and shell history stay untracked.
