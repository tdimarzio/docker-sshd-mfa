#!/bin/bash
# docker-sshd auth.log alert for Synology DSM Task Scheduler.
# Run as root every minute with "Send run details by email" and
# "only when the script terminates abnormally" enabled.
# Exit 1 (with the matching log lines on stdout) = send the email.

BASE_DIR="/volume1/docker/sshd"
LOG="$BASE_DIR/config/logs/auth.log"
CONF="$BASE_DIR/config/config.env"
STATE="/var/tmp/sshd_alert.offset"

# Safely parse SSH_USER as data (never source files from a container-writable volume as host root)
SSH_USER=$(sed -n 's/^SSH_USER="\([a-z_][a-z0-9_-]*\)"$/\1/p' "$CONF" 2>/dev/null)

size=$(stat -c %s "$LOG") || exit 0
off=$(cat "$STATE" 2>/dev/null || echo "$size")   # first run: baseline from now
[ "$size" -lt "$off" ] && off=0                   # log was truncated/rotated
echo "$size" > "$STATE"                           # advance offset first so alerts don't repeat

if [ "$size" -gt "$off" ]; then
  # Successful login, bad TOTP (password was correct), any invalid-username attempt
  PATTERN='Accepted keyboard-interactive|Invalid verification code|Invalid user'
  # Failed login (e.g. wrong password) for the real configured user
  if [ -n "$SSH_USER" ]; then
    PATTERN="$PATTERN|Failed keyboard-interactive/pam for ${SSH_USER} from"
  fi

  new=$(tail -c +$((off+1)) "$LOG" | head -c $((size-off)) \
        | grep -E "$PATTERN" \
        | tail -n 20)
  if [ -n "$new" ]; then
    echo "docker-sshd auth event(s):"
    echo "$new"
    exit 1        # non-zero exit triggers DSM Task Scheduler email
  fi
fi