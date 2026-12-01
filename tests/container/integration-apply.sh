#!/bin/bash
# Runs as the non-root user 'tester' INSIDE the integration container (see
# tests/integration.sh), after integration-setup.sh has placed the checkout
# at ~/.local/share/chezmoi.
#
# 1. Bootstraps chezmoi exactly like README.md's one-liner (pinned version,
#    and no repo argument since the source dir is already populated), with
#    the init prompts answered non-interactively.
# 2. Checks the result: tools installed, a second apply is clean, and an
#    interactive zsh starts without writing anything to stderr.
# 3. Checks the machine-local ~/.zshrc.local hook: sourced last (so it can
#    override the shared .zshrc), and never touched or adopted by chezmoi.
set -euo pipefail
profile="${1:?usage: integration-apply.sh <profile>}"
: "${CHEZMOI_VERSION:?}"
cd "$HOME"

step() { printf '\n\033[1;34m--- %s\033[0m\n' "$*"; }
fail() {
    printf '\033[1;31mFAIL:\033[0m %s\n' "$*" >&2
    exit 1
}

if [[ "$profile" == minimal ]]; then
    step "Confirming this user has no sudo"
    if sudo -n true 2>/dev/null; then
        fail "the minimal-profile test user can sudo; the test would not prove minimal is sudoless"
    fi
    echo "ok: no sudo"
fi
[[ -n "${GITHUB_TOKEN:-}" ]] || echo "note: GITHUB_TOKEN is unset; mise may hit GitHub API rate limits"

# chezmoi's --prompt* flags are keyed by the prompt *text* (not the data
# key), so take the texts from the template itself.
src="$HOME/.local/share/chezmoi"
prompt_text() { sed -nE "s/.*$1 \. \"$2\" \"([^\"]+)\".*/\1/p" "$src/.chezmoi.toml.tmpl"; }
laptop_prompt="$(prompt_text promptBoolOnce laptop)"
profile_prompt="$(prompt_text promptChoiceOnce profile)"
[[ -n "$laptop_prompt" && -n "$profile_prompt" ]] || fail "could not find the init prompts in .chezmoi.toml.tmpl"

step "chezmoi init --apply (profile=$profile, laptop=false)"
# Same as README.md: sh -c "$(curl -fsLS get.chezmoi.io)" -- -b "$HOME/.local/bin" init --apply <repo>
# PATH is left as-is (no ~/.local/bin), like a fresh login on a new machine.
# Output is kept (pipefail keeps the apply's exit status) for the
# first-apply-upgrade check below.
sh -c "$(curl -fsLS get.chezmoi.io)" -- -b "$HOME/.local/bin" -t "v$CHEZMOI_VERSION" \
    init --apply --no-tty \
    --promptBool "$laptop_prompt=false" --promptChoice "$profile_prompt=$profile" 2>&1 |
    tee "$HOME/first-apply.log"

step "First apply upgraded system packages before installing any (run_once_before_00)"
line_of() { grep -nF -m1 "$1" "$HOME/first-apply.log" | cut -d: -f1; }
if [[ "$profile" == minimal ]]; then
    [[ -n "$(line_of 'Skipping first-apply system upgrade: profile "minimal" has no sudo.')" ]] ||
        fail "first apply did not report skipping the system upgrade on minimal"
    echo "ok: skipped (no sudo)"
else
    upgraded="$(line_of 'First apply: upgrading system packages before installing anything')"
    installing="$(line_of 'Processing system-level dependencies')"
    [[ -n "$upgraded" ]] || fail "first apply did not run the system upgrade"
    [[ -n "$installing" && "$upgraded" -lt "$installing" ]] ||
        fail "the system upgrade (log line $upgraded) did not run before the system_tools tier (line ${installing:-none})"
    echo "ok: upgrade at log line $upgraded, system_tools tier at line $installing"
fi

chezmoi="$HOME/.local/bin/chezmoi"
# Profile discovery on a real user (the hint is first-init only, so the
# detection run below uses a scratch --config with nothing stored; a second run
# against the stored answers must stay quiet): no sudo for minimal, an admin-group
# sudoer for headless/standard, and no display in the container (standard
# gets one in the environment for this step only). Re-runs the real `chezmoi
# init` with --promptDefaults (take every detected default), on a pty so the
# explanation is printed, reading and writing a scratch config so the real one
# is left alone.
display=()
[[ "$profile" == standard ]] && display=(WAYLAND_DISPLAY=wayland-ci)
step "Profile discovery: a fresh init on this machine suggests \"$profile\""
script -qec "env ${display[*]} '$chezmoi' init --promptDefaults --config '$HOME/detected.toml'" \
    /dev/null </dev/null >"$HOME/detect.out" 2>&1 || fail "detection init failed: $(cat "$HOME/detect.out")"
sed 's/^/  | /' "$HOME/detect.out"
grep -q "suggesting \"$profile\"" "$HOME/detect.out" || fail "init did not explain a \"$profile\" suggestion"
grep -Eq "^[[:space:]]*profile[[:space:]]*=[[:space:]]*\"$profile\"[[:space:]]*$" "$HOME/detected.toml" ||
    fail "init --promptDefaults chose a different profile: $(cat "$HOME/detected.toml")"

step "Re-running init against a stored profile keeps it and prints no hint"
script -qec "env ${display[*]} '$chezmoi' init --promptDefaults --config '$HOME/detected.toml'" \
    /dev/null </dev/null >"$HOME/detect2.out" 2>&1 || fail "second init failed: $(cat "$HOME/detect2.out")"
! grep -q "Install profile detection" "$HOME/detect2.out" || fail "init repeated the detection hint on an existing machine"
grep -Eq "^[[:space:]]*profile[[:space:]]*=[[:space:]]*\"$profile\"" "$HOME/detected.toml" || fail "second init changed the stored profile"

step "Machine-local config written by init"
"$chezmoi" cat-config
"$chezmoi" data --format json | grep -Eq "\"profile\": \"$profile\"" ||
    fail "chezmoi data does not report profile=$profile"

step "Every mise tool for this profile is installed"
missing="$("$HOME/.local/bin/mise" ls --missing --global 2>&1)" || fail "mise ls failed: $missing"
[[ -z "$missing" ]] || fail "mise reports missing tools: $missing"
"$HOME/.local/bin/mise" ls --global

step "Login shell is zsh (sudo profiles only; .scripts/daemons/zsh.sh)"
login_shell="$(getent passwd "$(id -un)" | cut -d: -f7)"
if [[ "$profile" == minimal ]]; then
    echo "skipped: no sudo, login shell left as $login_shell"
else
    [[ "${login_shell##*/}" == zsh ]] || fail "login shell is $login_shell, expected zsh"
    echo "ok: $login_shell"
fi

step "A second chezmoi apply succeeds and leaves nothing to change"
"$chezmoi" apply --no-tty
"$chezmoi" verify --exclude=scripts || fail "chezmoi verify: target state differs after a second apply"

step "With no SSH key, an HTTPS origin is left alone, silently (run_after_80)"
# The checkout was copied in without .git, so give it the HTTPS origin the
# README bootstrap would have cloned from. The container has no SSH key, so
# the script must exit before touching the network or ~/.ssh.
git -C "$src" rev-parse --git-dir &>/dev/null || git -C "$src" init -q
https_url="https://github.com/trlarsen/dotProd.git"
git -C "$src" remote remove origin 2>/dev/null || true
git -C "$src" remote add origin "$https_url"
remote_out="$(CHEZMOI_SOURCE_DIR="$src" bash "$src/run_after_80_source_remote_ssh.sh" 2>&1)" ||
    fail "run_after_80_source_remote_ssh.sh exited non-zero: $remote_out"
[[ -z "$remote_out" ]] || fail "run_after_80_source_remote_ssh.sh printed output with no SSH key: $remote_out"
[[ "$(git -C "$src" remote get-url origin)" == "$https_url" ]] || fail "origin changed with no SSH key"
[[ ! -e "$HOME/.ssh/known_hosts" ]] || fail "run_after_80_source_remote_ssh.sh wrote ~/.ssh/known_hosts with no SSH key"
echo "ok: origin left on HTTPS"

# The interactive-shell check. zsh runs on a pseudo-terminal (via
# `script`), like a real login, so ZLE is enabled -- without one, every
# plugin that touches ZLE errors out. Its stderr alone goes to a file.
# ZELLIJ is set so the generated zellij auto-start in .zshrc doesn't try to
# launch a multiplexer here. The first start may legitimately print one-time
# setup noise (sheldon cloning its plugins on first use), so it only has to
# succeed; the second start is the steady state every later shell sees and
# must write nothing to stderr.
# $1 = stderr file, $2 = command for zsh -c (default: exit; must not
# contain single quotes).
zsh_start() {
    script -qec "env ZELLIJ=0 TERM=xterm-256color zsh -i -c '${2:-exit}' 2>'$1'" /dev/null </dev/null
}
step "Interactive zsh, first start (one-time setup output allowed)"
zsh_start "$HOME/zsh-first.err" || fail "first interactive zsh exited non-zero: $(cat "$HOME/zsh-first.err")"
sed 's/^/  stderr: /' "$HOME/zsh-first.err"

# No ~/.zshrc.local exists yet, so this also proves its absence is silent.
step "Interactive zsh, second start (must print nothing to stderr)"
zsh_start "$HOME/zsh.err" || fail "interactive zsh exited non-zero: $(cat "$HOME/zsh.err")"
if [[ -s "$HOME/zsh.err" ]]; then
    echo "interactive zsh wrote to stderr:" >&2
    sed 's/^/  | /' "$HOME/zsh.err" >&2
    fail "interactive zsh startup is not clean on profile=$profile"
fi
echo "ok: interactive zsh startup is clean"

step "Machine-local ~/.zshrc.local is sourced last and left alone by chezmoi"
# Overrides EDITOR (set mid-file) and the gitclean alias (defined at the very
# end of the shared .zshrc), so the values seen in the shell prove the local
# file ran after both, i.e. that the hook wasn't moved above the last settings.
cat >"$HOME/.zshrc.local" <<'EOF'
export EDITOR=dotprod-local-editor
alias gitclean='echo dotprod-local-gitclean'
dotprod_local_marker=sourced
EOF
local_orig="$(<"$HOME/.zshrc.local")"
# shellcheck disable=SC2016 # Expanded by the inner zsh, not here.
zsh_start "$HOME/zsh-local.err" 'print -r -- "$dotprod_local_marker:$EDITOR:$aliases[gitclean]" >"$HOME/zsh-local.out"' ||
    fail "interactive zsh exited non-zero with ~/.zshrc.local present: $(cat "$HOME/zsh-local.err")"
if [[ -s "$HOME/zsh-local.err" ]]; then
    sed 's/^/  | /' "$HOME/zsh-local.err" >&2
    fail "interactive zsh wrote to stderr with ~/.zshrc.local present"
fi
got="$(cat "$HOME/zsh-local.out")"
want="sourced:dotprod-local-editor:echo dotprod-local-gitclean"
[[ "$got" == "$want" ]] ||
    fail "expected ~/.zshrc.local to be sourced after the shared .zshrc (marker:EDITOR:gitclean = '$want', got '$got')"
echo "ok: sourced, and it overrides both an early and the last setting of the shared .zshrc"

"$chezmoi" apply --no-tty
# (No cmp/diff: Fedora's baseline has no diffutils.)
[[ -f "$HOME/.zshrc.local" && "$(<"$HOME/.zshrc.local")" == "$local_orig" ]] ||
    fail "chezmoi apply modified or removed ~/.zshrc.local"
if "$chezmoi" managed | grep -qxF .zshrc.local; then fail "chezmoi manages ~/.zshrc.local"; fi
# .chezmoiignore lists it, so even an explicit `chezmoi add` must not pull
# it into the (shared) source state.
"$chezmoi" add --no-tty "$HOME/.zshrc.local" 2>&1 | sed 's/^/  chezmoi add: /'
if find "$src" -name '*zshrc.local*' | grep -q .; then
    fail "chezmoi add copied ~/.zshrc.local into the source state: $(find "$src" -name '*zshrc.local*')"
fi
echo "ok: chezmoi apply left it unchanged, and it is neither managed nor addable"

# dotprod-update (what `czup` runs) is only exercised as a dry run: a real
# one would upgrade the distro and every tool to whatever upstream shipped
# today, which is neither fast nor deterministic. The dry run still does all
# the presence checks for real, so it shows which steps this machine plans.
# A logging `sudo` shim goes first on PATH: nothing in a dry run (on any
# profile) may call sudo, and a no-sudo profile must not even plan to.
step "dotprod-update --dry-run plans the right steps and never calls sudo"
update="$HOME/.local/bin/dotprod-update"
"$update" --help >/dev/null || fail "dotprod-update --help exited non-zero"
rc=0
"$update" --no-such-flag &>/dev/null || rc=$?
[[ $rc -eq 2 ]] || fail "dotprod-update with an unknown flag exited $rc, expected 2"
mkdir -p "$HOME/sudo-shim"
cat >"$HOME/sudo-shim/sudo" <<EOF
#!/bin/sh
echo "sudo \$*" >>"$HOME/sudo-calls"
exit 1
EOF
chmod +x "$HOME/sudo-shim/sudo"
plan="$(PATH="$HOME/sudo-shim:$PATH" "$update" --dry-run 2>&1)" || fail "dotprod-update --dry-run failed: $plan"
echo "$plan"
[[ ! -e "$HOME/sudo-calls" ]] || fail "dotprod-update --dry-run called sudo: $(cat "$HOME/sudo-calls")"
expect() { grep -qE "$1" <<<"$plan" || fail "dotprod-update --dry-run: expected a line matching /$1/"; }
reject() { ! grep -qE "$1" <<<"$plan" || fail "dotprod-update --dry-run: unexpected line matching /$1/"; }
reject '^  FAILED'
expect "^  \+ $HOME/\.local/bin/chezmoi upgrade$"
expect "^  \+ $HOME/\.local/bin/mise self-update --yes$"
expect "^  \+ $HOME/\.local/bin/mise upgrade$"
expect '^  \+ /.*/sheldon lock --update$'
if [[ "$profile" == minimal ]]; then
    reject '^  \+ sudo '
    expect 'Skipping: profile "minimal" has no sudo$'
    expect 'Skipping: rustup is not installed$'
else
    expect '^  \+ sudo (dnf upgrade --refresh -y|env DEBIAN_FRONTEND=noninteractive apt-get upgrade -y -o .*--force-confold)$'
    expect "^  \+ $HOME/\.cargo/bin/rustup update$"
fi
echo "ok: dotprod-update dry run"
