#!/usr/bin/bash
# Arch Linux setup script (WSL or bare metal)
# Parallels setup_macos.sh

set -e

# Get the absolute path of the directory where the script is located
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Logging: capture full output (stdout + stderr) to a timestamped file while
# still printing to the terminal in real time.
mkdir -p "$SCRIPT_DIR/logs"
LOG_FILE="$SCRIPT_DIR/logs/setup-archlinux-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG_FILE") 2>&1
echo "=== Setup started at $(date) ==="
echo "Script version: $(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"

if [[ -f "$SCRIPT_DIR/.env" ]]; then
    source "$SCRIPT_DIR/.env"
fi

source "$SCRIPT_DIR/scripts/utils.sh" 2>/dev/null || {
    info() { echo -e "\033[0;34m[INFO]\033[0m $1"; }
    success() { echo -e "\033[0;32m[OK]\033[0m $1"; }
    warning() { echo -e "\033[0;33m[WARN]\033[0m $1"; }
    error() { echo -e "\033[0;31m[ERR]\033[0m $1"; }
}

DOTFILES_DIR="$SCRIPT_DIR"
source "$SCRIPT_DIR/scripts/arch-common.sh"

info "=== Arch Linux Dotfiles Setup ==="

arch_update_system
arch_install_package_list "$SCRIPT_DIR/pacman/packages.txt"

# Install AUR helper (yay) if not present
if ! command -v yay &>/dev/null; then
    info "Installing yay (AUR helper)..."
    tmp_dir=$(mktemp -d)
    git clone https://aur.archlinux.org/yay.git "$tmp_dir/yay"
    (cd "$tmp_dir/yay" && makepkg -si --noconfirm)
    rm -rf "$tmp_dir"
    success "yay installed"
else
    success "yay already installed"
fi

# Install/upgrade Claude Code to the latest version via the official installer.
# Always re-run: the installer is idempotent and upgrades in place to bleeding edge.
info "Installing/upgrading Claude Code to latest via official installer..."
curl -fsSL https://claude.ai/install.sh | bash -s latest
# Best-effort second pass: if the binary is already on PATH, ask it to self-update.
# Some install methods (npm-based) won't pick up new releases via install.sh alone.
if command -v claude &>/dev/null; then
    claude update 2>/dev/null || true
fi
success "claude-code installed/updated to latest"

# Install RTK (LLM token-optimizing CLI proxy) via official installer
# Drops a single static binary into ~/.local/bin (already on PATH via dot-zprofile).
# Hook integration into ~/.claude/ is shipped via stow from dotfiles/dot-claude/.
if ! command -v rtk &>/dev/null; then
    info "Installing RTK via official installer..."
    curl -fsSL https://raw.githubusercontent.com/rtk-ai/rtk/master/install.sh | sh
    success "rtk installed to ~/.local/bin"
else
    success "rtk already installed"
fi

arch_install_oh_my_zsh
arch_install_zsh_plugins

# Install Rust toolchain (XDG-compliant paths)
export CARGO_HOME="${XDG_DATA_HOME:-$HOME/.local/share}/cargo"
export RUSTUP_HOME="${XDG_DATA_HOME:-$HOME/.local/share}/rustup"

# Migrate from default paths to XDG if needed
if [ -d "$HOME/.cargo" ] && [ ! -d "$CARGO_HOME" ]; then
    info "Migrating ~/.cargo to $CARGO_HOME..."
    mv "$HOME/.cargo" "$CARGO_HOME"
fi
if [ -d "$HOME/.rustup" ] && [ ! -d "$RUSTUP_HOME" ]; then
    info "Migrating ~/.rustup to $RUSTUP_HOME..."
    mv "$HOME/.rustup" "$RUSTUP_HOME"
fi

# Ensure cargo bin is on PATH for this script
export PATH="$CARGO_HOME/bin:$PATH"

if ! command -v rustup &>/dev/null; then
    info "Installing Rust toolchain..."
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y
    source "$CARGO_HOME/env"
    success "Rust installed"
else
    if rustup toolchain list 2>/dev/null | grep -q '^[^n]'; then
        rustup update
        success "Rust already installed, updated"
    else
        info "Rustup found but no toolchain installed, installing stable..."
        rustup toolchain install stable
        rustup default stable
        success "Rust stable toolchain installed"
    fi
fi

# Install cargo crates from rust/packages.txt (tools not in pacman)
if [ -f "$SCRIPT_DIR/rust/packages.txt" ] && command -v cargo &>/dev/null; then
    info "Installing cargo crates..."
    grep -v '^#' "$SCRIPT_DIR/rust/packages.txt" | grep -v '^$' | while read -r package; do
        cargo install --locked "$package"
    done
    success "cargo crates installed"
fi

# Install bun (official installer — not in Arch repos)
export BUN_INSTALL="$HOME/.bun"
if ! command -v bun &>/dev/null && [ ! -x "$BUN_INSTALL/bin/bun" ]; then
    info "Installing bun..."
    curl -fsSL https://bun.sh/install | bash
    success "bun installed"
else
    info "bun already installed, upgrading..."
    "$BUN_INSTALL/bin/bun" upgrade 2>/dev/null || true
    success "bun up to date"
fi

# Install nvm + Node.js LTS
# Resolve NVM_DIR: prefer XDG path, fall back to legacy paths
export NVM_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/nvm"
[ -d "$HOME/.nvm" ] && export NVM_DIR="$HOME/.nvm"
[ -d "$HOME/.config/nvm" ] && export NVM_DIR="$HOME/.config/nvm"

if [ ! -d "$NVM_DIR" ]; then
    info "Installing nvm..."
    # Set XDG-compliant install path before running installer
    export NVM_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/nvm"
    curl -o- https://raw.githubusercontent.com/nvm-sh/nvm/v0.40.1/install.sh | bash

    # Source nvm in the current shell (installer only adds lines to ~/.zshrc)
    [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"

    info "Installing Node.js LTS..."
    nvm install --lts
    nvm use --lts
    success "nvm + Node.js LTS installed"
else
    # Source nvm in the current shell
    [ -s "$NVM_DIR/nvm.sh" ] && \. "$NVM_DIR/nvm.sh"
    nvm use --lts --silent 2>/dev/null
    success "nvm already installed"
fi

# Install npm global packages
# Activate nvm's LTS FIRST, otherwise `npm install -g` follows whatever node is
# on PATH and the packages land outside NVM_DIR (see setup_macos.sh).
if [ -f "$SCRIPT_DIR/npm/packages.txt" ]; then
    info "Installing npm global packages..."
    export NVM_DIR="$HOME/.nvm"
    [ -s "$NVM_DIR/nvm.sh" ] && . "$NVM_DIR/nvm.sh"
    if command -v nvm &>/dev/null; then
        nvm install --lts
        nvm use --lts
        info "Using node $(node -v) → $(npm config get prefix)"

        grep -v '^#' "$SCRIPT_DIR/npm/packages.txt" | grep -v '^$' | while read -r package; do
            info "Installing npm package: $package"
            if npm install -g "$package"; then
                success "Installed: $package"
            else
                warning "Failed to install: $package (exit code: $?)"
            fi
        done
        success "npm packages installed"
    else
        info "nvm unavailable — skipping npm globals rather than installing them against the wrong node"
    fi
fi

# Install pip/uv packages
if [ -f "$SCRIPT_DIR/pip/packages.txt" ]; then
    if command -v uv &>/dev/null; then
        info "Installing pip packages via uv..."
        grep -v '^#' "$SCRIPT_DIR/pip/packages.txt" | grep -v '^$' | while read -r package; do
            uv tool install "$package"
        done
    fi
fi

arch_install_tpm
arch_stow_dotfiles

# Generate configs from templates
if [[ -f "$SCRIPT_DIR/dotfiles/dot-config/.jira/.config.yml.template" ]]; then
    info "Generating Jira CLI config from template..."
    envsubst < "$SCRIPT_DIR/dotfiles/dot-config/.jira/.config.yml.template" > "$HOME/.config/.jira/.config.yml"
    success "Jira CLI config generated."
fi

arch_set_default_shell_zsh

info ""
success "=== Arch Linux setup complete ==="
info "Restart your shell or run: exec zsh"
info ""
info "Post-setup checklist:"
info "  - Run 'tmux' then press prefix+I (Ctrl+x I) to install tmux plugins"
info "  - Run 'nvim' to auto-install plugins via lazy.nvim"
info "  - Configure git GPG signing if needed"

success "Setup completed at $(date)"
