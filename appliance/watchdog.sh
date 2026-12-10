#!/bin/bash
#
# tmbox-watchdog - stop serving the share when writes stop reaching the Storage
# Box, and serve it again when they come back (#38).
#
# When the CIFS mount under the pool stopped delivering writes (#35), Time
# Machine was never told a lie - its F_FULLFSYNC hung with everything else - but
# it was not told anything either: every write test hung until it timed out, an
# hour apart, and macOS says nothing to the user until ten days without a
# backup. Stopping Samba turns that into "destination not available" at once,
# and nothing on the Mac sits blocked on a write that will never land.
#
# Stopping Samba loses nothing. The writes it would carry cannot reach the
# Storage Box anyway, and whatever Time Machine had not had acknowledged it
# redoes on its next backup.
#
# It reads /proc and nothing else while it decides. `zfs` and `zpool` commands
# themselves hung on the stuck appliance, and a watchdog that hangs on the thing
# it watches is no watchdog. The timer also bounds every run.
#
#   tmbox-watchdog check     the timer's job: decide, act, record
#   tmbox-watchdog show      "version=… timer=… held=…", for doctor
#   tmbox-watchdog install   write the units and start the timer
#
# Installed and kept current from the Mac (lib/storage.zsh), like tmbox-shape,
# so appliances built before it get it from `tmbox doctor --fix`.

set -u

VERSION=1
SELF=/usr/local/sbin/tmbox-watchdog
# Overridable only so test/unit/watch.zsh can run it against fixtures.
STATE="${TMBOX_WATCHDOG_STATE:-/run/tmbox-watchdog}"
HELD="$STATE/held"
TXGS="${TMBOX_WATCHDOG_TXGS:-/proc/spl/kstat/zfs/tank/txgs}"
UPTIME="${TMBOX_WATCHDOG_UPTIME:-/proc/uptime}"
UNIT=tmbox-watchdog

# Five minutes. Measured during a backup: transaction groups synced in at most
# 2.1 s and the open one was never more than 5 s old. ZFS replaces it every
# five seconds even when nothing is written, so this is sixty times its period.
LIMIT="${TMBOX_WATCHDOG_SECS:-300}"

# txg_age - seconds since the open transaction group was born; empty without a pool
txg_age() {
  [ -r "$TXGS" ] || return 0
  awk -v up="$(cut -d' ' -f1 "$UPTIME")" \
    '$3 == "O" { b = $2 } END { if (b != "") printf "%d\n", up - b / 1e9 }' "$TXGS"
}

say() { logger -t tmbox-watchdog -- "$*" 2>/dev/null || true; }

check() {
  mkdir -p "$STATE"
  local age
  age="$(txg_age)"

  # No pool imported: before the first unlock, or a pool that failed to import.
  # Neither is this watchdog's business; doctor reports both.
  [ -n "$age" ] || return 0

  if [ "$age" -gt "$LIMIT" ]; then
    if [ ! -f "$HELD" ]; then
      printf 'since=%s age=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$age" > "$HELD"
      say "no write has reached the Storage Box for ${age}s; stopping Samba so Time Machine fails at once instead of hanging"
      # --no-block: smbd processes stuck on the pool cannot be killed, and a
      # blocking stop would wait for them as long as the timer allows.
      systemctl --no-block stop smbd.service
    fi
    return 0
  fi

  if [ -f "$HELD" ]; then
    rm -f "$HELD"
    say "writes reach the Storage Box again; starting Samba"
    systemctl --no-block start smbd.service
  fi
}

show() {
  local timer held="no"
  timer="$(systemctl is-active "$UNIT.timer" 2>/dev/null || true)"
  [ -f "$HELD" ] && held="$(sed -n 's/^since=//p' "$HELD" | head -1)"
  echo "version=$VERSION timer=${timer:-inactive} held=${held:-yes}"
}

install_units() {
  cat > "/etc/systemd/system/$UNIT.service" <<EOF
[Unit]
Description=tmbox - stop serving while writes cannot reach the Storage Box

[Service]
Type=oneshot
ExecStart=$SELF check
TimeoutStartSec=30
EOF
  cat > "/etc/systemd/system/$UNIT.timer" <<EOF
[Unit]
Description=tmbox - check every minute that writes reach the Storage Box

[Timer]
OnBootSec=2min
OnUnitActiveSec=1min
AccuracySec=10s

[Install]
WantedBy=timers.target
EOF
  systemctl daemon-reload
  systemctl enable --now "$UNIT.timer" >/dev/null 2>&1
  show
}

case "${1:-}" in
  check)   check ;;
  show)    show ;;
  install) install_units ;;
  *) echo "usage: tmbox-watchdog check | show | install" >&2; exit 2 ;;
esac
