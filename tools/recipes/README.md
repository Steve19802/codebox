# Tool recipes

A recipe tells `codebox tools install` how to download, verify and expose one tool in the
[shared tools store](../../README.md#shared-tools). Each recipe is a `<name>.toml` file.

- **Built-in recipes** live in this directory (`blender`, `freecad`).
- **Your recipes** live in `~/.local/share/codebox/tools/recipes/`. A recipe there overrides a built-in one with
  the same name.

Agents cannot change recipes: both directories are mounted read-only. Agents can install recipes themselves with
`codebox-tools install NAME[@VERSION]`, after you approve the command. The tools service then runs the installer
with the recipe as written. Agents cannot give a URL, a checksum or a command, and they cannot remove tools or change
defaults. Only recipes that provide their own checksum for the requested version (`[checksums]`, `checksum_url` or
`github_release`, see [Checksums](#checksums)) can be installed by agents. `--sha256` is only accepted from
`codebox tools install` on the host.

## Proposals

An agent that needs a tool with no recipe can write one and submit it; proposing installs nothing.

```bash
# Inside a codebox instance (the draft lives outside the project, e.g. in /tmp)
codebox-tools propose /tmp/fzf.toml --message "fuzzy finder for the test scripts"
```

The tools service checks the recipe with `tools-installer.py check` (below) and refuses it if it is invalid. A valid
one is stored in `~/.local/share/codebox/tools/service/proposals/<id>/` (the exact recipe, plus who sent it, why,
and the check summary) and audited. Each instance can have at most 20 proposals waiting.

```bash
# On the host
codebox tools proposals                  # waiting proposals
codebox tools show ID                    # the recipe, the summary and its warnings
codebox tools approve ID                 # save it as one of your recipes
codebox tools reject ID
```

Once approved, the agent installs it like any other recipe. Review the download URL, the checksum source and any
`[env]` variables before approving: the summary flags unusual ones (`LD_PRELOAD`, `PATH`-like variables, a checksum
from another host, or a pinned hash for a download that is not from GitHub).

### Checking a recipe

`check` validates a recipe without downloading or installing anything:

```bash
tools-installer.py check fzf.toml [--name NAME] [--json] [--require-recipe-checksum]
```

It is stricter than an install: every field is checked, `url` and `checksum_url` must be `https://`, the templates
must render for `default_version` (which is required), command paths must stay inside the tool (no `..`), and
control characters are refused. `--require-recipe-checksum` (used for proposals) also requires a checksum source
for `default_version`. `--json` prints the summary used for review.

## Size quota and pruning

Set `TOOLS_MAX_SIZE` (such as `50G`) in `.env` to cap the store for agent installs: the service refuses an install
whose download does not fit, and discards a new version that ends up over the quota. Installs from the host are
not limited.

```bash
codebox tools prune --dry-run            # what would be removed
codebox tools prune [--keep N]           # remove it
```

`prune` removes every installed version that is neither a tool's default nor among its `N` newest other versions
(default 0), the Ubuntu packages no remaining version uses, and stale work directories. Only the host can prune.

## Example

```toml
description = "Blender 3D creation suite (portable Linux build)"
notes = "Headless only: `blender -b -P script.py`."
default_version = "5.3.1"
arch = ["x86_64"]
url = "https://download.blender.org/release/Blender{major_minor}/blender-{version}-linux-x64.tar.xz"
format = "tar"
strip_components = 1
checksum_url = "https://download.blender.org/release/Blender{major_minor}/blender-{version}.sha256"
debs = ["libx11-6", "libxext6", "libxrender1", "libxfixes3", "libxi6", "libxkbcommon0", "libsm6", "libgl1"]

[commands]
blender = "blender"

[checksums]
"5.3.1" = "32949925325bb85ee4273ea4c05841aa7abad81c5549c1543409f6824bc182fe"
```

## Fields

| Field | Meaning |
|---|---|
| `name` | Optional; must match the file name |
| `description` | One line, shown by `codebox tools recipes` |
| `notes` | One or two lines for the agent, such as how to run the tool headless. Shown in the agent's environment notes |
| `default_version` | Used when `install` gets no `@VERSION` |
| `arch` | Optional list (`uname -m` values); the install is refused on other machines |
| `url` | Download URL template. Optional for a recipe with only `debs` (see below) |
| `format` | `tar` (any compression), `zip`, `appimage` (unpacked once with `--appimage-extract`, so no FUSE is needed) or `file` (a single executable) |
| `strip_components` | `tar`/`zip`: leading path components to drop |
| `file_name` | `file`: name of the executable in the store (default: the URL's file name) |
| `debs` | Ubuntu packages the tool needs. Only those the codebox image lacks are fetched, from the signed Ubuntu archive, and unpacked without root |
| `[commands]` | Command name → path inside the tool, or an array: path followed by fixed leading arguments (`freecadcmd = ["AppRun", "freecadcmd"]`). Optional: a recipe without commands only installs content (see below) |
| `[env]` | Extra environment variables the command wrappers set |

Placeholders in `url`, `checksum_url`, `github_tag`, `asset` and `file_name`: `{version}`, `{major}`, `{minor}`,
`{patch}`, `{major_minor}`, `{arch}`. Placeholders in `[env]` values: `{prefix}` (the tool's folder), `{store}`,
`{deb:PKG}` (the folder of an unpacked package this tool uses).

## Checksums

A checksum is mandatory for a download; the download is verified while it streams and the install is refused on a mismatch.
Sources, tried in this order:

1. `codebox tools install NAME@VERSION --sha256 HASH`
2. A `[checksums]` table: `"5.3.1" = "<sha256>"`
3. `checksum_url`: a `sha256sum`-style file; the line for the downloaded file name is used
4. `github_release = "owner/repo"` with `github_tag` (default `"{version}"`) and `asset` (default: the URL's file
   name): the `digest` GitHub publishes for the release asset. With `github_release`, `url` is optional

Set `GITHUB_TOKEN` in the host shell to avoid GitHub API rate limits.

A recipe with only `debs` and no download needs no checksum: apt verifies the packages against Ubuntu's signed
archive. Such a recipe cannot have commands (there is nothing for them to point into), and its install is refused
when the image already has all its packages. Its version is a free label, such as the Ubuntu release name.

## How commands are exposed

Each command gets a wrapper in the store's `bin/` (on the agents' `PATH`): `bin/<command>` runs the default
version, `bin/<command>@<version>` a specific one. A wrapper adds the tool's Ubuntu package libraries to
`LD_LIBRARY_PATH`, applies `[env]`, and runs the command. Only that tool and the programs it starts see these
variables.

## Ubuntu packages and fonts

Packages listed in `debs` are unpacked into the store as they are, so some of their links point to system paths
the image does not have (for example fontconfig's rules in `/usr/share/fontconfig`). The installer retargets
those links into the store when the target is in one of the tool's packages.

The image has no fontconfig setup, so the installer writes a font configuration for every tool with commands and
its wrappers set `FONTCONFIG_FILE` (and `FONTCONFIG_PATH` when one of the tool's packages brings fontconfig's
rules). When the packages bring fontconfig and fonts (for example `fontconfig`, `fonts-liberation`,
`fonts-dejavu-core` for a browser), `sans-serif`, `serif` and names such as `Arial` resolve to the stored fonts.
A recipe's `[env]` overrides these variables.

Fonts are shared or private depending on where they come from:

- **Shared:** fonts installed by a recipe without commands, from its packages' `usr/share/fonts` and from font
  files (`.ttf`, `.otf`, `.ttc`, `.otc`) in its download. Every tool sees them: the store's `fonts.conf` lists
  them and each tool's configuration includes it. Only the default version of a font recipe counts.
- **Private:** fonts that come with a tool (its packages or its download) stay with that tool.

Built-in font recipes, none installed by default:

| Recipe | Contents |
|---|---|
| `noto-core` | Noto Sans, Serif and Mono for Latin, Greek, Cyrillic and most other scripts (about 45 MB) |
| `noto-cjk` | Noto Sans and Serif CJK for Chinese, Japanese and Korean (about 90 MB) |
| `noto-emoji` | Noto Color Emoji (about 10 MB) |

A font recipe is a few lines:

```toml
description = "Noto Color Emoji font"
default_version = "noble"
debs = ["fonts-noto-color-emoji"]
```

Tools installed before a fix like this was added can be updated without reinstalling: run `codebox tools repair`
on the host.
