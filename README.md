# dotProd

The dot product of two excellent config management solutions (`chezmoi` and
`mise`), plus a little extra scripting secret sauce; dotProd takes new Linux
machines from blank slates to Prod-ready.

> [!NOTE]
>
> Large Language Models (Gemini and Claude) have been used extensively
> throughout this project (including to write the below README). I have read
> through all scripts/code, made edits where appropriate, and designed and
> guided the system from a high level. I actively use this system.

# Declarative Dotfiles

A fully modular, idempotent, and OS-aware system bootstrapping engine.

This repository manages system configuration and environment bootstrapping using
[Chezmoi](https://www.chezmoi.io/) and [Mise](https://mise.jdx.dev/). Rather
than relying on a brittle, monolithic bash script, this setup uses a
**Data-Driven Dispatcher** architecture. State is declared strictly in a TOML
file, and execution is handled by isolated, universally portable template
scripts.

## 🏗️ Architecture

The system is separated into four distinct install domains (to prevent
permissions conflicts, `$PATH` collisions, and cross-platform breakages),
plus one opt-in personalization layer applied after everything else installs.

1. **System Layer (`[system_tools]`):** \* Handled by the native OS package
   manager (APT, DNF, Pacman).
   - Requires `sudo`. Used strictly for kernel-level daemons (Tailscale),
     foundational packages (`curl`, `git`), and system-wide configurations.
2. **Toolchain Layer (`[toolchains]`):** \* Handled by custom isolated scripts
   (e.g., `rustup`).
   - Bootstraps foundational compilers and runtimes into user-space _before_ CLI
     applications are built.
3. **User-Space Layer (`[user_tools]`):** \* Handled concurrently by `mise`.
   - Deploys CLI utilities (Zellij, Helix, Ripgrep) directly to
     `~/.local/share/mise/` without requiring root access, ensuring total
     environment isolation.
4. **Desktop/GUI Layer (`[gui_apps]`):** \* Handled primarily via Flatpak to
   prevent "Double Icon Syndrome" and OS-level package conflicts, with fallbacks
   for custom install scripts (e.g., Ghostty's official installer) and an
   explicit opt-in to native (`apt`/`dnf`/`pacman`) installs via `{ native = true }`
   for packages unavailable as a Flatpak.
5. **Personal Layer (`[personal]`):** \* Opt-in, per-machine settings,
   namespaced per app (e.g. `[personal.zen]` for preferences/extensions).
   - Applied by a single generic `run_after_20_configure_personal.sh.tmpl`
     dispatcher that reruns on every apply. Each app opts in with
     `active = true`; the dispatcher checks that flag itself and only runs
     `.scripts/personal/<app>/configure.sh.tmpl` for apps where it's true,
     so a script can't accidentally run just because it forgot to check.
     Each per-app script additionally gates on the target app actually
     being installed, so these settings are a safe no-op on machines that
     don't have that app.

## 🎚️ Install Profiles

Every machine also picks an install **profile** at `chezmoi init` time:
`standard` (owned desktop, full GUI, no constraints), `headless` (owned
server, no display, sudo available, full dev toolchain), or `minimal`
(resource-constrained and/or shared with others — must work with **no
sudo**). A `[profiles]` capability table in `.chezmoidata.toml` declares what
each profile can do (`sudo`, `gui`), and the System/GUI layers above check it
generically — adding a fourth profile later is a pure data change, no
dispatcher edits. Individual tool entries in any layer can further restrict
themselves to a subset of profiles with a `profiles = [...]` key; omitting it
means "available everywhere the layer's capability allows," so adding a
standard tool stays a one-line change.

`chezmoi init` **discovers, then asks**: it checks whether you can use `sudo`
(`sudo` on `PATH` and you are root or in a `sudo`/`wheel`/`admin` group) and
whether a desktop is present (`$WAYLAND_DISPLAY`/`$DISPLAY`, or an installed
session under `/usr/share/{wayland-,x}sessions`), prints what it found, and
offers the matching profile as the default (no sudo → `minimal`, sudo but no
desktop → `headless`, otherwise `standard`; root without `sudo` on `PATH` is
suggested `minimal`, because the scripts call a literal `sudo`). The explanation
is printed on the first init only. You always confirm or override;
nothing is decided silently. The answer is stored once in
`~/.config/chezmoi/chezmoi.toml`. To re-pick it on an existing machine, run
`chezmoi init --prompt` from the cloned source (add `--promptDefaults` to take
the detected default without being asked; the explanation is not repeated), then `chezmoi apply`.

## ⚙️ The Execution Pipeline

Chezmoi executes the bootstrapping pipeline in a strict numerical sequence,
guaranteeing dependencies are available exactly when needed. The scripts below
are all prefixed by `run_[once_before/onchange_before/after]` and suffixed by `.sh[.tmpl]`.

- **`00_upgrade_system`**: On a machine's first apply only (and only on
  profiles with sudo), upgrades every installed system package before
  anything is installed. Installing onto an out-of-date image otherwise
  upgrades packages piecemeal, which can leave related packages mismatched
  and broken. Machines that are already set up skip it; `czup` keeps those
  current.
- **`01_install_system_tools`**: Dynamically detects the host OS, updates native
  package lists, and provisions root-level dependencies.
- **`02_install_user_tools`**: Installs compiler toolchains, bootstraps `mise`,
  and provisions all user-space CLI tools concurrently. Before install, this
  script runs a pre-flight collision detection scan. If legacy binaries (e.g.,
  an `apt` installed version of a tool `mise` is trying to manage) are found in
  the `$PATH`, the pipeline halts to prevent environment corruption.
  The same check is available on demand as `dotprod-check` (see
  [Collision checks](#collision-checks)).
- **`03_install_gui_apps`**: Detects if a display server (Wayland/X11) is
  active. If true, configures Flathub and provisions desktop applications
  (via Flatpak, a custom script, or natively via the OS package manager for
  `{ native = true }` entries). Before installing anything it aborts if an
  app is already installed another way (Snap, native package, alternate
  Flatpak ID), instead of installing a second copy.
- **`20_configure_personal`**: (Run-After Phase) Generic dispatcher for the
  `[personal]` layer — discovers and runs every
  `.scripts/personal/<app>/configure.sh.tmpl` on disk (e.g. Zen's local
  prefs + enterprise-policy extensions), each gated on its target app
  actually being installed. Reruns every apply, unlike the `run_onchange_`
  install scripts above.
- **`80_source_remote_ssh`**: (Run-After Phase) The bootstrap clones this
  repo over HTTPS, since a fresh machine has no SSH key yet. Once one works
  (e.g. after enabling Bitwarden's SSH agent and adding the key to GitHub),
  the next apply switches the repo's `origin` to SSH so you can push. It
  checks the connection with `git ls-remote` first and changes nothing if
  that fails.
- **`90_integrations`**: (Run-After Phase) Executes glue logic, such as
  symlinking system-installed debuggers (LLDB) into the user paths expected by
  terminal editors. This script is currently not standardized and must be
  completely custom.

### Collision checks

Both install tiers refuse to install on top of software that came from
somewhere else, and `~/.local/bin/dotprod-check` runs the same checks on
demand, installing nothing:

```sh
chezmoi apply ~/.local/bin/dotprod-check   # deploy just the checker (runs no installer)
dotprod-check                              # report; exit 1 on collisions
dotprod-check --fix                        # interactive: asks y/N before every removal
```

It checks `[user_tools]` binaries found on `$PATH` outside mise, and
`[gui_apps]` entries already present as a Snap, a native package/binary, or an
alternate Flatpak ID. Every finding prints the exact removal command
(`dnf remove` / `apt-get remove` / `pacman -R` for the owning package,
`snap remove`, `flatpak uninstall`). Nothing is ever removed automatically;
`--fix` needs a terminal, confirms each command, and is never run by chezmoi.
Per-app names that differ between install methods can be overridden in
`[gui_apps]` (`snap`, `bins`, `other_flatpaks`; see the comments there).
`native = true` entries are probed for a Snap of the same name by default but
not for a Flatpak of the same app (no ID can be derived from the key); set
`other_flatpaks` on the entry to opt in.

## 🛠️ Configuration (`.chezmoidata.toml`)

The entire state of the machine is driven by
`~/.local/share/chezmoi/.chezmoidata.toml`. **You should rarely need to edit the
bash templates.** To modify the system, simply update the TOML data:

```toml
[system_tools]
tailscale = "latest"
docker = "latest"

[toolchains]
rust = "stable"

[user_tools]
"cargo:zellij" = "zellij"
helix = "hx"
gh = "gh"

[gui_apps]
zen = "app.zen_browser.zen"  # flatpak app ID, installed via Flathub
ghostty = "custom_script"  # value unused; installed via .scripts/gui/ghostty.sh.tmpl
```

## 🚀 How to Extend the System

### 1. Adding a Standard Package

If a tool just needs a standard `apt install` or a `mise` binary pull, simply
add it to the appropriate section in `.chezmoidata.toml`. The dispatcher will
handle it automatically, and it's available on every install profile by
default — add a `profiles = [...]` key only if it should be restricted (see
[Install Profiles](#-install-profiles)).

### 2. Adding a Complex Package

If a system tool or GUI app requires a custom PPA, a custom `curl | sh`
execution, or pre-installation cleanup:

1. Add the tool to `.chezmoidata.toml`.
2. Create an isolated bash script matching the tool's exact name in the hidden
   `.scripts` directory:
   - **System Tools:** `~/.local/share/chezmoi/.scripts/daemons/<tool_name>.sh`
   - **Toolchains:** `~/.local/share/chezmoi/.scripts/toolchains/<tool_name>.sh`
   - **GUI Apps:** `~/.local/share/chezmoi/.scripts/gui/<tool_name>.sh.tmpl`
     (always a template, so it can branch on the OS)

The dispatcher will automatically detect the script, execute it, and pass the
TOML value to it as `$1`.

### 3. Adding a Personal, App-Linked Setting

Opt-in per-machine customizations (e.g. Zen prefs) live under
`[personal.<app>]` in `.chezmoidata.toml`, gated by an `active = true` key,
and are applied by their own script at
`~/.local/share/chezmoi/.scripts/personal/<app>/configure.sh.tmpl`. Unlike
the tiers above, there's a single generic `run_after_20_configure_personal.sh.tmpl`
dispatcher — it loops over every `[personal.<app>]` table, and for each one
where `active` is `true` it runs that app's `configure.sh.tmpl`, so adding a
new app needs no changes to the dispatcher itself. The `active` check lives
in the dispatcher, not the script, so setting it to `false` reliably turns
an app's customization off. A table can also set `profiles = [...]` (see
[Install Profiles](#-install-profiles)) to restrict itself to a subset of
install profiles — useful for settings tied to a GUI app. Each script reads
its own settings straight out of `.personal.<app>` and must still gate on
the target app actually being installed before doing anything else. See
`.scripts/personal/zen/configure.sh.tmpl` for the reference implementation.

### 4. Changing or Adding a Theme

Ghostty, Helix, Zellij, and bat share one theme, chosen by a single
variable:

```toml
[theme]
active = "tokyo-night"

[themes.tokyo-night.dark]
ghostty = "TokyoNight Night"
helix = "tokyonight"
zellij = "tokyo-night-dark"
bat = "tokyonight_night"

[themes.tokyo-night.light]
ghostty = "TokyoNight Day"
helix = "tokyonight_day"
zellij = "tokyo-night-light"
bat = "tokyonight_day"
```

Change `active` to retheme all four; add a `[themes.<key>.dark/light]` pair
to offer a new theme. Each tool's name is spelled out because the tools name
the same theme differently (and look-alike names aren't always the same
palette). A missing entry fails `chezmoi apply` loudly instead of silently
falling back to a tool's default. Ghostty, Zellij, and bat switch between
the `light` and `dark` names automatically; Helix (25.07.1) always uses
`dark`, and so do fzf-tab's bat previews (bat can't detect light/dark when
its output is piped).

bat only has a few themes built in (`bat --list-themes`). For any other,
add a `[bat_themes.<name>]` entry with a pinned `url` and its `sha256`;
chezmoi downloads it to `~/.config/bat/themes/<name>.tmTheme` and rebuilds
bat's theme cache. `<name>` is the name to use in `[themes]`. An optional
`[bat_themes.<name>.patch]` table fixes colors in the downloaded file
(global settings like the line-number color, plus extra scope rules); the
Tokyo Night entries use it to repair their Markdown colors, which upstream
writes for VS Code's scope names rather than bat's.

Set the theme here rather than in each tool's own settings. Only the theme
lines of Zellij's `config.kdl` are managed (via a `modify_` template); the
rest of the file is Zellij's, so its settings screen (`Ctrl o`, `c`) works
for everything else. A theme picked there is reverted by the next
`chezmoi apply`.

### 5. Machine-Local Shell Settings (`~/.zshrc.local`)

For shell tweaks that belong to one machine only and shouldn't be committed
(a work proxy, an extra `PATH` entry, a host-specific alias), create
`~/.zshrc.local`. The shared `~/.zshrc` sources it as its very last step,
only if it exists, so anything in it overrides the shared settings.
chezmoi never manages it: there's no source file for it, and
`.chezmoiignore` lists it, so `chezmoi apply` never touches it and an
accidental `chezmoi add ~/.zshrc.local` is a no-op rather than pushing it
to every machine.

```zsh
# ~/.zshrc.local -- this machine only
export HTTPS_PROXY=http://proxy.example.internal:3128
alias vpn='sudo openconnect vpn.example.internal'
```

Because it runs last, it's too late for settings the shared `.zshrc` reads
while starting up (e.g. `ZELLIJ_AUTO_ATTACH`/`ZELLIJ_AUTO_EXIT`, which
Zellij's auto-start reads before the tool inits finish). Put those in
`~/.zshenv`, which zsh reads before `~/.zshrc` and which this repo doesn't
manage either.

How this differs from the [personal layer](#3-adding-a-personal-app-linked-setting):
`[personal]` is declarative and tracked in git, so a setting is declared once
and every machine it applies to picks it up (scoped with `requires` /
`profiles` where it shouldn't apply everywhere). `~/.zshrc.local` is the
escape hatch for untracked, ad-hoc tweaks on one machine. If you find the
same lines in several machines' `~/.zshrc.local`, they belong in the repo
instead.

## 💻 Installation

To bootstrap a new machine from this repository:

```bash
sh -c "$(curl -fsLS get.chezmoi.io)" -- -b "$HOME/.local/bin" init --apply trlarsen/dotProd
```

**Log out and back in after the first apply.** It changes your login shell
to zsh (on profiles with sudo) and, on a fresh desktop, installs Flatpak.
Both take effect only for sessions started afterwards. Until then, new
terminals still open bash and the Flatpak apps don't appear in the app
launcher, even though everything is installed.

To answer the two `chezmoi init` questions non-interactively (e.g. in a
provisioning script), pass them as flags. Note chezmoi keys these by the
prompt **text**, not the data key:

```bash
sh -c "$(curl -fsLS get.chezmoi.io)" -- -b "$HOME/.local/bin" init --apply \
  --promptBool "Is this a laptop=false" \
  --promptChoice "Which install profile is this machine (standard/headless/minimal)=minimal" \
  trlarsen/dotProd
```

## 🔄 Updating

`czup` (a zsh function) upgrades everything on the machine, then reloads the
shell. It runs `~/.local/bin/dotprod-update`, which is rendered for the
machine's distro and install profile: system packages (`dnf`/`apt-get`/
`pacman`) and system-wide Flatpaks only on profiles with `sudo`, then
per-user Flatpaks, chezmoi itself, the rust toolchain, mise and every mise
tool, and sheldon's plugins. Steps whose tool isn't installed are skipped;
a failed step doesn't stop the others, and the summary at the end lists
each step's result (exit status 1 if any failed).

```bash
czup                         # upgrade everything, then reload the shell
dotprod-update --dry-run     # print what would run, change nothing
dotprod-update --no-system   # skip the sudo steps
```

(`czup` doesn't pull new commits of this repo; `chezmoi update` does that,
or `czap` after a `git pull` in the source directory.)

## 🧪 Testing / CI

Every pull request runs the test suite in `tests/` via GitHub Actions
(`.github/workflows/ci.yml`); branch protection requires the single
**`ci-gate`** check, which passes only if all of these pass:

| Job                                          | What it checks                                                                                                                                                                                                                                              |
| -------------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `lint`                                       | shellcheck + `shfmt -i 4` on plain shell scripts, `zsh -n` on `.zshrc`, TOML syntax                                                                                                                                                                         |
| `invariants`                                 | `.chezmoidata.toml` rules the dispatchers rely on (valid profile names, per-distro coverage, installer scripts present, no `[user_tools]`/`[system_tools]` collisions, ...), and that repo-only files are never deployed                                    |
| `render (<distro>)`                          | every template rendered on fedora/ubuntu/debian for every profile × laptop answer; the rendered shell passes `bash -n` + shellcheck and matches what the data says each tier should do; every native package it would install exists in that distro's repos |
| `integration (<distro>, minimal)`            | a real `chezmoi init --apply` as a user **without sudo**, then a clean interactive zsh startup (nothing on stderr), and that a `~/.zshrc.local` is sourced last and never touched or adopted by chezmoi                                                     |     |
| `integration (<distro>, headless\|standard)` | the same real apply, with passwordless sudo (no display, so the GUI tier skips itself)                                                                                                                                                                      |

The integration jobs download the latest release of every tool, so an
upstream release can occasionally break them (and so every PR) with no
change here. That is the accepted price of catching upstream drift and
breaking changes early; the fix is a PR that pins the offending tool in
`.chezmoidata.toml`. The workflow also runs weekly and on demand, so drift
is noticed even when no PR is open.

Run the same checks locally (needs python3 ≥ 3.11, zsh, and podman or
docker; pinned chezmoi/shellcheck/shfmt are downloaded into
`tests/.cache/`, and nothing touches your own `~/.config/chezmoi` or
`$HOME`):

```bash
tests/run.sh lint
tests/run.sh invariants
tests/run.sh render ubuntu               # or: render all
tests/run.sh integration fedora minimal  # set GITHUB_TOKEN to avoid mise rate limits
tests/run.sh all                         # lint, invariants, render, minimal integration (--full adds headless/standard = the whole gate)
```
