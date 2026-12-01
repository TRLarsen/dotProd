#!/bin/bash
# Switches this repo's own `origin` from HTTPS to SSH once SSH to GitHub works.
#
# The README bootstrap clones over HTTPS on purpose: a brand-new machine has
# no SSH key yet (it lives in Bitwarden, which this same apply installs), and
# a public repo clones over HTTPS without logging in. Pushing over HTTPS would
# need a separate token, though, so once a key is usable (Bitwarden's SSH
# agent enabled, or a key file in ~/.ssh) a later apply moves origin to SSH.
#
# Runs on every apply (run_after_, not run_onchange_, because what changes is
# the machine's SSH setup, not this file). It's a no-op unless origin is still
# a github.com HTTPS URL, and it changes the URL only after a real
# `git ls-remote` over SSH succeeds, so it never leaves the repo unreachable.
set -euo pipefail

src="${CHEZMOI_SOURCE_DIR:-$HOME/.local/share/chezmoi}"
url="$(git -C "$src" remote get-url origin 2>/dev/null)" || exit 0

re='^https://github\.com/([^/]+)/([^/]+)$'
[[ $url =~ $re ]] || exit 0
ssh_url="git@github.com:${BASH_REMATCH[1]}/${BASH_REMATCH[2]%.git}.git"

# Stay silent until a key exists at all: machines that never use SSH (e.g. a
# shared "minimal" box) shouldn't get a note on every apply. `timeout` because
# a locked Bitwarden vault can hold the agent's answer until it's unlocked.
command -v ssh &>/dev/null || exit 0
if ! timeout 10 ssh-add -l &>/dev/null && ! compgen -G "$HOME/.ssh/id_*.pub" >/dev/null; then
    exit 0
fi

# A fresh machine doesn't know GitHub's host key yet, and BatchMode can't ask.
# Trust the keys GitHub publishes at api.github.com/meta (authenticated by
# TLS) rather than whatever the first connection presents (accept-new).
if ! ssh-keygen -F github.com &>/dev/null; then
    keys="$(curl -fsS --max-time 10 https://api.github.com/meta 2>/dev/null |
        grep -oE '"(ssh-ed25519|ecdsa-sha2-nistp256|ssh-rsa) [A-Za-z0-9+/=]+"' |
        tr -d '"' | sed 's/^/github.com /')" || true
    if [[ -z "$keys" ]]; then
        echo "ℹ️  Repo remote left on HTTPS: couldn't fetch GitHub's SSH host keys; will retry next apply."
        exit 0
    fi
    mkdir -p "$HOME/.ssh"
    chmod 700 "$HOME/.ssh"
    printf '%s\n' "$keys" >>"$HOME/.ssh/known_hosts"
fi

# Reading is enough to prove the key works: GitHub rejects any key that isn't
# registered to an account, even for a public repo.
if GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=10" \
    timeout 30 git ls-remote "$ssh_url" HEAD &>/dev/null; then
    git -C "$src" remote set-url origin "$ssh_url"
    echo "🔑 Switched $src's origin to SSH: $ssh_url"
else
    echo "ℹ️  Repo remote left on HTTPS: an SSH key is present, but SSH to GitHub doesn't work yet"
    echo "    (key not added to GitHub, or Bitwarden locked?). Will retry next apply."
fi
