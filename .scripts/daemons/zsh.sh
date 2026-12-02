#!/bin/bash
# Installs zsh and makes it the current user's login shell, so new terminals
# (Ghostty included), TTYs and SSH sessions start zsh directly instead of the
# distro's default bash. Runs every time the system_tools tier runs (not just
# when the binary is missing), so every step must be idempotent.
#
# Only reachable on profiles with sudo (the whole tier is skipped otherwise).
# On a no-sudo machine, `chsh -s "$(command -v zsh)"` may still work, if the
# machine's admin allows it.
set -euo pipefail

if ! command -v zsh &>/dev/null; then
    # shellcheck source=/dev/null # the target machine's os-release, not a repo file
    . /etc/os-release
    case $ID in
    ubuntu | debian) sudo apt-get install -y zsh ;;
    fedora) sudo dnf install -y zsh ;;
    arch) sudo pacman -S --noconfirm zsh ;;
    *)
        echo "❌ Unsupported OS for the zsh installer: $ID"
        exit 1
        ;;
    esac
fi

zsh_path="$(command -v zsh)"
user="$(id -un)"
current_shell="$(getent passwd "$user" | cut -d: -f7)"

# Any zsh counts (/bin/zsh and /usr/bin/zsh are the same binary on
# merged-/usr distros), so a shell someone already set by hand is left alone.
if [[ "${current_shell##*/}" == zsh ]]; then
    echo "✔ Login shell is already zsh ($current_shell)."
    exit 0
fi

# usermod only edits the local /etc/passwd; an account that comes from a
# directory service (LDAP/SSSD, common on managed machines) has to be changed
# there instead. Warn instead of failing the whole apply over it.
if ! grep -q "^${user}:" /etc/passwd; then
    echo "⚠️  $user isn't in /etc/passwd (directory-managed account?), so the login shell"
    echo "    can't be changed here. Ask your admin to set it to $zsh_path."
    exit 0
fi

# Login managers and chsh reject shells that aren't listed in /etc/shells.
# The distro zsh package normally registers itself, so this is a safety net.
if ! grep -qx "$zsh_path" /etc/shells; then
    echo "$zsh_path" | sudo tee -a /etc/shells >/dev/null
fi

echo "🐚 Changing login shell for $user: $current_shell -> $zsh_path"
sudo usermod -s "$zsh_path" "$user"
# The desktop session exported SHELL at login, and terminals like Ghostty
# launch $SHELL, so they keep starting bash until the next login.
echo "ℹ️  Log out and back in for new terminals to start zsh."
