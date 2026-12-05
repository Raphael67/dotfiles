#!/usr/bin/bash
# Shared Arch Linux setup steps, sourced by setup_archlinux.sh and setup_homeserver.sh.
# Callers must define info/success/warning/error (scripts/utils.sh) before calling.

arch_update_system() {
    info "Updating system packages..."
    sudo pacman -Syu --noconfirm
}

# Install every non-comment, non-empty line of a package list file.
arch_install_package_list() {
    local list="$1"
    info "Installing packages from ${list#"$DOTFILES_DIR"/}..."
    grep -v '^#' "$list" | sed 's/[[:space:]]*#.*//' | grep -v '^[[:space:]]*$' |
        xargs sudo pacman -S --needed --noconfirm
    success "Pacman packages installed"
}

# Sets OMZ_DIR for arch_install_zsh_plugins.
arch_install_oh_my_zsh() {
    # Support both standard and XDG-compliant install paths
    local omz_xdg="${XDG_DATA_HOME:-$HOME/.local/share}/oh-my-zsh"
    local omz_std="$HOME/.oh-my-zsh"

    if [ -d "$omz_xdg" ]; then
        OMZ_DIR="$omz_xdg"
    elif [ -d "$omz_std" ]; then
        OMZ_DIR="$omz_std"
    else
        OMZ_DIR=""
    fi

    if [ -n "$OMZ_DIR" ]; then
        info "Updating oh-my-zsh at $OMZ_DIR..."
        git -C "$OMZ_DIR" pull --ff-only
        success "oh-my-zsh updated"
    else
        info "Installing oh-my-zsh..."
        # Unset $ZSH so the installer chooses the XDG path via ZDOTDIR/ZSH env, not a stale export
        unset ZSH
        ZSH="$omz_xdg" sh -c "$(curl -fsSL https://raw.githubusercontent.com/ohmyzsh/ohmyzsh/master/tools/install.sh)" "" --unattended --keep-zshrc
        OMZ_DIR="$omz_xdg"
        success "oh-my-zsh installed at $OMZ_DIR"
    fi
}

# Clones the plugins listed in dot-zshrc's plugins=() that oh-my-zsh does not bundle.
arch_install_zsh_plugins() {
    local zsh_custom="${ZSH_CUSTOM:-$OMZ_DIR/custom}"
    local name url
    while read -r name url; do
        if [ ! -d "$zsh_custom/plugins/$name" ]; then
            info "Installing $name..."
            git clone "$url" "$zsh_custom/plugins/$name"
        fi
    done <<'EOF'
zsh-autosuggestions https://github.com/zsh-users/zsh-autosuggestions
zsh-syntax-highlighting https://github.com/zsh-users/zsh-syntax-highlighting.git
evalcache https://github.com/mroth/evalcache
fzf-tab https://github.com/Aloxaf/fzf-tab
EOF
    success "ZSH plugins installed"
}

arch_install_tpm() {
    if [ ! -d "$HOME/.tmux/plugins/tpm" ]; then
        info "Installing Tmux Plugin Manager..."
        git clone https://github.com/tmux-plugins/tpm "$HOME/.tmux/plugins/tpm"
        success "TPM installed"
    else
        success "TPM already installed"
    fi
}

arch_stow_dotfiles() {
    # Ensure XDG directories exist
    mkdir -p "${XDG_STATE_HOME:-$HOME/.local/state}/zsh"
    mkdir -p "${XDG_CACHE_HOME:-$HOME/.cache}/less"

    # A fresh machine already has plain files where stow wants its links (the oh-my-zsh
    # installer writes a default ~/.zshrc when none exists): move them aside first.
    local target
    (cd "$DOTFILES_DIR" && stow -n . 2>&1) |
        sed -n 's/.*over existing target \(.*\) since neither a link nor a directory.*/\1/p' |
        while read -r target; do
            mv "$HOME/$target" "$HOME/$target.pre-stow.bak"
            warning "Moved existing ~/$target to ~/$target.pre-stow.bak"
        done

    info "Stowing dotfiles..."
    (cd "$DOTFILES_DIR" && stow .)
    success "Dotfiles stowed"
}

arch_set_default_shell_zsh() {
    local zsh_path
    zsh_path=$(grep -m1 '/zsh$' /etc/shells)
    if [ -n "$zsh_path" ] && [ "$SHELL" != "$zsh_path" ]; then
        info "Setting zsh as default shell..."
        chsh -s "$zsh_path"
        success "Default shell set to zsh"
    fi
}

# Claude Code via the official installer (binary in ~/.local/bin). Always re-run: the
# installer is idempotent and upgrades in place. Its config (~/.claude) comes from stow.
arch_install_claude_code() {
    info "Installing/upgrading Claude Code to latest via official installer..."
    curl -fsSL https://claude.ai/install.sh | bash -s latest
    # Best-effort second pass: some install methods (npm-based) won't pick up new
    # releases via install.sh alone.
    if command -v claude &>/dev/null; then
        claude update 2>/dev/null || true
    fi
    success "claude-code installed/updated to latest"
}

# RTK (token-optimizing CLI proxy): the `rtk hook claude` PreToolUse hook in
# ~/.claude/settings.json needs it. Static binary in ~/.local/bin.
arch_install_rtk() {
    if ! command -v rtk &>/dev/null && [ ! -x "$HOME/.local/bin/rtk" ]; then
        info "Installing RTK via official installer..."
        curl -fsSL https://raw.githubusercontent.com/rtk-ai/rtk/master/install.sh | sh
        success "rtk installed to ~/.local/bin"
    else
        success "rtk already installed"
    fi
}
