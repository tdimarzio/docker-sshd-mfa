#!/bin/bash
# ============================================================================
# docker-sshd boot script (bind-mounted read-only at /boot.sh)
#
#   /boot.sh                Container entrypoint. If setup has been completed it
#                           provisions and runs sshd; otherwise it waits for you
#                           to run setup-config.
#   /boot.sh setup-config   First-time interactive setup. Also installed inside
#                           the container as the `setup-config` command.
#
# IMPORTANT: keep this file saved with Unix (LF) line endings.
# ============================================================================
set -e

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
is_running() {   # is_running <pidfile>
    [ -f "$1" ] && kill -0 "$(cat "$1")" 2>/dev/null
}

start_rsyslog() {
    rm -f /run/rsyslogd.pid
    rsyslogd
    for _ in {1..50}; do [ -S /dev/log ] && break; sleep 0.1; done
}

read_ssh_user() {   # parse SSH_USER as data from /data/config.env (never source it)
    sed -n 's/^SSH_USER="\([a-z_][a-z0-9_-]*\)"$/\1/p' /data/config.env 2>/dev/null
}

install_setup_command() {
    printf '#!/bin/bash\nexec /bin/bash /boot.sh setup-config "$@"\n' > /usr/local/bin/setup-config
    chmod +x /usr/local/bin/setup-config
}

# ---------------------------------------------------------------------------
# Provisioning: packages, hardened sshd_config, rsyslog routing, host keys.
# Runs on first setup and on every normal boot (idempotent).
# ---------------------------------------------------------------------------
provision() {
    echo "Provisioning OpenSSH, Google Authenticator PAM, QR encoder, and rsyslog..."
    apt-get update || true
    apt-get install -y --no-install-recommends \
        openssh-server \
        libpam-google-authenticator \
        libqrencode4 \
        rsyslog \
        ca-certificates \
        || echo "WARNING: apt install failed, continuing with installed versions"
    apt-get upgrade -y || echo "WARNING: apt upgrade failed, continuing"
    rm -rf /var/lib/apt/lists/*

    command -v sshd >/dev/null 2>&1 || { echo "ERROR: sshd is not installed (apt failed?)"; exit 1; }

    if ! grep -q "pam_google_authenticator.so" /etc/pam.d/sshd; then
        echo "auth required pam_google_authenticator.so" >> /etc/pam.d/sshd
    fi

    cat > /etc/ssh/sshd_config <<'SSHD_EOF'
Port 2222
AddressFamily inet
ListenAddress 0.0.0.0

HostKey /data/host_keys/ssh_host_ed25519_key
HostKey /data/host_keys/ssh_host_rsa_key

# Modern Cryptography Only
KexAlgorithms curve25519-sha256,curve25519-sha256@libssh.org
Ciphers chacha20-poly1305@openssh.com,aes256-gcm@openssh.com
MACs hmac-sha2-512-etm@openssh.com,hmac-sha2-256-etm@openssh.com

# Verbose Auth Logging (routed to rsyslog -> /data/logs/auth.log)
SyslogFacility AUTH
LogLevel VERBOSE

# Hardening & Connection Rate Limiting
PermitRootLogin no
MaxAuthTries 3
MaxSessions 2
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
MaxStartups 3:50:10

# MFA Enforcement: Password + Google Authenticator TOTP
PubkeyAuthentication no
PasswordAuthentication yes
KbdInteractiveAuthentication yes
UsePAM yes
AuthenticationMethods keyboard-interactive

# Unrestricted local (-L) and dynamic SOCKS (-D) forwarding to any LAN IP/port
AllowAgentForwarding no
AllowTcpForwarding local
X11Forwarding no
PermitTunnel no
PrintMotd no
SSHD_EOF

    # Route auth.log to /data/logs with unconditional 0644 create mode for SMB read access
    sed -i 's|/var/log/auth.log|/data/logs/auth.log|g' /etc/rsyslog.d/50-default.conf
    sed -i 's|\$FileCreateMode 0640|\$FileCreateMode 0644|g' /etc/rsyslog.conf

    touch /etc/default/locale   # silences pam_env "Unable to open env file" warning

    mkdir -p /run/sshd /data/host_keys /data/auth /data/logs
    chmod 700 /data/auth

    if [ ! -f /data/host_keys/ssh_host_ed25519_key ]; then
        ssh-keygen -t ed25519 -f /data/host_keys/ssh_host_ed25519_key -N ""
    fi
    if [ ! -f /data/host_keys/ssh_host_rsa_key ]; then
        ssh-keygen -t rsa -b 4096 -f /data/host_keys/ssh_host_rsa_key -N ""
    fi
    chown -R root:root /data/host_keys
    chmod 700 /data/host_keys
    chmod 600 /data/host_keys/*_key
    chmod 644 /data/host_keys/*.pub

    touch /data/logs/auth.log
    chown -R syslog:adm /data/logs
    chmod 755 /data/logs
    chmod 644 /data/logs/auth.log
}

# ---------------------------------------------------------------------------
# setup-config: interactive first-time setup (user, password, TOTP enrollment)
# ---------------------------------------------------------------------------
setup_config() {
    echo "=================================================================="
    echo " SSHD & MFA CONFIGURATION (Host: docker-sshd)"
    echo "=================================================================="

    # 1. Prompt for SSH Username
    while true; do
        read -rp "1. Enter desired SSH username: " INPUT_USER
        if [[ "${INPUT_USER}" =~ ^[a-z_][a-z0-9_-]*$ ]] && [ "${INPUT_USER}" != "root" ]; then
            break
        fi
        echo "   Invalid username. Use lowercase letters, numbers, '_' or '-' (cannot be root)."
    done

    # 2. Install packages, generate host keys, and write hardened configs
    echo ""
    echo "2. Provisioning packages and hardened configurations..."
    provision

    # 3. Create Linux user (with read-only adm log access) and link home directory to /data
    if ! id -u "${INPUT_USER}" >/dev/null 2>&1; then
        useradd -m -s /bin/bash "${INPUT_USER}"
    fi
    usermod -aG adm "${INPUT_USER}"

    if [ ! -d "/data/home_${INPUT_USER}" ]; then
        cp -rp "/home/${INPUT_USER}" "/data/home_${INPUT_USER}"
    fi
    rm -rf "/home/${INPUT_USER}"
    ln -s "/data/home_${INPUT_USER}" "/home/${INPUT_USER}"
    chown -R "${INPUT_USER}:${INPUT_USER}" "/data/home_${INPUT_USER}"
    chmod 700 "/data/home_${INPUT_USER}"

    # 4. Set user password and persist /etc/passwd, /etc/shadow, /etc/group, /etc/gshadow
    echo ""
    echo "3. Set login password for ${INPUT_USER}:"
    passwd "${INPUT_USER}"
    cp -p /etc/passwd /data/auth/passwd
    cp -p /etc/shadow /data/auth/shadow
    cp -p /etc/group /data/auth/group
    cp -p /etc/gshadow /data/auth/gshadow

    # Save chosen username for automated future container restarts/rebuilds
    echo "SSH_USER=\"${INPUT_USER}\"" > /data/config.env

    # Lock sshd to the configured user
    sed -i '/^AllowUsers /d' /etc/ssh/sshd_config
    echo "AllowUsers ${INPUT_USER}" >> /etc/ssh/sshd_config

    # 5. Generate Google Authenticator QR code and pause until scanned
    echo ""
    echo "Password saved. Preparing QR code for ${INPUT_USER}@docker-sshd..."
    sleep 2
    clear
    echo "4. Scan the QR code below with Google Authenticator and save your scratch codes:"
    su - "${INPUT_USER}" -c "TERM=xterm-256color google-authenticator -t -d -f -r 3 -R 30 -W -Q UTF8 -l '${INPUT_USER}@docker-sshd' -i 'docker-sshd'"
    chmod 400 "/data/home_${INPUT_USER}/.google_authenticator"
    echo ""
    read -rp "Press Enter once you have scanned the QR code and saved the scratch codes..."

    # 6. Clear the pending-setup notice and start (or reload) daemons
    sed -i '/# BEGIN_SETUP_NOTICE/,/# END_SETUP_NOTICE/d' /etc/bash.bashrc
    is_running /run/rsyslogd.pid || start_rsyslog
    if is_running /run/sshd.pid; then
        kill -HUP "$(cat /run/sshd.pid)"
    else
        rm -f /run/sshd.pid
        /usr/sbin/sshd
    fi

    clear
    echo "=================================================================="
    echo " Setup complete! SSHD is now active."
    echo " User:     ${INPUT_USER}@docker-sshd"
    echo " Saved to: /data (persistent host volume)"
    echo "=================================================================="
}

# ---------------------------------------------------------------------------
# Normal container start
# ---------------------------------------------------------------------------
boot() {
    rm -f /run/rsyslogd.pid /run/sshd.pid     # stale pids survive `docker restart`
    install_setup_command

    # Boot path A: already configured -> provision silently and run sshd as PID-child of init
    if [ -f /data/config.env ]; then
        SSH_USER="$(read_ssh_user)"
        [ -n "${SSH_USER}" ] || { echo "ERROR: could not read SSH_USER from /data/config.env"; exit 1; }

        provision

        if [ -f /data/auth/shadow ]; then
            cp -p /data/auth/passwd /etc/passwd
            cp -p /data/auth/shadow /etc/shadow
            chmod 644 /etc/passwd
            chown root:shadow /etc/shadow
            chmod 640 /etc/shadow
        fi

        if [ -f /data/auth/group ]; then
            cp -p /data/auth/group /etc/group
            cp -p /data/auth/gshadow /etc/gshadow
            chmod 644 /etc/group
            chown root:shadow /etc/gshadow
            chmod 640 /etc/gshadow
        elif ! getent group "${SSH_USER}" >/dev/null 2>&1; then
            USER_GID="$(id -g "${SSH_USER}")"
            groupadd -g "${USER_GID}" "${SSH_USER}"
            cp -p /etc/group /data/auth/group
            cp -p /etc/gshadow /data/auth/gshadow
        fi

        usermod -aG adm "${SSH_USER}" 2>/dev/null || true

        if [ -d "/data/home_${SSH_USER}" ]; then
            rm -rf "/home/${SSH_USER}"
            ln -s "/data/home_${SSH_USER}" "/home/${SSH_USER}"
            chown -R "${SSH_USER}:${SSH_USER}" "/data/home_${SSH_USER}"
            chmod 700 "/data/home_${SSH_USER}"
            if [ -f "/data/home_${SSH_USER}/.google_authenticator" ]; then
                chmod 400 "/data/home_${SSH_USER}/.google_authenticator"
            fi
        fi

        echo "AllowUsers ${SSH_USER}" >> /etc/ssh/sshd_config

        start_rsyslog
        exec /usr/sbin/sshd -D
    fi

    # Boot path B: fresh install -> show a prompt in every interactive shell and wait for setup-config
    if ! grep -q "BEGIN_SETUP_NOTICE" /etc/bash.bashrc; then
        cat >> /etc/bash.bashrc <<'EOF'
# BEGIN_SETUP_NOTICE
if [ ! -f /data/config.env ]; then
    echo ""
    echo "******************************************************************"
    echo " ACTION REQUIRED: Initial setup is incomplete."
    echo " In order to continue setup, please run:  setup-config"
    echo "******************************************************************"
    echo ""
fi
# END_SETUP_NOTICE
EOF
    fi

    echo "Container ready. Open Portainer Console (bash) and run: setup-config"
    exec sleep infinity
}

# ---------------------------------------------------------------------------
case "${1:-}" in
    setup-config) setup_config ;;
    "")           boot ;;
    *)            echo "usage: $0 [setup-config]" >&2; exit 2 ;;
esac
