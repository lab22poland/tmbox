#!/bin/zsh
#
# tmbox restart - reboot a stuck appliance, by force if need be, and unlock it.
#
# For the one state nothing else recovers (#35): writes stuck behind the CIFS
# mount. The mount is hard, so a write that cannot reach the Storage Box waits
# rather than fails, and the processes waiting on it cannot be killed. Measured
# when it happened: `systemctl reboot` hung on them for minutes without the
# machine going down, and only a hard reset through the Cloud API ended it.
#
# So this asks the appliance to reboot, watches its boot id, and when that has
# not changed after RESTART_SOFT_SECS, resets the server through the API. Then
# it waits for the new boot and hands over the key, because an appliance comes
# up locked by design (see cmd/unlock.zsh).
#
# It asks first. Whatever ZFS had not yet written to the Storage Box is lost
# with the reboot - on a stuck appliance, everything since it got stuck. ZFS
# comes back at its last committed transaction group, consistent; backups that
# completed before that are not affected, and Time Machine continues from there.

typeset -gi RESTART_SOFT_SECS=${RESTART_SOFT_SECS:-180}
typeset -gi RESTART_BOOT_SECS=${RESTART_BOOT_SECS:-600}
typeset -gi RESTART_POLL_SECS=${RESTART_POLL_SECS:-10}
typeset -gi RESTART_TUNNEL_SECS=${RESTART_TUNNEL_SECS:-120}

cmd_restart() {
  local arg
  for arg in "$@"; do
    ui_die "tmbox restart: unknown option '$arg'"
  done

  http_init || ui_die "Could not create a private temporary directory."
  ui_banner "tmbox restart" "Reboot the appliance and unlock it"

  local host; host="$(appliance_host)"
  if [[ -z "$host" ]]; then
    ui_bad "This Mac has no appliance recorded."
    ui_say "Run 'tmbox setup' first."
    return 3
  fi

  ui_say "For an appliance that is stuck: tmbox doctor says writes no longer reach the Storage Box, or the appliance does not answer at all."
  ui_blank
  ui_say "Whatever the appliance has not yet written to the Storage Box is lost. Backups that completed before it got stuck are not affected."
  ui_blank
  if ! ui_confirm CONFIRM_RESTART "Restart the appliance now?" n; then
    ui_say "Nothing was changed."
    return 0
  fi

  local before; before="$(restart_boot_id "$host")" || before=""
  local -i hard=1
  if [[ -n "$before" ]]; then
    ui_item "Asking the appliance to reboot…"
    ssh_run "$host" 'systemd-run --on-active=2 systemctl reboot' >/dev/null 2>&1
    if restart_wait_down "$host" "$before" "$RESTART_SOFT_SECS"; then
      hard=0
    else
      ui_item "It has not gone down after ${RESTART_SOFT_SECS}s - blocked I/O holds the shutdown."
    fi
  else
    ui_item "The appliance does not answer on ssh."
  fi

  if (( hard )); then
    restart_hard_reset || return 5
  fi

  ui_item "Waiting for the appliance to come back…"
  if ! restart_wait_new_boot "$before" "$RESTART_BOOT_SECS"; then
    ui_bad "The appliance has not come back after ${RESTART_BOOT_SECS}s."
    ui_say "Look at its console in the Hetzner Console; then run tmbox unlock."
    return 4
  fi
  ui_ok "The appliance is up again."
  ui_blank

  cmd_unlock
  local rc=$?
  (( rc == 0 )) || return $rc

  # Measured on the first run: the appliance was back and unlocked, and this
  # Mac's ssh tunnel was not - launchd restarts it, but with its throttle it
  # took most of a minute. Saying "done" before Time Machine can reach the
  # share again would be the same green-while-broken this command exists for.
  ui_blank
  if [[ "$(transport_kind)" == ssh ]]; then
    ui_item "Waiting for the tunnel to reach Samba again…"
    if tunnel_wait_listening "$RESTART_TUNNEL_SECS"; then
      ui_ok "Samba answers through the tunnel."
    else
      ui_warn "The tunnel has not reached Samba after ${RESTART_TUNNEL_SECS}s."
      ui_say "Fix: tmbox doctor --fix"
      return 0
    fi
  fi
  ui_say "To check everything: tmbox doctor"
  return 0
}

# restart_boot_id <host> - the kernel's boot id, or status 1 if it does not answer
#
# The boot id rather than the uptime or the reachability: it changes exactly
# once per boot, and an appliance that answers ssh may still be the old boot,
# half way through a shutdown that will never finish.
restart_boot_id() {
  local out
  out="$(ssh_run "$1" 'cat /proc/sys/kernel/random/boot_id' 2>/dev/null)" || return 1
  out="${out//[[:space:]]/}"
  [[ -n "$out" ]] || return 1
  print -rn -- "$out"
}

# restart_wait_down <host> <boot-id> <seconds> - status 0 once that boot is over
#
# Over means: it stopped answering, or answers with another boot id.
restart_wait_down() {
  local host="$1" before="$2" now
  local -i timeout="$3" waited=0 step=$(( RESTART_POLL_SECS > 0 ? RESTART_POLL_SECS : 1 ))
  while (( waited < timeout )); do
    now="$(restart_boot_id "$host")" || return 0
    [[ "$now" != "$before" ]] && return 0
    sleep $RESTART_POLL_SECS
    (( waited += step ))
  done
  return 1
}

# restart_wait_new_boot <old-boot-id> <seconds> - status 0 once a new boot answers
#
# appliance_host is asked again on every round: with a VPN transport the
# address it returns depends on whether the tunnel is up, which it is not
# while the appliance reboots.
restart_wait_new_boot() {
  local before="$1" now
  local -i timeout="$2" waited=0 step=$(( RESTART_POLL_SECS > 0 ? RESTART_POLL_SECS : 1 ))
  while (( waited < timeout )); do
    if now="$(restart_boot_id "$(appliance_host)")" && [[ "$now" != "$before" ]]; then
      return 0
    fi
    sleep $RESTART_POLL_SECS
    (( waited += step ))
  done
  return 1
}

# restart_hard_reset - the Cloud API's reset: the power cycle, not a request
restart_hard_reset() {
  local server token
  server="$(state_get server_id)"
  token="$(kc_get hetzner-token 2>/dev/null)" || token=""
  if [[ -z "$server" || -z "$token" ]]; then
    ui_bad "No server id or no API token is recorded on this Mac, so it cannot be reset from here."
    ui_say "In the Hetzner Console: the server, Power, Reset. Then: tmbox unlock"
    return 1
  fi
  TMBOX_HCLOUD_TOKEN="$token"
  ui_item "Resetting the server through the Hetzner API…"
  if ! hc POST "/servers/${server}/actions/reset" ""; then
    ui_bad "Hetzner refused the reset (${HTTP_STATUS})."
    ui_say "The full exchange is in ${TMBOX_LOG_FILE}. In the Hetzner Console: the server, Power, Reset."
    return 1
  fi
  hc_wait_action "$(json_get '.action.id' "$HTTP_BODY")" "resetting the server" 120
}
