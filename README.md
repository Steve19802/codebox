# 📦 CodeBox - OpenCode Docker Environment

A bash script that runs OpenCode in a Docker container. It dynamically mounts your current working directory, matches your user permissions, and keeps configuration persistent across sessions.


## Features

- **Run from anywhere** - Launch OpenCode from any project directory with automatic mounting
- **Isolated workspace** - Of your files, only the current directory is mounted; the rest are tool data directories (see [Volume Mounts](#volume-mounts))
- **Per-project settings** - A read-only `.codebox.env` in the project, for example to pass the GPU through (see [Project Settings](#project-settings))
- **Hide workspace paths** - Keep secrets or private data out of the container with `--exclude` or `.codeboxignore` (see [Hiding Workspace Paths](#hiding-workspace-paths))
- **Easy updates** - Update to the latest OpenCode version with `--update`
- **Persistent data and state** - Auth tokens, history, and session data persist across container restarts
- **Dynamic UID/GID matching** - Automatic detection ensures seamless file permissions without manual configuration
- **Multi-architecture support** - Works on ARM64 (Apple Silicon, ARM servers) and x86_64
- **Non-root container security** - Runs as non-root user with dropped capabilities and privilege restrictions (with `ENABLE_DOCKER=true`, Sysbox isolation is used instead)
- **Docker inside CodeBox** - Optional private Docker daemon under the Sysbox runtime, without access to the host's Docker (see [Sysbox Runtime](#sysbox-runtime-and-docker-inside-codebox))
- **Agent-to-agent prompts** - Instances on a Docker network can send prompts to each other with `codebox-send` (see [`--expose`](#agent-to-agent-prompts---expose))
- **Audited file sharing** - Instances on a Docker network share files through an exchange that logs every access (see [Sharing Files](#sharing-files-between-instances))
- **Shared tools** - Heavy tools (Blender, FreeCAD) installed once on the host (or by agents, after you approve) and mounted read-only into every instance (see [Shared Tools](#shared-tools))
- **OAuth authentication support** - Built-in port forwarding for OpenAI and GitHub Copilot sign-in
- **Customizable config directory** - Mount your own OpenCode config for dotfiles integration
- **Bash debug mode** - Open an interactive shell for troubleshooting with `--bash`
- **Optional cache pruning** - Run `--prune` (or enable `AUTO_PRUNE`) to control Docker disk growth
- **OpenCode v1 or v2 (beta)** - Select the stable or beta release channel with `OPENCODE_CHANNEL` in `.env`
- **Optional Claude Code CLI** - Install Anthropic's Claude Code CLI and launch it with `--claude` (see [Claude Code CLI](#claude-code-cli))
- **Configurable launcher** - Choose whether `codebox` starts OpenCode, agy, or Claude by default via `DEFAULT_LAUNCHER`


## Prerequisites

- Docker installed
- Permission to build Docker images

If you run into permission errors, see the [Troubleshooting](#troubleshooting) section.


## Quick Setup

### 1. Clone the Repository

```bash
# HTTPS
git clone https://github.com/sciguy/codebox.git ~/codebox
cd ~/codebox

# SSH
git clone git@github.com:sciguy/codebox.git ~/codebox
cd ~/codebox
```

### 2. Create Environment File

The `.env` file must be located in the `codebox` repository directory. You can copy it manually, or it will be automatically created from `.env.example` on first launch:

```bash
cp .env.example .env
```

### 3. Configure API Keys (Optional)

If you have API keys for providers like Anthropic or OpenAI, you can add them to the `.env` file:

```bash
vim .env  # Add your API keys
```

Alternatively, you can use OAuth authentication for supported providers (see [OAuth & Provider Authentication](#oauth--provider-authentication) section).


### 4. Start Using OpenCode

Navigate to any project directory and run:

```bash
path/to/codebox.sh              # Start OpenCode in current directory
path/to/codebox.sh --version    # Check OpenCode version
path/to/codebox.sh --help       # Show OpenCode help
```

For easier access from anywhere, see the **Shell Integration** section below.

## Shell Integration

Add the following function to your `.bashrc` or `.zshrc` to run CodeBox from any directory:

```bash
# CodeBox - OpenCode Docker Environment
# Update CODEBOX_PATH to match where you cloned the repository
CODEBOX_PATH="$HOME/codebox"
if [ -f "$CODEBOX_PATH/codebox.sh" ]; then
  codebox() {
    "$CODEBOX_PATH/codebox.sh" "$@"
  }
fi
```

After adding this and reloading your shell (`source ~/.bashrc`), you can use `codebox` from anywhere.

Alternative setup with a symlink from your user bin directory:

```bash
mkdir -p "$HOME/bin"
ln -s "$HOME/codebox/codebox.sh" "$HOME/bin/codebox"
chmod +x "$HOME/codebox/codebox.sh"
```

Make sure `$HOME/bin` is in your `PATH` (for example, add `export PATH="$HOME/bin:$PATH"` to your shell config).


## Usage

The following examples assume you have set up the shell integration function. If not, replace `codebox` with `path/to/codebox.sh`.

### Basic Commands

```bash
# Navigate to any project
cd ~/my-project

# Run OpenCode
codebox

# Run with OpenCode arguments
codebox --version
codebox --continue
```

### Advanced Options

```bash
# Update the Docker image to latest OpenCode version
codebox --update

# Launch Antigravity CLI (agy) instead of OpenCode
codebox --agy

# Launch Claude Code CLI instead of OpenCode
codebox --claude

# Force OpenCode (overrides DEFAULT_LAUNCHER)
codebox --opencode

# OpenCode v2 only: start with or without --standalone (overrides OPENCODE_V2_STANDALONE)
codebox --standalone
codebox --no-standalone

# OpenCode v2 only: let other codebox instances on PROJECT_NETWORK prompt this one
PROJECT_NETWORK=agents codebox --expose [--alias NAME]

# Hide workspace files or folders from the container (see Hiding Workspace Paths)
codebox --exclude secrets --exclude .env

# Show help
codebox -h

# Combined options
codebox --update --version
```

### Complete Options Reference

```
---------------------------------------------------------------
📦 codebox - OpenCode Docker Launcher
---------------------------------------------------------------
Usage: codebox [options] [tool-arguments]
       codebox exchange status|stop [NET]|audit [--net NET] [--alias A] [--name TEXT] [--json]
       codebox tools recipes|install NAME[@VERSION]|list|default NAME@VERSION|remove NAME@VERSION|path
       codebox tools prune [--keep N] [--dry-run] [--yes], codebox tools repair
       codebox tools proposals [--json]|show ID|approve ID [--force]|reject ID
       codebox tools service status|stop, codebox tools audit [--name TEXT] [--instance NAME] [--json]
Options:
  -n, --name NAME    Use NAME as the container root directory (temporary override)
  -u, --update       Rebuild docker and update OpenCode before starting container
  -b, --bash         Open an interactive bash session instead of running a tool
  -o, --oauth        Enable OAuth callback port (127.0.0.1:1455) for OpenAI sign-in
  -p, --prune        Prune unused Docker build cache and dangling images before start
  -a, --agy          Launch Antigravity CLI (agy) instead of OpenCode
  -c, --claude       Launch Claude Code CLI instead of OpenCode
      --claude-config DIR  Use DIR as the host Claude config dir (overrides HOST_CLAUDE_CONFIG_DIR)
      --opencode     Launch OpenCode (overrides DEFAULT_LAUNCHER)
      --standalone   Start OpenCode v2 with --standalone (overrides OPENCODE_V2_STANDALONE)
      --no-standalone  Start OpenCode v2 without --standalone (overrides OPENCODE_V2_STANDALONE)
  -e, --expose       Let other codebox instances on PROJECT_NETWORK send prompts to this one (v2)
      --alias NAME   Name of this instance on PROJECT_NETWORK (default: workspace folder name)
      --exclude PATH Hide a workspace file or folder from the container (repeatable;
                     also read from <workspace>/.codeboxignore)
  -f, --force        Continue even in protected directories
  -h, --help         Show this help and tool help
---------------------------------------------------------------
Launcher (set DEFAULT_LAUNCHER in .env): opencode (default), agy, claude
Channel  (set OPENCODE_CHANNEL in .env): v1 = stable (default), v2 = beta
v2 start (set OPENCODE_V2_STANDALONE in .env): false (default) or true
Runtime  (set CODEBOX_RUNTIME in .env): default runc, or sysbox-runc
Docker   (set ENABLE_DOCKER in .env): isolated Docker inside codebox (runs under sysbox-runc)
Exchange (set EXCHANGE_ENABLED in .env): file sharing on PROJECT_NETWORK, true (default) or false
         manage it with: codebox exchange status|stop [NET]|audit
Tools    (set TOOLS_ENABLED in .env): shared tools store, read-only at /opt/codebox/tools, true (default) or false
         manage it with: codebox tools recipes|install|list|default|remove|prune|path|service|audit
         agents install catalog tools (set TOOLS_AGENT_INSTALL in .env): true (default) or false,
         up to TOOLS_MAX_SIZE (e.g. 50G, default unlimited), and propose recipes that you review
         with: codebox tools proposals|show|approve|reject
GPU      (set GPU_ENABLED in .env or the project's .codebox.env): pass the GPU through, false (default)
         or true; GPU_TYPE in .env picks how: auto (default), nvidia (NVIDIA Container Toolkit) or dri
---------------------------------------------------------------
```

Any additional arguments not recognized by codebox are passed directly to the launched tool. For example:

```bash
codebox --version            # Passed to OpenCode
codebox --continue           # Passed to OpenCode
codebox --update --version  # --update for codebox, --version for OpenCode
```

### Container Path Structure

When you run `codebox` from any directory, the container creates a path structure:

```
/${CODEBOX_NAME}/hostname/directory-name
```

For example (with default `CODEBOX_NAME=BOX`):

| Host directory | Hostname | Container path |
| --- | --- | --- |
| `~/my-project` | `helix` | `/BOX/helix/my-project` |
| `~/workspace/app` | `helix` | `/BOX/helix/app` |

This makes it clear you're in a containerized environment and shows which machine and project you're working on.

You can temporarily override the container root for a single session with `--name`:

```bash
codebox --name WORKSPACE
```

To make it persistent, set `CODEBOX_NAME` in your `.env` file:

```bash
CODEBOX_NAME=WORKSPACE
```

### Hiding Workspace Paths

The whole current directory is mounted into the container. To keep specific files or folders out of
reach (secrets, credentials, private data), list them with `--exclude` (repeatable) or in a
`.codeboxignore` file at the workspace root. Both sources are combined.

```bash
codebox --exclude secrets --exclude config/prod.env
```

```gitignore
# .codeboxignore: one path or glob per line, relative to the workspace root
secrets
.env
*.pem
certs/**/*.key
```

- Each path is covered by an empty, read-only mount: hidden folders appear empty, hidden files appear
  empty. Nothing on the host is moved, copied, or changed.
- Globs are expanded when codebox starts; files created later that match are **not** hidden. `**`
  requires bash 4 or later on the host.
- Paths that do not exist are skipped with a warning. Paths that resolve outside the workspace
  (for example through a symlink) and the workspace root itself are rejected.
- `.codeboxignore` is mounted read-only, so the container cannot change what the next launch hides. A
  `.codeboxignore` that is a symlink is ignored, since mounting it would expose its target.
- Hidden paths are listed as `[Hidden]` under the volume mounts shown at startup.
- **Git-tracked paths:** inside the container, git reports hidden tracked files as deleted. codebox
  warns at startup; do not commit those deletions from inside the container. Hiding untracked or
  git-ignored paths avoids this entirely.
- At startup the container checks that every hidden path is empty and refuses to start otherwise.
- The protection relies on the container lacking the privileges to unmount (the default
  `--cap-drop ALL` setup). With `ENABLE_DOCKER=true`, Sysbox can place the workspace mount over the
  hidden mounts, so the entrypoint (still root at that point) hides any visible path again before
  dropping to your user. The inner Docker daemon sees the hidden view, but this has not been audited
  as a hard boundary under Sysbox.

### Project Settings

A `.codebox.env` file at the workspace root holds settings for that project only:

```bash
# .codebox.env
GPU_ENABLED=true
```

- Only these keys are honoured: `GPU_ENABLED` (see [GPU Access](#gpu-access)). Other keys and malformed lines are
  ignored with a warning, so a project cannot turn on Docker access, networks or exposed ports.
- Priority: a shell variable, then `.codebox.env`, then `.env`.
- The file is read on the host at launch and mounted read-only, so the agent cannot change the next launch.
  A symlink is ignored.
- Commit it with the project if everyone working on it needs the same settings. A `.codebox.env` in a
  repository you clone takes effect on its first launch.

### Session History Isolation

By default each workspace sees only its own session history, so an agent cannot read conversations from your other
projects. Set `HISTORY_ISOLATION=shared` in `.env` (or the shell) to share the history of all projects, as before.

- **OpenCode**: each workspace gets its own data directory (session database, snapshots) at
  `~/.local/share/codebox/history/<folder>-<checksum>/opencode` (`opencode2` with v2). Its state directory
  (prompt history, recent files, tabs) is per workspace too, for v1 as well as v2.
- **Claude Code**: `~/.claude` stays shared (credentials, settings, plugins, skills), but its history paths
  (`projects/`, `history.jsonl`, `sessions/`, `file-history/`, `todos/`, `plans/`, `paste-cache/`,
  `shell-snapshots/`, `session-env/`) are covered with the workspace's own, at `.../history/<folder>-<checksum>/claude`.
  `~/.claude.json` stays shared.
- **First launch**: codebox copies the workspace's existing history out of the shared stores: the sessions whose
  directory is the workspace or inside it, and the Claude Code project folders (sessions and memories) and prompt
  history of the workspace and its subfolders. The shared stores are never changed, so switching back to `shared`
  shows everything as before (without what was added while isolated). Prompt history in an existing per-workspace
  OpenCode state directory is cleared once, because it was seeded from the shared one and records no project.
  Copies made before subfolders were included are completed once at the next launch, without overwriting anything.
- The copy is made once: sessions or memories written later to the shared stores (by `HISTORY_ISOLATION=shared` or
  a container started before isolation) are not picked up.
- **Logins stay shared**: OpenCode's `auth.json` is mounted from the shared data directory, and Claude Code's
  credentials live in the shared `~/.claude`. Credentials OpenCode v2 keeps in its database are copied at the
  first launch, so a login made later in one workspace may need repeating in another.
- Two instances on the same workspace share its history. The workspace is identified by its host path, so a moved
  or renamed folder starts a new copy.
- At startup the container checks a marker in each private history directory and refuses to start if the shared
  store shows through instead.
- agy (`~/.gemini`) is not isolated.

## How It Works

The `codebox` function:
- Runs from **any directory** (mounts current directory dynamically)
- Auto-detects your **UID/GID** for correct file permissions
- Auto-rebuilds the image when a build-time setting changes: UID/GID, `CODEBOX_NAME`, `OPENCODE_CHANNEL`,
  `ENABLE_AGY`, `ENABLE_CLAUDE_CLI`, `CLAUDE_CODE_VERSION`, `ENABLE_DOCKER`, `ENABLE_SNAKEMAKE_STACK`,
  `SNAKEMAKE_VERSION`, or the codebox scripts baked into the image. Other build settings, such as
  `DOCKER_PACKAGES` and `OPENCODE_VERSION`, take effect after `codebox --update`
- Mounts your OpenCode config, auth, and history
- Refuses to run in protected directories unless `--force` is given (see [Protected Directories](#protected-directories))
- Checks for `.env` file and guides you if missing
- Tells the agent about its environment (see [Agent Environment Context](#agent-environment-context))

### Agent Environment Context

At startup, the container writes `~/.codebox/environment.md` describing this instance to the agent: the
container is disposable and only the project folder persists, there is no root/sudo/apt, which workspace paths
are hidden, whether a private Docker daemon is available, which [shared tools](#shared-tools) are installed, and, on a `PROJECT_NETWORK`, its alias and the tools
that apply (`codebox-put`/`-get`/`-ls`, `codebox-send`, whether it is exposed).

- **OpenCode** loads it through the `instructions` field of `OPENCODE_CONFIG_CONTENT`, merged with any value you
  set in `.env`.
- **Claude Code** loads it with `--append-system-prompt-file`, so it survives compaction. In `codebox --bash`, a
  `claude` shell function applies the same flag.

The file lives only inside the container; it is never written to the workspace or to a host config directory.
You no longer need a codebox section in your `AGENTS.md`; remove it if you copied one from an older
`config.opencode.example/AGENTS.md`.

## OpenCode Directories

OpenCode uses several directories for different purposes:

| Directory | Purpose | CodeBox location |
|-----------|---------|-----------------|
| `~/.config/opencode` | **Config**: Settings, agents, etc | Optional host mount |
| `~/.local/share/opencode` | **Data**: Auth tokens, logs, session data | Mounted from host |
| `~/.local/state/opencode` | **State**: History, UI state, Favorites | Mounted from host |
| `~/.cache/opencode` | **Cache**: Temporary files, downloads | Mounted from host |
| `/usr/local/bin/opencode` | **Binary**: OpenCode executable | Container only |

When `OPENCODE_CHANNEL=v2`, the data, state, and cache directories use an `opencode2` suffix on the host
(`~/.local/share/opencode2`, `~/.local/state/opencode2`, `~/.cache/opencode2`) and are mounted to the same
container paths, so the v1 session database is never mutated.

Directories mounted on the host will be automatically created if needed on first run of codebox.

```bash
# To get a list of directories used by OpenCode
codebox uninstall --dry-run
# 'uninstall --dry-run' is passed through to opencode
```

### Volume Mounts

When you run `codebox`, these directories are mounted into the container (with `OPENCODE_CHANNEL=v2`, the
OpenCode host directories use the `opencode2` suffix described above). `dev` is the default container user; set
`USERNAME` in `.env` to change it (the host shell's `USERNAME` is ignored):

| Host | Container | Purpose |
|------|-----------|---------|
| Current directory | `/${CODEBOX_NAME}/hostname/dirname` | Your project files (dynamic) |
| Empty read-only mounts | Paths from `--exclude` / `.codeboxignore` | [Hidden workspace paths](#hiding-workspace-paths) |
| `.codeboxignore` (read-only) | `/${CODEBOX_NAME}/hostname/dirname/.codeboxignore` | Only when the file exists |
| `.codebox.env` (read-only) | `/${CODEBOX_NAME}/hostname/dirname/.codebox.env` | [Project settings](#project-settings), only when the file exists |
| [`HOST_OPENCODE_CONFIG_DIR`](#opencode-config-directory) | `/home/dev/.config/opencode` | Settings, preferences (only when set) |
| `~/.local/share/codebox/history/<folder>-<checksum>/opencode` | `/home/dev/.local/share/opencode` | This workspace's session database, logs ([history isolation](#session-history-isolation), the default) |
| `~/.local/share/opencode/auth.json` | `/home/dev/.local/share/opencode/auth.json` | Shared auth tokens (with history isolation) |
| `~/.local/share/opencode` | `/home/dev/.local/share/opencode` | Auth tokens, logs, session database of all projects (only with `HISTORY_ISOLATION=shared`) |
| `~/.local/state/opencode` | `/home/dev/.local/state/opencode` | History, state (v1 with `HISTORY_ISOLATION=shared`) |
| `~/.local/state/opencode2/instances/<folder>-<checksum>` | `/home/dev/.local/state/opencode` | Per-workspace state (v2, and v1 with history isolation; see [Multiple instances](#opencode-v2-beta)); `locks/` stays shared |
| `~/.cache/opencode` | `/home/dev/.cache/opencode` | Cache |
| `~/.gemini` | `/home/dev/.gemini` | agy settings, history, auth (only with `--agy`) |
| `~/.claude` | `/home/dev/.claude` | Claude Code config, credentials, sessions (only when `ENABLE_CLAUDE_CLI=true`) |
| `~/.local/share/codebox/history/<folder>-<checksum>/claude/*` | `/home/dev/.claude/{projects,history.jsonl,...}` | This workspace's Claude Code history ([history isolation](#session-history-isolation); only when `ENABLE_CLAUDE_CLI=true`) |
| `~/.claude.json` | `/home/dev/.claude.json` | Claude Code app state/onboarding (only when `ENABLE_CLAUDE_CLI=true`; not used with a [custom config directory](#claude-code-cli)) |
| Wayland socket, `/tmp/.X11-unix`, X11 cookie | Same paths / `/tmp/.codebox.Xauthority` | [Clipboard](#clipboard) (per `DISPLAY_FORWARDING`) |
| Docker volume `DOCKER_DATA_VOLUME` | `/var/lib/docker` | Inner Docker data (only with `ENABLE_DOCKER=true` and the volume set) |
| `~/.local/share/codebox/tools/<codename>-<arch>/` (read-only) | `/opt/codebox/tools` | [Shared tools](#shared-tools) (unless `TOOLS_ENABLED=false`) |
| `~/.local/share/codebox/tools/service/run/` (read-only) | `/run/codebox-tools` | Socket of the [tools service](#agents-installing-tools) (unless `TOOLS_AGENT_INSTALL=false`) |

The exchange folder (`~/.local/share/codebox/exchange/<network>/`) is mounted only into the exchange container,
never into agent containers; likewise the tools service's tokens and audit log
(`~/.local/share/codebox/tools/service/{tokens,audit}/`) are mounted only into the tools service. Set `SHOW_MOUNTS=false` in `.env` to hide the mount list printed at startup.

## Configuration

### API Keys

Edit `.env` (or wherever you cloned the repository) and add API keys for your chosen provider(s):

```bash
ANTHROPIC_API_KEY=your_key
OPENAI_API_KEY=your_key
```

`.env.example` lists the other supported provider keys (Gemini/Google, Groq, Mistral, DeepSeek, Cohere,
Perplexity, OpenCode Zen).


### OAuth & Provider Authentication

Some providers require OAuth authentication instead of API keys:

**OpenAI OAuth:**
1. Start codebox with the `--oauth` flag to enable the OAuth callback server:
   ```bash
   codebox --oauth
   ```
2. Inside OpenCode, run the `/connect` command
3. OpenCode will provide an OpenAI authentication URL
4. Copy this URL and open it in your host machine's web browser
5. Complete the authentication in your browser
6. Return to OpenCode - the connection will be established

If you are connecting from a remote server, set up SSH port forwarding so the OAuth callback can reach your local browser:
```bash
ssh -L 1455:localhost:1455 SERVER
```

**GitHub Copilot:**
- Use the `/connect` command within OpenCode to link your GitHub account
- Follow the on-screen authentication prompts

Once connected, authentication tokens are stored in `~/.local/share/opencode` and persist across container sessions.

### OpenCode Config Directory

The `config.opencode.example/` directory provides a ready-made OpenCode configuration you can copy into your own config directory. This is useful if you want a version-controlled setup with `opencode.json`, `AGENTS.md`, and optional subdirectories like `agents/`, `commands/`, or `themes/`.

To use it with CodeBox, copy the folder to a location you control and set `HOST_OPENCODE_CONFIG_DIR` in `.env` to that absolute path. When set, CodeBox mounts it to `~/.config/opencode` inside the container, so your OpenCode configuration persists across sessions and acts as the global config layer.

Example using the default OpenCode config path:

```bash
cp -R config.opencode.example ~/.config/opencode
```

```bash
# Must be an absolute path
HOST_OPENCODE_CONFIG_DIR=/home/your-username/.config/opencode
```

For details on supported files, directory structure, and precedence, see `config.opencode.example/README.md` and the `OpenCode Config Directory` section in `.env.example`.

**Global `AGENTS.md` and `~/.claude/CLAUDE.md`:** without a global `AGENTS.md`, OpenCode falls back to
`~/.claude/CLAUDE.md`, which is mounted when `ENABLE_CLAUDE_CLI=true`.

- **`HOST_OPENCODE_CONFIG_DIR` not set:** the config directory lives only in the container, and CodeBox writes a
  placeholder `AGENTS.md` there so OpenCode does not pick up your host `~/.claude/CLAUDE.md`.
- **`HOST_OPENCODE_CONFIG_DIR` set:** CodeBox does not write into it, so without an `AGENTS.md` OpenCode falls back to
  `~/.claude/CLAUDE.md` exactly as on the host. Add an `AGENTS.md` (even a short one) to avoid that.
  `OPENCODE_DISABLE_CLAUDE_CODE_PROMPT=1` in `.env` also works, but it disables the fallback to a project's
  `CLAUDE.md` too.

### Antigravity CLI (agy)

CodeBox can launch [Google's Antigravity CLI](https://antigravity.google) (`agy`) instead of OpenCode.

**Enable agy in the image** (opt-in build arg, requires a rebuild):

```bash
# .env
ENABLE_AGY=true
```

The first run of `codebox` will detect the change and rebuild the image with `agy` installed to `/usr/local/bin`. Self-updates are disabled (`AGY_CLI_DISABLE_AUTO_UPDATE=true`), so the version is pinned at build time — rebuild with `codebox --update` to update it.

**Launch agy** — either pass the flag per invocation:

```bash
codebox --agy
```

or make it the default launcher in `.env`:

```bash
# .env
DEFAULT_LAUNCHER=agy
```

Arguments not recognized by codebox are forwarded to `agy` (e.g. `codebox --agy "explain this repo"`).

**Data & configuration:** agy stores settings, history, and auth tokens in `~/.gemini/antigravity-cli/`. When launching in agy mode, CodeBox mounts your host `~/.gemini` directory into the container (created automatically if missing) so this data persists across sessions.

**Authentication:** the container has no OS keyring or browser, so two flows are supported:

- **Gemini API key (recommended for reliability):** set `"modelProvider": "gemini"` in `~/.gemini/antigravity-cli/settings.json` and add `GEMINI_API_KEY` to `.env`. This skips the sign-in screen entirely. Get a key at [Google AI Studio](https://aistudio.google.com/app/api-keys).
- **Remote SSH OAuth flow (Google account):** set `AGY_REMOTE_AUTH=true` in `.env`. CodeBox fabricates SSH environment variables so `agy` uses its browser-based remote sign-in: it prints a secure authorization URL → open it in your local browser → sign in → paste the returned code back into the terminal. The token is stored in the mounted `~/.gemini` directory and persists across sessions. If your host session is already over SSH, the real `SSH_*` variables are passed through automatically.

### Claude Code CLI

CodeBox can optionally install [Anthropic's Claude Code CLI](https://code.claude.com/docs) inside the container using the official native installer. This is opt-in at build time.

1. Enable it in `.env`:
   ```bash
   ENABLE_CLAUDE_CLI=true
   # Optionally pin a channel/version: latest | stable | X.Y.Z
   CLAUDE_CODE_VERSION=latest
   ```
2. Rebuild the image:
   ```bash
   codebox --update
   ```
3. Launch it:
   ```bash
   codebox --claude        # Launch Claude Code
   codebox --opencode      # Launch OpenCode (override)
   codebox                 # Launch the default launcher (see below)
   ```

**Choosing the default launcher:** set `DEFAULT_LAUNCHER` in `.env` to `opencode` (default), `agy`, or `claude`. Per-session flags (`--opencode` / `--agy` / `--claude`) take precedence, and `--bash` always opens a shell.

```bash
DEFAULT_LAUNCHER=claude
```

**Authentication:** Claude Code uses either `ANTHROPIC_API_KEY` or a `CLAUDE_CODE_OAUTH_TOKEN`. Add one to `.env`. Credentials are stored in `~/.claude/.credentials.json`.

**Persistence:** the host `~/.claude` directory and `~/.claude.json` file are mounted into the container, so global configuration and session history persist across runs. These are the same locations a host Claude Code install uses, so state is shared between host and container. CodeBox creates them if missing.

**Custom config directory:** if you use `CLAUDE_CONFIG_DIR` on the host (for example, separate work and personal profiles), CodeBox can mount that directory instead. It is mounted at `~/.claude` in the container with `CLAUDE_CONFIG_DIR` pointing to it, so Claude reads `.claude.json` from inside the directory, as it does on the host. The directory must already exist. The first match wins:

1. `--claude-config DIR` (per session)
2. `HOST_CLAUDE_CONFIG_DIR` in `.env`
3. `CLAUDE_CONFIG_DIR` in the host environment
4. Default: `~/.claude` + `~/.claude.json`

```bash
codebox --claude --claude-config ~/.claude-work
```

### Sysbox Runtime and Docker Inside CodeBox

CodeBox can run under the [Sysbox](https://github.com/nestybox/sysbox) container runtime, and with it run its own Docker daemon. The agent can then build images and run containers without access to the host Docker daemon: it never sees the host's containers, images or socket.

1. Install Sysbox on the host and check that Docker lists it:

   ```bash
   docker info --format '{{range $name, $_ := .Runtimes}}{{println $name}}{{end}}'
   ```

2. Configure `.env`:

   ```bash
   ENABLE_DOCKER=true   # implies CODEBOX_RUNTIME=sysbox-runc
   # Optional: keep pulled images and build cache between sessions
   DOCKER_DATA_VOLUME=codebox-docker
   ```

3. Run `codebox` (the image is rebuilt with Docker Engine, buildx and compose installed).

How it works:

- `CODEBOX_RUNTIME` alone only changes the runtime (`docker run --runtime`); you can use Sysbox without `ENABLE_DOCKER`. It can also be set from the shell: `CODEBOX_RUNTIME=sysbox-runc codebox`.
- With `ENABLE_DOCKER=true`, the container starts as root, `entrypoint.sh` starts `dockerd` (log: `/var/log/codebox-dockerd.log`), and then runs the tool as your normal user, who is in the `docker` group. Sysbox maps the container's root to an unprivileged host user, so `--cap-drop ALL` and `no-new-privileges` are not applied in this mode. No `--privileged` container and no host socket mount are used.
- `ENABLE_DOCKER=true` always runs under Sysbox: if `CODEBOX_RUNTIME` is unset it defaults to `sysbox-runc`, and any other runtime is refused.
- `ENABLE_DOCKER` can also be set from the shell, which takes precedence over `.env`: `ENABLE_DOCKER=true codebox`. Each setting has its own image (`opencode-dev:latest` without Docker, `opencode-dev:docker` with it), so switching between runs does not rebuild. Each image is built the first time it is needed. `codebox --update` rebuilds only the image for the current setting; to update both, run it once with each setting.
- Without `DOCKER_DATA_VOLUME`, the inner daemon's images and containers are discarded when codebox exits. A data volume can be used by only one running codebox at a time.
- Inner containers can bind-mount paths from inside codebox, such as the workspace (`$PWD`).

### GPU Access

Set `GPU_ENABLED=true` to pass the machine's GPU through, for example so Blender's Cycles renders on it. It is
off by default. Set it per project in [`.codebox.env`](#project-settings), in `.env` for every project, or
per launch: `GPU_ENABLED=true codebox`.

How the GPU is passed depends on the machine. `GPU_TYPE` in `.env` (or the shell) chooses; it is a machine
setting, so a project cannot set it:

- `auto` (default): NVIDIA when the machine has an NVIDIA driver (found through its device files, or
  `nvidia-smi` on WSL2, which has none) and the
  [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/), otherwise the
  `/dev/dri` devices (Intel, AMD).
- `nvidia`: `--gpus all` with the compute, utility and graphics driver capabilities. The toolkit adds the host
  driver's CUDA, OptiX, OpenGL, EGL and Vulkan libraries and `nvidia-smi` to the container.
- `dri`: the `/dev/dri` devices (and `/dev/kfd` for AMD), with the container user added to the groups that own
  them (`render`, `video`). This gives device access only; the drivers that use it (Mesa for OpenGL and Vulkan,
  Level Zero or ROCm for compute) are not in the image.

What works:

- **NVIDIA:** Cycles with CUDA or OptiX. In a Blender script, set the Cycles preferences'
  `compute_device_type` to `"OPTIX"` (or `"CUDA"`), enable the devices, and set `scene.cycles.device = "GPU"`.
- **Intel:** Cycles GPU rendering (oneAPI) only supports Arc and newer integrated GPUs (Core Ultra), and needs
  Intel's Level Zero runtime. Older integrated GPUs can only accelerate OpenGL (EEVEE, the viewport).
- **EEVEE** needs an OpenGL context. Blender's official build gets it from an X display, even in background
  mode; headless use with a GPU has not been tested yet.

If no usable GPU is found, codebox warns and starts without one. `GPU_ENABLED` is ignored with
`ENABLE_DOCKER=true`. GPU access lets the agent talk to the GPU driver directly, so enable it only for projects
that need it.

### Timezone

If session timestamps appear in UTC, set your local timezone in `.env` so the container formats times correctly:

```bash
TZ=America/Edmonton
```

### Clipboard

Pasting from the host clipboard into OpenCode or Claude Code needs access to the host display. `codebox` forwards the display sessions selected by `DISPLAY_FORWARDING` in `.env`:

- `auto` (default): forwards every session it finds: Wayland if the `$WAYLAND_DISPLAY` socket exists, and X11 if `DISPLAY` is set
- `wayland`: mounts the Wayland socket from `$XDG_RUNTIME_DIR`
- `x11`: mounts `/tmp/.X11-unix` and a copy of the X11 cookie
- `both`: forwards Wayland and X11, warning about any that is unavailable
- `none`: no display forwarding

**Why X11 is forwarded on Wayland desktops:** OpenCode v2 reads the clipboard through a Wayland clipboard-manager protocol that GNOME (Mutter) does not offer, so on GNOME it falls back to Xwayland. KDE Plasma, Sway and Hyprland work with Wayland alone, and forwarding X11 as well does no harm there. Do not use `DISPLAY_FORWARDING=wayland` on GNOME hosts.

**X11 cookie:** the host cookie is bound to the host name, which differs inside the container. Each launch writes its own copy with a wildcard host name to `$XDG_RUNTIME_DIR/codebox-xauth/`, mounted read-only at `/tmp/.codebox.Xauthority`. Files that no container mounts any more are removed on the next launch. This requires `xauth` on the host; without it the host Xauthority file is mounted as-is, with a warning, and may not match.

**Packages:**

- OpenCode v2 talks to the display directly and needs `libxcb1` and `libwayland-client0`, which are included in the image. They are loaded at runtime, so if they are missing paste silently does nothing.
- Claude Code needs a clipboard tool: add `xclip` (X11) or `wl-clipboard` (Wayland) to `DOCKER_PACKAGES` and rebuild with `codebox -u`.

**Pasting in OpenCode v2:** Ctrl+V pastes an image or text from the host clipboard (image first). Ctrl+Shift+V is the terminal's own text paste and does not go through OpenCode.

**Known limitation:** the cookie is a snapshot. If Xwayland restarts on the host (for example after logging out and in), containers started earlier fail with `Authorization required` and must be relaunched.

### Git Configuration

Add to `.env` for proper commit attribution:

```bash
GIT_AUTHOR_NAME="Your Name"
GIT_AUTHOR_EMAIL="your.email@example.com"
GIT_COMMITTER_NAME="Your Name"
GIT_COMMITTER_EMAIL="your.email@example.com"
```

### Extra Packages and Optional Stacks

Add Ubuntu packages to the image with `DOCKER_PACKAGES` (space-separated). Changing it does not trigger a rebuild
on its own; run `codebox --update` afterwards.

```bash
DOCKER_PACKAGES=tree vim wget unzip
```

Set `ENABLE_SNAKEMAKE_STACK=true` to install micromamba and create a `snk` environment with Snakemake and mamba
(from conda-forge and bioconda). `SNAKEMAKE_VERSION` sets the minimum Snakemake version (default: `8.30`).
Changing either setting rebuilds the image on the next run.

```bash
ENABLE_SNAKEMAKE_STACK=true
SNAKEMAKE_VERSION=8.30
```

### Protected Directories

`codebox` refuses to start in your home directory itself or anywhere outside it, because the whole current
directory is mounted into the container. Rerun with `--force` to continue anyway. Add more directories with
`PROTECTED_DIRS` (colon-separated absolute paths). Only the listed directories themselves are protected, not
their subdirectories.

```bash
PROTECTED_DIRS="/home/you/important:/home/you/production"
```

## OpenCode v2 (beta)

CodeBox can install either the stable **v1** channel or the **v2** beta channel. Both use the same `opencode`
command, so this is a **build-time toggle** configured in `.env` (not a runtime flag), which keeps the image
deterministic for scripts and integrations:

```bash
# .env
OPENCODE_CHANNEL=v2
```

The channel is baked into the image. Switching it is detected on the next run and rewrites the image
automatically (or force it with `codebox --update`).

**Data isolation:** v2 writes to `~/.local/share/opencode2`, `~/.local/state/opencode2`, and
`~/.cache/opencode2` on the host, mounted to the standard container paths. This prevents v2 from mutating the
v1 session database. Config locations (`~/.config/opencode/opencode.json(c)`) are shared; v2 reads existing v1
configuration and normalizes it in memory without rewriting the source file.

**Multiple instances:** without `--standalone`, v2 runs a background service and registers it in
`~/.local/state/opencode/service.json` with a container-local URL and PID. If containers shared that file,
each instance would see the others' service as unreachable, then kill and replace it, so every instance keeps
showing "backend disconnected/connected". To prevent this, each v2 container mounts its own state directory,
`~/.local/state/opencode2/instances/<folder>-<checksum>` (keyed by workspace path, so prompt history and recent
models and open session tabs persist per project). A second container in the same folder gets a numbered
slot (`…-2`). On every launch, UI state files missing from the instance (prompt history, recent models,
`latest/tui/tabs.json`, …) are copied from the project's main slot, or from the shared state directory, so
existing tabs and history carry over. The `locks/` directory and the session database
(`~/.local/share/opencode2`) remain shared.

**What to expect in v2:** the main breaking changes are the plugin API, the server API/clients, and the terminal
client config (layered `tui.json(c)` files become a single global `~/.config/opencode/cli.json`). Existing
agents, commands, skills, and server config are intended to keep working. See the
[OpenCode v2 migration guide](https://opencode.ai/v2/docs/migrate-v1/) for details.

**Version pinning** works per channel via `OPENCODE_VERSION`:

```bash
# .env
OPENCODE_CHANNEL=v2
OPENCODE_VERSION=2.0.16   # omit or set "latest" to track the newest v2 release
```

To revert to stable, set `OPENCODE_CHANNEL=v1` (or remove the line) and rerun codebox.

**Standalone mode:** set `OPENCODE_V2_STANDALONE=true` in `.env` to start v2 as `opencode --standalone`
(default: `false`). Override it per session with `codebox --standalone` or `codebox --no-standalone`. The
setting takes effect at launch (no rebuild) and is ignored for v1, `--agy`, `--claude`, and `--bash`; passing
either flag in those cases prints a warning. Because codebox consumes `--standalone`, it is not forwarded to
OpenCode as a regular argument.

### Agent-to-agent prompts (`--expose`)

One codebox instance can send prompts to another over a Docker network. Each agent keeps working only on its
own container's mounts: the sender never gets access to the other workspace, it only asks the other agent to
do something there.

```bash
# One-time setup
docker network create agents
echo "OPENCODE_SERVER_PASSWORD=$(openssl rand -hex 24)" >> ~/path/to/codebox/.env

# Instance B (receives prompts), in ~/projB
PROJECT_NETWORK=agents codebox --expose            # reachable as "projb"

# Instance A (sends prompts), in ~/projA; --expose is not needed here
PROJECT_NETWORK=agents codebox
# Inside A (shell tool or `codebox --bash`):
codebox-send projb "Run the test suite and summarize the failures"
codebox-send --session ses_... projb "Now fix the first one"   # continue the same session
```

How it works:

- **Server mode:** instead of the background service, the entrypoint starts `opencode serve --hostname 0.0.0.0`
  from the workspace folder and attaches the TUI to it (`opencode --server http://127.0.0.1:<port>`), so you
  keep using B interactively. Sessions created remotely default to the server's working directory, so they land
  in B's workspace without A knowing its path. `--expose` replaces `--standalone` for that instance.
- **Addressing:** the container is named `codebox-<alias>` and joins `PROJECT_NETWORK` with the network alias
  `<alias>` (default: the workspace folder name, lowercased; override with `--alias NAME`). The port
  (`CODEBOX_EXPOSE_PORT`, default `4096`) is never published to the host.
- **Authentication:** `OPENCODE_SERVER_PASSWORD` in `.env` is required. Because `.env` is passed to every
  container, A has the password automatically; `codebox-send` uses it (user `opencode`). OpenCode hides the
  variable from the shells it starts for the agent, so `entrypoint.sh` keeps a private copy in
  `~/.codebox/server-password` (mode 600, inside the container only, gone when it exits) and `codebox-send`
  reads it from there.
- **`codebox-send`:** creates a session on the peer (or continues one with `--session`), sends the prompt
  (arguments or stdin), waits for the run to finish (`--timeout`, default 600s) and prints the agent's final
  reply. The session ID is printed to stderr. Use `--no-wait` to return right after sending. Brief connection
  errors while waiting are retried. The sessions appear in B's session list, titled `From <sender>` (the
  sender's alias, or its workspace folder name when it is not exposed).
- **Port:** `CODEBOX_EXPOSE_PORT` in `.env` only sets the port number (for exposed instances and as the
  default for `codebox-send`); an instance is exposed only when launched with `--expose`.
- **Server log:** `~/.local/state/opencode/codebox-serve.log` inside B.

Requirements and safeguards: `--expose` only works with OpenCode v2 launched as OpenCode, refuses to start
without `PROJECT_NETWORK` (the default bridge has no name resolution and is shared by every container) or
without a password, and refuses an alias that is already used by another container. `PROJECT_NETWORK` can be
set in the shell or in `.env`, and the network must exist.

Do not set `hostname` in the shared `~/.config/opencode/service.json` to expose instances: that applies to every
non-standalone instance on every network. Never set its `remote` key either; it opens a public tunnel.

## Sharing Files Between Instances

Instances on the same `PROJECT_NETWORK` can share files (build outputs, reports, datasets) through an
**exchange**: a separate container that owns a persistent folder on the host. Agents never see that folder;
they publish and fetch files over the network with three commands, and every action is written to an audit log
that agents cannot change.

```bash
# Inside instance B (alias "projb"): publish a build output
codebox-put dist/app.bin                 # → published projb/app.bin v1 (4.2M, sha256 3f2a…)
codebox-put build/report.pdf reports/q4.pdf

# Inside instance A: list and fetch
codebox-ls                               # latest version of every file; -a for all versions
codebox-get projb/app.bin                # → ./app.bin (sha256 verified)
codebox-get projb/app.bin@1 vendor/      # a specific version, into a folder

# On the host
codebox exchange status                  # exchanges and instances per network
codebox exchange audit --alias projb     # who published or fetched what, and when
codebox exchange stop                    # stop exchanges (files are kept)
```

Combined with [`codebox-send`](#agent-to-agent-prompts---expose), one agent can ask another to build something
and then fetch the result: `codebox-send projb "build the release and publish it with codebox-put"`, then
`codebox-get projb/app.bin`.

How it works:

- **Lifecycle:** the exchange (`codebox-exchange-<network>`) starts with the first codebox instance on a network
  and stops when the last one exits. Files persist in `~/.local/share/codebox/exchange/<network>/` between runs.
  It runs from the codebox image as your user, with no capabilities, a read-only root filesystem and no
  published port.
- **Identity:** every instance on a network has an alias: `--alias NAME`, or the workspace folder name
  (lowercased; `-2`, `-3`, … is appended when it is taken, except for `--expose` instances, which refuse to
  start instead so peers always reach the alias they expect). Each launch gets a random token that only that
  container and the exchange know, so the audit log records who did what, and an instance can only publish under
  its own alias (`projb/…`). Every instance on the network can read every file.
- **Versions:** publishing an existing name creates a new version; versions are never overwritten. Each one is
  stored with its SHA-256, which `codebox-get` verifies before saving. Agents cannot delete files.
- **Audit:** `~/.local/share/codebox/exchange/<network>/audit/audit.jsonl` gets one line per request (publish,
  fetch, list, denied, expired), with time, alias, file, version, size and hash.

Settings (`.env`):

| Variable | Default | Description |
|---|---|---|
| `EXCHANGE_ENABLED` | `true` | Set to `false` to never start an exchange |
| `EXCHANGE_PORT` | `4097` | Port inside the network (never published to the host) |
| `EXCHANGE_RETENTION` | empty (forever) | Delete versions older than this, e.g. `30d`, `12h` |
| `EXCHANGE_MAX_FILE_SIZE` | empty (no limit) | Largest accepted file, e.g. `500M`, `2G` |

The exchange guarantees that sharing through it is audited and cannot be bypassed. It does not stop every
other way data can move between instances: the OpenCode session database
(`~/.local/share/opencode2`) is shared by all containers, `codebox-send` lets agents exchange text (visible in
the session history), and agents with internet access can use outside services.

## Shared Tools

Heavy tools such as Blender or FreeCAD are installed once on the host, into a **tools store** that every codebox
instance mounts read-only at `/opt/codebox/tools`. Agents no longer copy them into each project, installed tools
survive the disposable containers, and agents cannot change or break them.

```bash
# On the host
codebox tools recipes                    # tools that can be installed
codebox tools install blender            # the recipe's default version; blender@VERSION for another one
codebox tools list                       # installed tools and versions
codebox tools default blender@4.2.3      # version used when an agent asks for "blender"
codebox tools remove blender@4.2.3
codebox tools prune                      # remove old versions: shows them, then asks (--keep N, --dry-run, --yes)
codebox tools repair                     # apply newer installer fixes to installed tools
codebox tools path                       # the store directory on the host
```

- **Installing:** `codebox tools` runs the installer in a short-lived container from the codebox image, as your
  user with no capabilities, and with the store mounted read-write at the same `/opt/codebox/tools` path that
  agents see (some tools embed their install path). It needs network access for the downloads. The image must
  exist and be current: run `codebox` once first if it asks you to.
- **Recipes:** built-in recipes (Blender, FreeCAD and the Noto fonts) live in
  [`tools/recipes/`](tools/recipes/README.md), which also documents the recipe format. Your own recipes go in `~/.local/share/codebox/tools/recipes/`; a user recipe
  replaces a built-in one with the same name.
- **Store:** `~/.local/share/codebox/tools/<codename>-<arch>/`, one per Ubuntu release and architecture of the
  image (for example `noble-amd64`), since installed packages and binaries only run there. If the image moves to
  another Ubuntu release, tools are installed again into a new store.
- **Fonts:** a recipe without commands (such as `noto-core`, `noto-cjk`, `noto-emoji`) only installs content;
  its fonts are visible to every shared tool. Fonts that come with a tool stay private to it.
- **Agents:** their [environment notes](#agent-environment-context) list the installed tools, and they can install
  catalog tools themselves (see below).
- **Concurrency:** `codebox tools install` on the host and installs requested by agents can run at the same time;
  the installer serializes writes with a lock in the store.
- Set `TOOLS_ENABLED=false` in `.env` (or `TOOLS_ENABLED=false codebox`) to launch without the store.

### Agents installing tools

An agent that needs a catalog tool can install it into the shared store, so it is there for every instance:

```bash
# Inside a codebox instance
codebox-tools install blender            # or blender@VERSION; asks you for approval first
```

```bash
# On the host
codebox tools service status             # is the service running, which store, how many instances use it
codebox tools audit                      # who asked for what, and what happened (--instance, --name, --json)
codebox tools service stop               # installed tools are kept
```

- **Approval:** OpenCode v2 and Claude Code ask you before the agent runs `codebox-tools install` (an OpenCode
  managed policy and Claude Code managed settings, baked into the image). OpenCode v1 has no such prompt, and
  agy and `codebox --bash` sessions run it without asking.
- **The service is the boundary, the prompt is consent:** agents never get write access to the store. A separate
  container, `codebox-tools`, does the work, and it only installs, only from a recipe (built-in or yours) that
  carries its own checksum, whatever the agent asks for: no URLs and no checksum overrides. Use `codebox tools`
  on the host for anything else (removing versions, changing defaults, recipes without a checksum).
- **Transport:** agents reach the service through a UNIX socket in `~/.local/share/codebox/tools/service/run/`,
  mounted read-only at `/run/codebox-tools`, rather than a shared Docker network, which would let unrelated
  instances reach each other. Each launch gets a random token that only that container and the service know
  (passed through the environment, never on a command line), so every request is attributed to an instance.
- **Audit:** `~/.local/share/codebox/tools/service/audit/*.jsonl` gets one line per request, including refused ones,
  plus your approvals, rejections and prunes (instance `host`).
- **Quota:** set `TOOLS_MAX_SIZE` in `.env` (for example `50G`) and the service refuses agent installs once the
  store would grow past it. Your own `codebox tools install` is not limited, but warns when the store is already
  over. A change applies when the service restarts (once no instance uses it).
- **Lifecycle:** the service starts with the first instance that uses it and stops when the last one exits. It runs
  from the codebox image as your user, with no capabilities, a read-only root filesystem and network access for
  the downloads. After a codebox update it is restarted with the new image once no instance uses it. If it
  cannot start, instances launch anyway; only agent installs are unavailable.
- Set `TOOLS_AGENT_INSTALL=false` in `.env` (or `TOOLS_AGENT_INSTALL=false codebox`) to keep the store read-only
  for agents with no way to request installs; ask them to tell you which tool they need instead.

### Recipes proposed by agents

When no recipe exists for a tool, an agent can write one and propose it. Nothing is installed until you approve it:

```bash
# Inside a codebox instance
codebox-tools propose mytool.toml         # the service validates it and queues it for you
```

```bash
# On the host
codebox tools proposals                  # pending proposals: who, when, why, how many warnings
codebox tools show ID                    # review it: download URL, checksum, commands, packages, warnings, diff
codebox tools approve ID                 # saves it as ~/.local/share/codebox/tools/recipes/NAME.toml
codebox tools reject ID                  # discards it
```

- **Review:** `show` re-validates the recipe with the installer (no network) and highlights what deserves a look:
  where the download comes from, the checksum, the commands put on `PATH`, Ubuntu packages and environment
  variables. When you already have a recipe with that name, or a built-in one exists, it shows the diff.
- **Approve:** the recipe is validated again and copied into your recipes. An existing recipe of yours is only
  replaced with `--force`; replacing a built-in recipe is allowed, with a warning. Then the agent can run
  `codebox-tools install NAME` (or you `codebox tools install NAME`).
- Proposals live in `~/.local/share/codebox/tools/service/proposals/` until you approve or reject them.

## Updating OpenCode

To update to the latest version of the currently selected channel:

```bash
codebox --update
```

`--update` rebuilds with `--pull --no-cache`, so it also picks up a new `latest` release for whichever channel
`OPENCODE_CHANNEL` is set to.

## Troubleshooting

### Permission denied while building

If you see an error like this when CodeBox tries to build the image, your user likely does not have permission to access the Docker daemon:

```
ERROR: permission denied while trying to connect to the Docker daemon socket at unix:///var/run/docker.sock: Get "http://%2Fvar%2Frun%2Fdocker.sock/_ping": dial unix /var/run/docker.sock: connect: permission denied
```

On most Linux systems, the typical fix is to add your user to the `docker` group, then log out and back in:

```bash
sudo usermod -aG docker $USER
```

After re-login, re-run `codebox` and the build should proceed.

### Clipboard paste not working

Run these checks inside the container (`codebox --bash`):

| Check | Command | Expected |
|---|---|---|
| Display variables | `env \| grep -E '^(DISPLAY\|WAYLAND_DISPLAY\|XAUTHORITY\|XDG_RUNTIME_DIR)='` | `DISPLAY` and `XAUTHORITY=/tmp/.codebox.Xauthority`, plus the Wayland variables on Wayland hosts |
| Sockets mounted | `ls -l /tmp/.X11-unix/ /tmp/$WAYLAND_DISPLAY` | `X0` (or your display) and the Wayland socket |
| Cookie not empty | `wc -c "$XAUTHORITY"` | more than 0 bytes |
| Libraries present | `ldconfig -p \| grep -E 'libxcb.so.1\|libwayland-client.so.0'` | both listed |
| X11 access works | `xclip -selection clipboard -o` (needs `xclip`) | the clipboard contents, not `Authorization required` |
| Paste key binding | `grep -A3 keybinds ~/.config/opencode/cli.json` | no `prompt.paste` override (the default is Ctrl+V) |

On the host, `WAYLAND_DEBUG=1 wl-paste 2>&1 | grep -E 'data_control_manager|wl_data_device_manager'` shows whether the compositor offers a clipboard-manager protocol. If no `data_control_manager` appears, OpenCode v2 needs X11.

| Symptom | Likely cause |
|---|---|
| Ctrl+V does nothing, no error | X11 not forwarded (`DISPLAY_FORWARDING=wayland` on GNOME), missing libraries, or `prompt.paste` rebound in `cli.json` |
| `Authorization required, but no authorization protocol specified` | Xwayland restarted on the host after the container started: relaunch the container |
| `wl-paste` works but OpenCode does not | Expected on GNOME without X11: `wl-paste` briefly opens a focused window, which OpenCode does not do |


### Check Version

```bash
codebox --version
```

### Debug Container

Run with shell access for debugging:

```bash
codebox --bash
```

### Docker Storage Management

If you run CodeBox frequently, Docker build cache and dangling image layers can accumulate over time.

- Run manual cleanup before a session:

```bash
codebox --prune
```

- Enable automatic cleanup in `.env` after image rebuilds/updates:

```bash
AUTO_PRUNE=true
PRUNE_MAX_AGE=168h
```

`PRUNE_MAX_AGE` controls which build cache entries are removed by `docker builder prune`.

## Cross-Platform Support

The setup automatically adapts to each system's UID/GID:
- Auto-detects UID/GID on every run
- Works on Mac (ARM64), Linux servers, and WSL
- No manual configuration needed

## Files

- `Dockerfile` - Container definition with multi-arch support
- `codebox.sh` - Main script for building and running the container
- `entrypoint.sh` - Container entrypoint (server mode, Docker-in-Docker, secrets for the helper commands)
- `codebox-context` - Writes the [agent environment context](#agent-environment-context) at container start
- `codebox-send` - Send a prompt to an exposed instance ([agent-to-agent prompts](#agent-to-agent-prompts---expose))
- `codebox-put`, `codebox-get`, `codebox-ls` - Share files through the exchange ([sharing files](#sharing-files-between-instances))
- `exchange.py` - The exchange service
- `tools-installer.py` - Installs tools into the [shared tools](#shared-tools) store (run by `codebox tools`)
- `tools-service.py` - The tools service, which installs catalog tools on behalf of agents ([details](#agents-installing-tools))
- `codebox-tools` - Agent-side client of the tools service (`codebox-tools install NAME[@VERSION]`)
- `tools/recipes/` - Built-in tool recipes and the recipe format ([README](tools/recipes/README.md))
- `wl-paste` - Clipboard helper installed into the image at `~/.local/bin/wl-paste`
- `dotfiles/` - Shell configuration copied into the image (`docker.bashrc`)
- `config.opencode.example/` - Example OpenCode config directory ([details](#opencode-config-directory))
- `.env.example` - Environment template
- `.env` - Your config (git-ignored, create from .env.example)
- `README.md` - This file


## Security

- Runs as non-root user (UID/GID matches your host user), with all capabilities dropped and `no-new-privileges`
  (except with `ENABLE_DOCKER=true`, where Sysbox maps the container's root to an unprivileged host user)
- Optional [Sysbox runtime](#sysbox-runtime-and-docker-inside-codebox) for a private Docker daemon isolated from the host
- `.env` file excluded from git
- Workspace files and folders can be [hidden from the container](#hiding-workspace-paths)
- Files are shared between instances only through an [audited exchange](#sharing-files-between-instances) that agents cannot bypass
- The [shared tools](#shared-tools) store is read-only for agents; only `codebox tools` on the host and the audited
  [tools service](#agents-installing-tools), which installs checksummed catalog recipes only, write to it
- No host Docker socket and no published ports (except `127.0.0.1:1455` with `--oauth`)
- **Secrets are visible inside the container:** every variable in `.env` (API keys, `OPENCODE_SERVER_PASSWORD`)
  is passed to the container as an environment variable, and the mounted tool directories hold auth tokens. The
  agent and anything it runs can read them; keep `.env` to the credentials the container actually needs

## Resources

- [OpenCode Documentation](https://opencode.ai/docs)
- [OpenCode GitHub](https://github.com/anomalyco/opencode)
- [OpenCode Releases](https://github.com/anomalyco/opencode/releases)

## License

CodeBox and OpenCode are licensed under MIT
