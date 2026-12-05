#!/usr/bin/bash
# Arch Linux home server setup: light shell environment + Claude Code + home-automation stack
# (Home Assistant, Mosquitto, Zigbee2MQTT in Docker Compose), SSH hardening, firewall,
# Tailscale and nightly restic backups. Run as your user (it calls sudo); safe to re-run.

set -e

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DOTFILES_DIR="$SCRIPT_DIR"
DATA_DIR="/srv/homeserver"
ENV_FILE="$DATA_DIR/.env"

if [[ $EUID -eq 0 ]]; then
    echo "Run this script as your own user, not root: it calls sudo itself."
    exit 1
fi

# Logging: full output to a timestamped file while still printing to the terminal.
mkdir -p "$SCRIPT_DIR/logs"
LOG_FILE="$SCRIPT_DIR/logs/setup-homeserver-$(date +%Y%m%d-%H%M%S).log"
exec > >(tee -a "$LOG_FILE") 2>&1
echo "=== Setup started at $(date) ==="
echo "Script version: $(git -C "$SCRIPT_DIR" rev-parse --short HEAD 2>/dev/null || echo unknown)"

source "$SCRIPT_DIR/scripts/utils.sh"
source "$SCRIPT_DIR/scripts/arch-common.sh"

# --- .env helpers (plain KEY=value lines) ---------------------------------------------
env_get() { grep -m1 "^$1=" "$ENV_FILE" | cut -d= -f2- || true; }
env_set() {
    if grep -q "^$1=" "$ENV_FILE"; then
        sed -i "s|^$1=.*|$1=$2|" "$ENV_FILE"
    else
        printf '%s=%s\n' "$1" "$2" >>"$ENV_FILE"
    fi
}

compose() {
    sudo docker compose -p homeserver --env-file "$ENV_FILE" \
        -f "$SCRIPT_DIR/homeserver/compose.yml" "$@"
}

info "=== Arch Linux Home Server Setup ==="

# --- Shell environment ----------------------------------------------------------------
arch_update_system
arch_install_package_list "$SCRIPT_DIR/pacman/homeserver.txt"
arch_install_oh_my_zsh
arch_install_zsh_plugins
arch_install_tpm
arch_stow_dotfiles

# --- Claude Code (config stowed from dotfiles/dot-claude; hooks need uv and rtk) ------
arch_install_claude_code
arch_install_rtk

# --- Docker ---------------------------------------------------------------------------
info "Enabling Docker..."
sudo systemctl enable --now docker
if ! id -nG "$USER" | grep -qw docker; then
    # docker group = root-equivalent; acceptable on a single-user server
    sudo usermod -aG docker "$USER"
    warning "Added $USER to the docker group: log out and back in to use docker without sudo"
fi
success "Docker enabled"

# --- Data directory and secrets -------------------------------------------------------
info "Preparing $DATA_DIR..."
sudo install -d -o "$USER" -g "$(id -gn)" -m 755 "$DATA_DIR"
mkdir -p "$DATA_DIR/homeassistant" "$DATA_DIR/zigbee2mqtt" "$DATA_DIR/mosquitto"
# Mosquitto runs as uid 1883 inside its container and requires a private password file
sudo install -d -o 1883 -g 1883 -m 700 "$DATA_DIR/mosquitto/auth" "$DATA_DIR/mosquitto/data"

if [[ ! -f "$ENV_FILE" ]]; then
    install -m 600 "$SCRIPT_DIR/homeserver/env.example" "$ENV_FILE"
    info "Created $ENV_FILE from homeserver/env.example"
fi
chmod 600 "$ENV_FILE"

[[ -n "$(env_get MQTT_USER)" ]] || env_set MQTT_USER homeserver
if [[ -z "$(env_get MQTT_PASSWORD)" ]]; then
    env_set MQTT_PASSWORD "$(tr -dc 'A-Za-z0-9' </dev/urandom | head -c 32)"
    info "Generated an MQTT password in $ENV_FILE"
fi
MQTT_USER="$(env_get MQTT_USER)"
MQTT_PASSWORD="$(env_get MQTT_PASSWORD)"

if ! sudo test -s "$DATA_DIR/mosquitto/auth/passwd"; then
    info "Creating the Mosquitto password file..."
    sudo docker run --rm -v "$DATA_DIR/mosquitto/auth:/mosquitto/auth" eclipse-mosquitto:2 \
        mosquitto_passwd -b -c /mosquitto/auth/passwd "$MQTT_USER" "$MQTT_PASSWORD"
    sudo chown 1883:1883 "$DATA_DIR/mosquitto/auth/passwd"
    sudo chmod 700 "$DATA_DIR/mosquitto/auth/passwd"
fi
success "$DATA_DIR ready"

# --- Zigbee dongle (Sonoff Zigbee 3.0 USB Dongle Plus) --------------------------------
ZIGBEE_DEVICE="$(find /dev/serial/by-id -iname '*zigbee*' 2>/dev/null | head -n1)"
if [[ -n "$ZIGBEE_DEVICE" ]]; then
    env_set ZIGBEE_DEVICE "$ZIGBEE_DEVICE"
    # The USB-serial chip tells the two variants apart:
    #   -P (TI CC2652P, CP2102 chip, 10c4) -> zstack ; -E (EFR32MG21, CH9102 chip, 1a86) -> ember
    vendor="$(udevadm info -q property -n "$ZIGBEE_DEVICE" | sed -n 's/^ID_VENDOR_ID=//p')"
    case "$vendor" in
    10c4) adapter=zstack ;;
    1a86) adapter=ember ;;
    *) adapter="" ;;
    esac
    success "Zigbee dongle: $ZIGBEE_DEVICE (adapter: ${adapter:-auto-detect})"

    # Written once: Zigbee2MQTT rewrites this file itself (generated network keys, devices)
    Z2M_CONFIG="$DATA_DIR/zigbee2mqtt/configuration.yaml"
    if [[ ! -f "$Z2M_CONFIG" ]]; then
        {
            echo "version: 5"
            echo "mqtt:"
            echo "  base_topic: zigbee2mqtt"
            echo "  server: mqtt://mosquitto:1883"
            echo "serial:"
            echo "  port: /dev/zigbee"
            [[ -n "$adapter" ]] && echo "  adapter: $adapter"
            echo "advanced:"
            echo "  network_key: GENERATE"
            echo "  pan_id: GENERATE"
            echo "  ext_pan_id: GENERATE"
            echo "frontend:"
            echo "  enabled: true"
            echo "  port: 8080"
            echo "homeassistant:"
            echo "  enabled: true"
        } >"$Z2M_CONFIG"
        info "Created $Z2M_CONFIG"
    fi
else
    warning "No Zigbee dongle found in /dev/serial/by-id: plug it in and re-run this script"
fi

# --- Home-automation stack ------------------------------------------------------------
if [[ -n "$(env_get ZIGBEE_DEVICE)" ]]; then
    info "Starting Home Assistant, Mosquitto and Zigbee2MQTT..."
    compose pull
    compose up -d
    success "Stack started"
else
    warning "Stack not started: ZIGBEE_DEVICE is empty in $ENV_FILE"
fi

# --- SSH: key-only logins -------------------------------------------------------------
if [[ -s "$HOME/.ssh/authorized_keys" ]]; then
    if grep -qE '^Include /etc/ssh/sshd_config.d/\*\.conf' /etc/ssh/sshd_config; then
        info "Restricting SSH to key authentication..."
        printf '%s\n' \
            "# Managed by setup_homeserver.sh" \
            "PasswordAuthentication no" \
            "KbdInteractiveAuthentication no" \
            "PermitRootLogin no" |
            sudo tee /etc/ssh/sshd_config.d/10-homeserver.conf >/dev/null
        sudo sshd -t
        sudo systemctl reload sshd
        success "SSH: key-only, root login disabled"
    else
        warning "/etc/ssh/sshd_config has no sshd_config.d Include: SSH hardening skipped"
    fi
else
    warning "~/.ssh/authorized_keys is empty: SSH passwords kept. From your Mac: ssh-copy-id $USER@<server>, then re-run"
fi

# --- Firewall -------------------------------------------------------------------------
lan_iface="$(ip route show default | awk '{print $5; exit}')"
lan_cidr="$(ip -4 route show dev "$lan_iface" proto kernel scope link 2>/dev/null | awk '{print $1; exit}')"
if [[ -n "$lan_cidr" ]]; then
    info "Configuring ufw (LAN $lan_cidr + Tailscale)..."
    sudo ufw default deny incoming
    sudo ufw default allow outgoing
    sudo ufw allow from "$lan_cidr" to any port 22 proto tcp comment 'SSH'
    sudo ufw allow from "$lan_cidr" to any port 8123 proto tcp comment 'Home Assistant'
    # Home Assistant device discovery replies (mDNS, SSDP)
    sudo ufw allow from "$lan_cidr" to any port 5353 proto udp comment 'mDNS'
    sudo ufw allow from "$lan_cidr" to any port 1900 proto udp comment 'SSDP'
    sudo ufw allow in on tailscale0 comment 'Tailscale'
    # Note: Docker-published ports (1883 MQTT, 8080 Zigbee2MQTT) bypass ufw by design
    sudo ufw --force enable
    sudo systemctl enable ufw
    success "Firewall enabled"
else
    warning "Could not detect the LAN subnet: firewall left unchanged"
fi

# --- Tailscale ------------------------------------------------------------------------
sudo systemctl enable --now tailscaled
success "tailscaled enabled"

# --- Backups --------------------------------------------------------------------------
info "Installing the nightly restic backup..."
sudo install -m 755 "$SCRIPT_DIR/homeserver/backup.sh" /usr/local/bin/homeserver-backup
sudo install -m 644 "$SCRIPT_DIR/homeserver/systemd/homeserver-backup.service" \
    "$SCRIPT_DIR/homeserver/systemd/homeserver-backup.timer" /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now homeserver-backup.timer
success "Backup timer enabled (03:30)"

arch_set_default_shell_zsh

host_ip="$(ip -4 addr show "$lan_iface" 2>/dev/null | awk '/inet /{sub(/\/.*/, "", $2); print $2; exit}')"
info ""
success "=== Home server setup complete ==="
info "Post-setup checklist:"
info "  - Home Assistant: http://${host_ip:-<server>}:8123 (create the owner account)"
info "  - Zigbee2MQTT:    http://${host_ip:-<server>}:8080"
info "  - In Home Assistant, add the MQTT integration: broker localhost, port 1883,"
info "    user/password = MQTT_USER/MQTT_PASSWORD from $ENV_FILE"
info "  - Run 'sudo tailscale up' once to join your tailnet"
info "  - Set RESTIC_REPOSITORY and RESTIC_PASSWORD in $ENV_FILE to activate backups"
info "  - Update the stack: cd $SCRIPT_DIR/homeserver && sudo docker compose -p homeserver --env-file $ENV_FILE pull && sudo docker compose -p homeserver --env-file $ENV_FILE up -d"
info "  - Run 'tmux' then prefix+I to install tmux plugins"
info "  - Run 'claude' once to log in (it prints a URL to open on your Mac)"

success "Setup completed at $(date)"
