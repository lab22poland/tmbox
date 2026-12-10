#!/bin/zsh
#
# tmbox doctor - every way this is known to break, as a named check.
#
# The command that decides support load. Every defect found in the three
# validation runs and in building 0.1.0 is a check here, with the fix it
# implies, because a fault a user cannot name is a fault they have to ask
# somebody about.
#
# **Each check says what it found, not only pass or fail.** "CIFS mount is
# soft, not hard" is actionable; "mount check failed" is a second question.
#
# `--fix` repairs the faults that are safe to repair without asking:
# re-pinning the firewall to this Mac's current address, clearing stale Samba
# sessions, restarting a dead tunnel, turning SMB multichannel off on an
# appliance built before 0.1.3, installing what lets the appliance follow a
# moved Storage Box and keep ZFS across kernel updates, and giving the Storage
# Box subaccount a new password when the box refuses the old one (#35, #36).
# Everything else is reported with the command that would fix it, because the
# rest either destroy data, cost money, or need a decision - a stuck pool among
# them, which is tmbox restart's to deal with, after asking.
#
# Exit status: 0 all passed, 1 something failed, 2 warnings only. That makes it
# usable from a cron job, which is how the SaaS edition will consume it.

typeset -gi DOCTOR_FAILED=0
typeset -gi DOCTOR_WARNED=0

# Initialised only when absent. The option parser in bin/tmbox.zsh sets this
# before cmd_doctor is called, and a plain assignment here would undo it for
# whichever source order happens to apply - the same trap lib/answers.zsh
# documents for TMBOX_NONINTERACTIVE.
(( ${+DOCTOR_FIX} )) || typeset -gi DOCTOR_FIX=0
(( ${+DOCTOR_NOTIFY} )) || typeset -gi DOCTOR_NOTIFY=0

# What failed, by title, for --notify (#38): the background agent shows these.
typeset -ga DOCTOR_FAILURES=()

# The newest backup the share itself records, as epoch, read by the appliance
# checks for the Time Machine ones (#38): the background agent has no Full
# Disk Access, so this is the only age it can see.
typeset -g DOCTOR_APPLIANCE_LAST=""

cmd_doctor() {
  local arg
  for arg in "$@"; do
    case "$arg" in
      --fix) DOCTOR_FIX=1 ;;
      --notify) DOCTOR_NOTIFY=1 ;;
      *) ui_die "tmbox doctor: unknown option '$arg'" ;;
    esac
  done

  # Needed before any Hetzner call: the API client writes curl's config into a
  # private temporary directory so the token never reaches argv, and without it
  # every request fails as though the network were down. --fix is the only path
  # that talks to the API, but it is cheap and it keeps the failure honest.
  http_init || ui_die "Could not create a private temporary directory."

  ui_banner "tmbox doctor" "Checking everything that is known to break"

  if ! state_has server_id && ! state_has box_id; then
    ui_warn "This Mac has no appliance recorded, so there is nothing to check."
    ui_say "Run 'tmbox setup' to build one."
    return 3
  fi

  doctor_run_checks

  local rc=0
  doctor_summary || rc=$?
  # The agent's stderr goes to watch.log once an hour; keep it from growing.
  if (( DOCTOR_NOTIFY )); then
    local wl="${TMBOX_STATE_DIR}/watch.log"
    [[ -f "$wl" ]] && (( $(stat -f %z "$wl" 2>/dev/null || print 0) > 1048576 )) && : > "$wl"
  fi
  (( DOCTOR_NOTIFY )) && watch_notify "${DOCTOR_FAILURES[@]}"
  return $rc
}

# doctor_run_checks
#
# The order is a dependency order, not a reading order. The tunnel is an ssh
# connection, so it can only come up once the firewall admits this Mac: with
# --fix, re-pinning a changed address has to happen before the tunnel is
# restarted. The other way round, the restart timed out against the old rules,
# was reported as a failure, and the re-pin that followed fixed it a moment too
# late to show (#5).
doctor_run_checks() {
  doctor_check_reachability
  doctor_check_mac
  doctor_check_appliance
  doctor_check_timemachine
  doctor_check_watch
}

# --- the check primitives ---------------------------------------------------
#
# Three outcomes, not two. A warning is something that is not wrong now but
# will be: an unencrypted destination, a dataset at 90%. Treating those as
# failures trains people to ignore the output.

doc_pass() { ui_ok   "$1"; [[ -n "${2:-}" ]] && ui_dim "    $2"; return 0 }
doc_warn() { ui_warn "$1"; [[ -n "${2:-}" ]] && ui_dim "    $2"; (( DOCTOR_WARNED++ )); return 0 }
doc_fail() { ui_bad  "$1"; [[ -n "${2:-}" ]] && ui_dim "    $2"; (( DOCTOR_FAILED++ )); DOCTOR_FAILURES+=("$1"); return 0 }

# --- 1. this Mac ------------------------------------------------------------

doctor_check_mac() {
  ui_blank
  ui_rule "This Mac"
  ui_blank

  case "$(transport_kind)" in
    wireguard) doctor_check_wireguard; return 0 ;;
    tailscale) doctor_check_tailscale; return 0 ;;
  esac

  if [[ -f "$TMBOX_TUNNEL_PLIST" ]]; then
    doc_pass "The tunnel is installed."
  else
    doc_fail "The tunnel is not installed." "Fix: tmbox tunnel install"
    return 0
  fi

  if launchd_is_loaded "$TMBOX_TUNNEL_LABEL"; then
    doc_pass "launchd has the tunnel loaded."
  else
    doc_fail "launchd does not have the tunnel loaded." "Fix: tmbox tunnel restart"
  fi

  # The check this command exists for. See tunnel_listening: the port is bound
  # by ssh itself, so a TCP connect proves nothing about the far end.
  if tunnel_listening; then
    doc_pass "Samba answers through the tunnel." "An SMB2 negotiate was sent and answered."
  elif tunnel_port_open; then
    doc_fail "The tunnel's port is open but nothing answers on it." \
             "The forward is bound locally and the appliance is not serving. The checks below say why."
  else
    if (( DOCTOR_FIX )); then
      ui_item "Restarting the tunnel…"
      tunnel_kickstart >/dev/null 2>&1
      if tunnel_wait_listening 20; then
        doc_pass "The tunnel was down; restarting it fixed it."
      else
        doc_fail "The tunnel is down and restarting it did not help." "See: tmbox tunnel status"
      fi
    else
      doc_fail "The tunnel is down - nothing is holding the port." "Fix: tmbox doctor --fix, or tmbox tunnel restart"
    fi
  fi

  lo_alias_present && doc_pass "The ${TM_LOOPBACK_ALIAS} loopback alias is present." \
    || doc_warn "The ${TM_LOOPBACK_ALIAS} loopback alias is missing." "The tunnel daemon adds it at start."

  doctor_check_tunnel_stability
}

# doctor_check_wireguard - this Mac's half of the WireGuard transport (#22)
doctor_check_wireguard() {
  local client; client="$(state_get wireguard_client)"

  if [[ "$client" == app ]]; then
    if smb_probe "$TMBOX_WG_APPLIANCE"; then
      doc_pass "Samba answers through WireGuard." "An SMB2 negotiate was sent to ${TMBOX_WG_APPLIANCE} and answered."
    else
      doc_fail "Nothing answers through WireGuard at ${TMBOX_WG_APPLIANCE}." \
        "Activate the tmbox tunnel in the WireGuard app, and tick On-Demand in it so that it stays up."
    fi
    return 0
  fi

  if wg_tools_present; then
    doc_pass "wireguard-go and wg are installed."
  else
    doc_fail "WireGuard is not installed on this Mac." "Fix: brew install wireguard-tools, then tmbox tunnel restart"
  fi

  if [[ -f "$TMBOX_WG_PLIST" ]]; then
    doc_pass "The WireGuard tunnel is installed."
  else
    doc_fail "The WireGuard tunnel is not installed." "Fix: tmbox tunnel install"
    return 0
  fi

  if smb_probe "$TMBOX_WG_APPLIANCE"; then
    doc_pass "Samba answers through WireGuard." "An SMB2 negotiate was sent to ${TMBOX_WG_APPLIANCE} and answered."
  elif (( DOCTOR_FIX )); then
    ui_item "Restarting the WireGuard tunnel…"
    if wg_kickstart >/dev/null 2>&1; then
      doc_pass "WireGuard was down; restarting it fixed it."
    else
      doc_fail "WireGuard is down and restarting it did not help." "See: sudo tail -20 ${TMBOX_WG_LOG}"
    fi
  elif ! launchd_is_loaded "$TMBOX_WG_LABEL"; then
    doc_fail "launchd does not have the WireGuard tunnel loaded." "Fix: tmbox doctor --fix, or tmbox tunnel restart"
  else
    doc_fail "The WireGuard tunnel is running, but nothing answers through it." \
             "The appliance's side is checked below."
  fi
}

# doctor_check_tailscale - this Mac's half of the Tailscale transport (#22)
#
# In the order that names the cause rather than the symptom: not installed,
# not running, on another tailnet, this Mac's address changed under the guard,
# and only then whether SMB answers - which it will not, for any of those.
doctor_check_tailscale() {
  local ip; ip="$(state_get tailscale_ip)"
  if ! ts_cli >/dev/null; then
    doc_fail "Tailscale is not installed on this Mac." "Install it from https://tailscale.com/download/mac, or: tmbox transport tailscale"
    return 0
  fi
  local json; json="$(ts_status)" || json=""
  local state; state="$(ts_field '.BackendState' "$json")"
  if [[ "$state" != Running ]]; then
    doc_fail "Tailscale is not connected on this Mac (${state:-not running})." "Open Tailscale and connect. Backups fail until it is."
    return 0
  fi
  doc_pass "Tailscale is connected."

  local want have
  want="$(state_get tailscale_tailnet)"
  have="$(ts_field '.CurrentTailnet.Name' "$json")"
  if [[ -n "$want" && -n "$have" && "$want" != "$have" ]]; then
    doc_fail "Tailscale is on the tailnet ${have}, and the appliance is on ${want}." \
      "Tailscale is on one tailnet at a time. Switch back to ${want} in the Tailscale menu; backups fail until then."
    return 0
  fi

  # The guard on the appliance admits one tailnet address. A Mac that logged
  # in again, or reinstalled Tailscale, can come back with another.
  local mine recorded
  mine="$(ts_field '.Self.TailscaleIPs[] | select(test("^[0-9.]+$"))' "$json" | head -1)"
  recorded="$(state_get tailscale_mac_ip)"
  if [[ -n "$mine" && -n "$recorded" && "$mine" != "$recorded" ]]; then
    if (( DOCTOR_FIX )) && ssh_run "$(state_get server_ip)" "$TMBOX_TRANSPORT_TOOL tailscale-guard ${mine}" >/dev/null 2>&1; then
      state_set tailscale_mac_ip "$mine"
      doc_pass "This Mac's tailnet address changed to ${mine}; the appliance's guard now admits it."
    else
      doc_fail "This Mac's tailnet address changed from ${recorded} to ${mine}, and the appliance admits only the old one." \
        "Fix: tmbox doctor --fix"
      return 0
    fi
  fi

  # The trap the WireGuard tests found: a connection attempted while the
  # tunnel was down leaves a route to the appliance cloned from the default
  # one, and while it stands every connection leaves through Wi-Fi. With
  # Tailscale 1.102 it did not happen in the Tart guest - macOS dropped the
  # clone the moment Tailscale's own 100.64.0.0/10 came back - so this is a
  # cheap check for a case not seen, not a fix for one that was.
  local via; via="$(route -n get "$ip" 2>/dev/null | awk '/interface:/ {print $2}')"
  if [[ -n "$via" && "$via" != utun* ]]; then
    if (( DOCTOR_FIX )) && priv_prime >/dev/null 2>&1 \
       && priv_run route -q -n delete -inet -host "$ip" >/dev/null 2>&1 \
       && [[ "$(route -n get "$ip" 2>/dev/null | awk '/interface:/ {print $2}')" == utun* ]]; then
      doc_pass "A stale route sent the appliance's address through ${via}; it is removed."
    else
      doc_fail "macOS routes the appliance's tailnet address through ${via}, not through Tailscale." \
        "A route left over from a backup tried while Tailscale was off. Fix: tmbox doctor --fix, or: sudo route -n delete -host ${ip}"
      return 0
    fi
  fi

  local peer; peer="$(ts_peer "$ip" "$json")"
  case "$peer" in
    direct*) doc_pass "The appliance is reached directly (${peer#direct })." ;;
    relay*)  doc_warn "The appliance is reached through Tailscale's relay (${peer#relay })." \
               "That works, but more slowly. A direct path needs udp/${TMBOX_TS_PORT} open to the appliance, which tmbox's firewall does; the network this Mac is on may be what prevents it." ;;
    offline) doc_fail "Tailscale reports the appliance as offline." "It may be off, or locked out of the tailnet - an expired key, for one. The appliance's own report is below." ;;
    "")      ;;
  esac

  if [[ -n "$ip" ]] && smb_probe "$ip"; then
    doc_pass "Samba answers through Tailscale." "An SMB2 negotiate was sent to ${ip} and answered."
  else
    doc_fail "Nothing answers through Tailscale at ${ip:-the appliance's address}." \
      "If your tailnet has access rules, they have to let this Mac reach the appliance on port 445."
  fi
}

# doctor_check_tunnel_stability - has the tunnel been dying and restarting?
#
# The gap this fills, found on 2026-09-19: every other check passed - tunnel
# answering, pool online, Samba running, plenty of space - while no backup
# would complete. The tunnel had been dropping mid-transfer and launchd had
# been restarting it, so by the time anyone looked it was up again and nothing
# said otherwise.
#
# launchd keeps both numbers, and together they are the whole story: `runs`
# counts starts since load, and `last exit code` is why the previous one
# stopped. A tunnel that is up now and exited non-zero before is a tunnel that
# is cycling, which reads as a network fault to Time Machine and as perfect
# health to everything else.
doctor_check_tunnel_stability() {
  local info
  info="$(priv_run_quiet /bin/launchctl print "system/${TMBOX_TUNNEL_LABEL}" 2>/dev/null)" || return 0
  [[ -n "$info" ]] || return 0

  local -i runs=0
  local last=""
  runs="$(print -r -- "$info" | awk '/^[[:space:]]*runs =/ {print $3; exit}')" || runs=0
  last="$(print -r -- "$info" | awk -F'= *' '/last exit code/ {print $2; exit}')"
  last="${last//[[:space:]]/}"

  if [[ -z "$last" || "$last" == "(never"* || "$last" == "0" ]]; then
    doc_pass "The tunnel has not dropped since it was loaded." "Started ${runs} time(s)."
    return 0
  fi

  doc_warn "The tunnel has dropped and been restarted (last exit ${last}, started ${runs} times)." \
    "A drop mid-backup looks to Time Machine like the network going away. If backups keep failing part-way, this is why - see /Library/Logs/tmbox/tunnel.log."
}

# --- 2. can we still get in -------------------------------------------------
#
# The standing weakness of an SSH forward against a VPN: the firewall is pinned
# to one address and home addresses change. When it happens, backups stop and
# nothing on the Mac explains why - so this is the check that earns the
# transport decision its keep.
#
# Two things soften it since #22. A firewall opened to any address has nothing
# to re-pin. And with a VPN transport the backups do not use the public SSH
# port at all, so a stale pin only costs the administrative fallback - a
# warning, not a failure.

doctor_check_reachability() {
  ui_rule "Reaching the appliance"
  ui_blank

  local recorded; recorded="$(state_get admin_cidr)"
  if [[ "$recorded" == any ]]; then
    doc_pass "The firewall admits SSH from any address." \
             "Only tmbox's own keys can log in. To pin it to this connection again: tmbox firewall pin"
    return 0
  fi

  local current
  if ! current="$(public_ipv4)"; then
    doc_warn "Could not work out this connection's public address." \
             "Both detectors failed, which usually means no internet."
    return 0
  fi

  if [[ "$recorded" == "${current}/32" ]]; then
    doc_pass "The firewall allows this Mac's address (${current})."
    return 0
  fi

  if (( DOCTOR_FIX )); then
    local fw; fw="$(state_get firewall_id)"
    local token; token="$(kc_get hetzner-token 2>/dev/null)" || token=""
    if [[ -z "$fw" || -z "$token" ]]; then
      doc_fail "This Mac's address changed to ${current}, and it cannot be re-pinned." \
               "No firewall id or no API token on this Mac."
      return 0
    fi
    TMBOX_HCLOUD_TOKEN="$token"
    ui_item "Re-pinning the firewall to ${current}…"
    if hc_firewall_set_admin_cidr "$fw" "${current}/32" "$(transport_udp_port)" >/dev/null 2>&1; then
      state_set admin_cidr "${current}/32"
      doc_pass "The address had changed to ${current}; the firewall now allows it."
    else
      doc_fail "This Mac's address changed to ${current} and Hetzner refused the update." \
               "The full exchange is in ${TMBOX_LOG_FILE}."
    fi
  elif [[ "$(transport_kind)" != ssh ]]; then
    doc_warn "This Mac's address has changed - the firewall still allows ${recorded:-nothing}, but you are now ${current}." \
             "Backups go through $(transport_label) and are not affected; only SSH from outside it is. Fix: tmbox doctor --fix"
  else
    doc_fail "This Mac's address has changed - the firewall still allows ${recorded:-nothing}, but you are now ${current}." \
             "Backups will fail until it is updated. Fix: tmbox doctor --fix, or, on a connection whose address keeps changing: tmbox firewall any"
  fi
}

# --- 3. the appliance -------------------------------------------------------
#
# One SSH round trip. Each fact is printed on its own line in a fixed order, so
# a command that is missing still occupies its line and the reader stays in
# step. Every one of these was a real defect in a validation run.

doctor_check_appliance() {
  ui_blank
  ui_rule "The appliance"
  ui_blank

  local host; host="$(appliance_host)"
  if [[ -z "$host" ]]; then
    doc_fail "No appliance address is recorded on this Mac."
    return 0
  fi

  local out
  if ! out="$(ssh_run "$host" "$(doctor_remote_script)" 2>/dev/null)"; then
    doc_fail "The appliance did not answer on ssh." \
             "If the address check above passed, the server may be off or still booting."
    return 0
  fi
  doc_pass "The appliance answers on ssh."

  local -a f=( "${(@f)out}" )
  local keystatus="${f[1]}" pool="${f[2]}" mountopts="${f[3]}" dio="${f[4]}"
  local smbd="${f[5]}" used="${f[6]}" quota="${f[7]}" pct="${f[8]}" mc="${f[9]}" sessions="${f[10]}"
  local shaper="${f[11]:-}" vpn="${f[12]:-}" all_sessions="${f[13]:-}"
  local txg_age="${f[14]:-}" cifs="${f[15]:-}" kernel="${f[16]:-}" watchdog="${f[17]:-}"
  DOCTOR_APPLIANCE_LAST="${f[18]:-}"

  # Locked is not broken, and the difference matters: it is the resting state
  # after any reboot, and it has its own one-word fix.
  if [[ "$keystatus" == "available" ]]; then
    doc_pass "The dataset is unlocked."
  else
    doc_fail "The appliance is locked, so it is not serving the share." "Fix: tmbox unlock"
  fi

  case "$pool" in
    ONLINE)   doc_pass "The ZFS pool is ONLINE." ;;
    DEGRADED) doc_fail "The ZFS pool is DEGRADED." "On the appliance: zpool status -v tank" ;;
    SUSPENDED) doc_fail "The ZFS pool is SUSPENDED." \
                 "The Storage Box went away under it. On the appliance: zpool clear tank, then check the CIFS mount." ;;
    "")       doc_fail "The ZFS pool is not imported." "On the appliance: systemctl status tmbox-pool" ;;
    *)        doc_warn "The ZFS pool reports '${pool}'." ;;
  esac

  # Measured defect: mount.cifs defaults to soft and will not switch on
  # remount. Soft returns an error mid-write and leaves a truncated file, which
  # under ZFS is corruption - and nothing else reports it.
  case ",${mountopts}," in
    *,hard,*) doc_pass "The Storage Box is mounted hard, as required." ;;
    "",,)     doc_fail "The Storage Box is not mounted." "On the appliance: systemctl status mnt-sbox.mount" ;;
    *)        doc_fail "The Storage Box is mounted SOFT, not hard." \
                "A transport blip will silently truncate writes. Remount it: systemctl restart mnt-sbox.mount" ;;
  esac

  # Measured defect: buffered loop I/O over CIFS loses and reorders writes
  # while every other check stays green.
  case "$dio" in
    1) doc_pass "The loop device has direct-io on." ;;
    "") doc_warn "Could not read the loop device's direct-io setting." ;;
    *) doc_fail "The loop device has direct-io OFF." \
         "Writes can be lost or reordered. On the appliance: losetup -d, then bring the pool up again." ;;
  esac

  # The two checks #35 added. Everything above can be green while no write
  # has reached the Storage Box for days: the pool reports ONLINE and Samba
  # answers from cache, so these are read straight from the kernel.
  [[ -n "$pool" ]] && doctor_check_writes "$txg_age"
  [[ -n "$mountopts" ]] && doctor_check_cifs "$host" "$cifs"
  doctor_check_kernel "$host" "$kernel"
  doctor_check_watchdog "$host" "$watchdog"

  [[ "$smbd" == "active" ]] \
    && doc_pass "Samba is running." \
    || doc_fail "Samba is not running (${smbd:-unknown})." "On the appliance: systemctl status smbd"

  doctor_check_space "$used" "$quota" "$pct"
  doctor_check_multichannel "$host" "$mc"
  doctor_check_stale_sessions "$host" "$sessions" "$all_sessions"
  doctor_check_uplink "$host" "$shaper"
  [[ "$(transport_kind)" != ssh ]] && doctor_check_vpn_appliance "$vpn"
  return 0
}

# doctor_check_vpn_appliance <report> - the appliance's half of a VPN (#22)
#
# The guard is checked because without it the tunnel reaches every port on the
# appliance, where the SSH forward reached one.
doctor_check_vpn_appliance() {
  local report="$1" kind; kind="$(transport_kind)"
  local -A r=()
  local word
  for word in ${=report}; do r[${word%%=*}]="${word#*=}"; done

  if [[ "${r[transport]:-}" != "$kind" || "${r[up]:-}" != yes ]]; then
    doc_fail "$(transport_label "$kind") is not up on the appliance." \
      "Fix: tmbox transport ${kind}, which sets up whatever is missing on both ends."
    return 0
  fi
  doc_pass "$(transport_label "$kind") is up on the appliance."

  if [[ "${r[guard]:-}" == on ]]; then
    doc_pass "The tunnel admits only Samba, SSH and ping from this Mac."
  else
    doc_fail "The guard on the appliance's tunnel interface is off." \
      "Everything on the appliance is reachable through the tunnel. Fix: tmbox transport ${kind}"
  fi

  if [[ "$kind" == tailscale ]]; then
    local exp="${r[ts_expiry]:--}"
    if [[ "$exp" != - ]]; then
      doc_warn "The appliance's Tailscale key expires (${exp})." \
        "When it does, the appliance leaves the tailnet and backups stop. In the admin console, Machines: disable key expiry for tmbox-$(state_get mac_name)."
    else
      doc_pass "The appliance's Tailscale key does not expire."
    fi
  fi

  if [[ "$kind" == wireguard ]]; then
    local hs="${r[handshake]:-never}"
    if [[ "$hs" == never ]]; then
      doc_warn "The appliance has never had a WireGuard handshake from this Mac."
    elif [[ "$hs" == <-> ]] && (( hs > 180 )); then
      doc_warn "The last WireGuard handshake was $(( hs / 60 )) minutes ago." \
        "WireGuard renews it every two minutes while traffic flows, so this Mac has not reached the appliance since."
    else
      doc_pass "WireGuard handshake ${hs} seconds ago."
    fi
  fi
}

# doctor_check_uplink - the upload limit, as the kernel has it (#20)
#
# No limit is a choice, and is reported as one when it was made. Never having
# been asked - an appliance from before 0.1.4 - is a warning, because the
# symptom is the whole network slowing down during a backup, and nothing
# points from there to here. A limit recorded but not in force is the real
# fault: the shaper did not come up after a reboot.
doctor_check_uplink() {
  local host="$1" report="$2" configured active chosen
  chosen="$(state_get uplink_kbit)"
  configured="$(uplink_field "$report" configured)" || configured=""
  active="$(uplink_field "$report" active)" || active=""

  if [[ -z "$configured" ]]; then
    if [[ "$chosen" == off ]]; then
      doc_pass "Backups have no upload limit, as chosen."
    else
      doc_warn "Backups can take the whole upload of this connection." \
        "If the network slows down or drops during a backup, set a limit: tmbox limit auto"
    fi
    return 0
  fi

  if [[ "$configured" == "$active" ]]; then
    [[ "$configured" == off ]] \
      && doc_pass "Backups have no upload limit, as chosen." \
      || doc_pass "Backups are limited to $(uplink_fmt "$configured")."
    return 0
  fi

  if (( DOCTOR_FIX )) && ssh_run "$host" "systemctl restart tmbox-shape.service" >/dev/null 2>&1; then
    doc_pass "The upload limit was not in force; it is now ($(uplink_fmt "$configured"))."
    return 0
  fi
  doc_fail "The upload limit of $(uplink_fmt "$configured") is recorded but not in force." \
    "Fix: tmbox doctor --fix, or on the appliance: systemctl status tmbox-shape"
}

# doctor_check_multichannel - off, or a brief stall ends the backup (#17)
#
# Appliances built before 0.1.3 have Samba's default, on. Turning it off needs a
# Samba restart, which would drop a backup in progress - so --fix does it only
# when no client is connected, and otherwise says to run it again later.
doctor_check_multichannel() {
  local host="$1" mc="$2"
  case "${(L)mc}" in
    no)  doc_pass "SMB multichannel is off."; return 0 ;;
    "")  doc_warn "Could not read Samba's multichannel setting."; return 0 ;;
  esac

  if (( ! DOCTOR_FIX )); then
    doc_warn "SMB multichannel is on." \
      "Over the tunnel it turns a brief network stall into a failed backup. Fix: tmbox doctor --fix, while no backup is running"
    return 0
  fi

  local out
  out="$(ssh_run "$host" "$(doctor_multichannel_off_script)" 2>/dev/null)" || out=""
  case "$out" in
    *DONE*)  doc_pass "SMB multichannel was on; it is off now, and Samba was restarted." ;;
    *BUSY*)  doc_warn "SMB multichannel is on, and was left on: a client is connected." \
               "Turning it off restarts Samba, which would drop a backup in progress. Run tmbox doctor --fix again when none is running." ;;
    *)       doc_fail "Could not turn SMB multichannel off." \
               "On the appliance: add 'server multi channel support = no' under [global] in /etc/samba/smb.conf, then systemctl restart smbd" ;;
  esac
}

# doctor_multichannel_off_script - runs on the appliance; prints DONE or BUSY
#
# Edits smb.conf in place rather than rewriting it: the bootstrap owns that
# file, and the next bootstrap writes the same line anyway. testparm is the
# proof the edit took, before anything is restarted.
doctor_multichannel_off_script() {
  print -r -- 'set -e
f=/etc/samba/smb.conf
if [ "$(smbstatus -b 2>/dev/null | awk "/^[0-9]+ /" | wc -l)" -gt 0 ]; then echo BUSY; exit 0; fi
if grep -qiE "^[[:space:]]*server multi channel support" "$f"; then
  sed -i -E "s/^([[:space:]]*server multi channel support[[:space:]]*=).*/\1 no/I" "$f"
else
  sed -i "/^\[global\]/a\    server multi channel support = no" "$f"
fi
[ "$(testparm -s --parameter-name="server multi channel support" 2>/dev/null)" = "No" ]
systemctl restart smbd
systemctl is-active --quiet smbd
echo DONE'
}

# doctor_check_space - a full destination is the failure nobody sees
#
# Measured: Time Machine stalls silently when the destination is full. The
# client never reports it, so this is the only dependable signal and it has to
# be read server-side.
doctor_check_space() {
  local used="$1" quota="$2" pct="$3"
  if [[ -z "$pct" ]]; then
    doc_warn "Could not read how full the dataset is."
    return 0
  fi
  if   (( pct >= 95 )); then
    doc_fail "The dataset is ${pct}% full (${used} of ${quota})." \
      "Time Machine stalls silently on a full destination. Grow the box, or lower what is backed up."
  elif (( pct >= 85 )); then
    doc_warn "The dataset is ${pct}% full (${used} of ${quota})."
  else
    doc_pass "The dataset is ${pct}% full (${used} of ${quota})."
  fi
}

# doctor_check_stale_sessions - the lease deadlock, found the hard way
#
# A client that vanishes holding the share open - a Mac that slept, a tunnel
# killed mid-mount, a rebooted laptop - leaves Samba waiting for a lease break
# that will never come. Every later client then blocks indefinitely, with
# nothing in any log naming the cause. It cost 15 minutes of an apparently hung
# `tmutil setdestination` on 2026-09-17 before it was understood.
#
# Stale means: a session whose connection is gone. Samba keeps them until
# `deadtime` reaps them, and the default deadtime is 0, meaning never.
doctor_check_stale_sessions() {
  local host="$1" sessions="$2" all="${3:-}"
  local -i n="${sessions:-0}"

  # The second way to be stale, found switching transports in #22: the client
  # is gone, but the socket is not, because it is sshd's end of the forward
  # rather than the client's. A session like that still holds the sparsebundle
  # open, and the next backup fails with "Resource busy". deadtime does not
  # reap it either, because Samba never reaps a connection with open files.
  # The test that does find it is this Mac's side: every session on the
  # appliance belongs to this Mac, so when this Mac has no connection to the
  # share at all, every session there is left over.
  if [[ "$all" == <-> ]] && (( all > n )) && (( $(smb_client_connections) == 0 )) \
     && ! tm_running "$(state_get destination_id)"; then
    n=$all
  fi

  if (( n == 0 )); then
    doc_pass "No stale Samba sessions."
    return 0
  fi

  if (( DOCTOR_FIX )); then
    ui_item "Clearing ${n} stale Samba session(s)…"
    if ssh_run "$host" 'smbcontrol smbd close-share "$(testparm -s --parameter-name="" 2>/dev/null)" >/dev/null 2>&1; systemctl restart smbd' >/dev/null 2>&1; then
      doc_pass "Cleared ${n} stale Samba session(s) by restarting Samba."
    else
      doc_fail "Could not clear ${n} stale Samba session(s)." \
               "On the appliance: systemctl restart smbd"
    fi
  else
    doc_warn "${n} Samba session(s) look stale." \
      "These block later backups indefinitely. Fix: tmbox doctor --fix"
  fi
}

# doctor_remote_script - eighteen facts, one per line, order fixed
#
# `|| echo` on every line so a missing command still produces its line: the
# reader above is positional, and a short answer would shift every later value
# onto the wrong name.
#
# Every line must also *end* in a newline, which is less obvious. The usage
# percentage was first printed with `printf "%d"` and no newline, so it ran
# into the next command's output: the dataset read as "00% full" and the
# session count silently became empty. Exactly the failure the paragraph above
# warns about, committed in the same function.
#
# **Stale is defined here, not guessed at.** A stale session is an smbd
# process that still holds a session while having no TCP socket - the client
# vanished and Samba is still waiting for a lease break that will never come.
# Comparing smbstatus against `ss` is what makes that checkable rather than a
# matter of opinion.
doctor_remote_script() {
  local mac; mac="$(state_get mac_name)"
  print -r -- "zfs get -H -o value keystatus tank/tm 2>/dev/null || echo unknown
zpool list -H -o health tank 2>/dev/null || echo ''
findmnt -no OPTIONS /mnt/sbox 2>/dev/null || echo ''
losetup -j /mnt/sbox/tank.img -O DIO -n 2>/dev/null | tr -d ' ' || echo ''
systemctl is-active smbd 2>/dev/null || echo inactive
zfs get -H -o value used tank/tm/${mac} 2>/dev/null || echo ''
zfs get -H -o value refquota tank/tm/${mac} 2>/dev/null || echo ''
zfs list -Hp -o used,refquota tank/tm/${mac} 2>/dev/null | awk '{ if (\$2 > 0) printf \"%d\\n\", (\$1 * 100) / \$2; else print \"\" }' || echo ''
testparm -s --parameter-name='server multi channel support' 2>/dev/null || echo ''
for p in \$(smbstatus -p 2>/dev/null | awk '/^[0-9]+/ {print \$1}'); do ss -tnp 2>/dev/null | grep -q \"pid=\$p,\" || echo \$p; done | wc -l | tr -d ' '
${UPLINK_SHAPER} show 2>/dev/null || echo ''
${TMBOX_TRANSPORT_TOOL} show 2>/dev/null || echo ''
smbstatus -p 2>/dev/null | awk '/^[0-9]+ /' | wc -l | tr -d ' '"
  storage_txg_fact
  storage_cifs_fact
  storage_kernel_fact
  storage_watchdog_fact
  storage_lastbackup_fact "$mac"
}

# doctor_check_writes <seconds> - do writes still reach the Storage Box? (#35)
#
# Read from the age of the pool's open transaction group. ZFS closes one every
# five seconds even when nothing is written, so an old one means the sync
# thread is waiting on the device under the pool - the CIFS mount - and every
# write is waiting behind it. Measured when it happened: txg_sync and the loop
# device's worker in uninterruptible sleep for ten days, while `zpool list`
# said ONLINE and Samba answered.
doctor_check_writes() {
  local age="$1"
  if [[ "$age" != <-> ]]; then
    doc_warn "Could not read whether writes reach the Storage Box."
    return 0
  fi
  if (( age <= STORAGE_TXG_STUCK_SECS )); then
    doc_pass "Writes reach the Storage Box."
    return 0
  fi
  doc_fail "Nothing has been written to the Storage Box for $(doctor_duration "$age")." \
    "The pool is waiting on the CIFS mount, and every backup fails with a write timeout. The next check says why. Fix: tmbox doctor --fix; if writes stay stuck: tmbox restart"
}

# doctor_duration <seconds> - "3 minutes", "5 hours", "10 days"
doctor_duration() {
  local -i s="$1"
  if   (( s < 7200 ));   then print -rn -- "$(( s / 60 )) minutes"
  elif (( s < 172800 )); then print -rn -- "$(( s / 3600 )) hours"
  else                        print -rn -- "$(( s / 86400 )) days"
  fi
}

# doctor_check_cifs <host> <report> - the session under the pool (#35)
#
# Four ways for it to be wrong, each with its own cause:
#
#   upcall=no    the kernel cannot re-resolve the box's name, so it cannot
#                follow the box to a new host. Silent until the day it moves.
#   addr not in dns
#                the box has moved and the session is still on the old host.
#   status != 1  the session is down - reconnecting, or refused.
#   refused > 0  the box refused the subaccount's login in the last hour.
#
# --fix installs keyutils, after which the kernel's next reconnect resolves
# the name again and finds the box where it is now; then, if the box still
# refuses the login at that address, it sets a new password for the
# subaccount. Both are safe unasked: the package is one Debian recommends, and
# the subaccount exists for the appliance alone.
doctor_check_cifs() {
  local host="$1" report="$2"
  local st addr dns refused upcall
  st="$(kv_field "$report" status)" || st=""
  addr="$(kv_field "$report" addr)" || addr=""
  dns="$(kv_field "$report" dns)" || dns=""
  refused="$(kv_field "$report" refused)" || refused=0
  upcall="$(kv_field "$report" upcall)" || upcall=""
  [[ "$refused" == <-> ]] || refused=0

  if [[ -z "$report" ]]; then
    doc_warn "Could not read the state of the Storage Box connection."
    return 0
  fi

  local -i fixed=0
  if [[ "$upcall" == no ]]; then
    if (( DOCTOR_FIX )); then
      doctor_fix_packages "$host" && fixed=1
    else
      doc_fail "The appliance cannot follow the Storage Box to a new address." \
        "keyutils is missing, so the kernel cannot resolve the box's name again on reconnect; when Hetzner moves the box, the mount stays on the old host. Fix: tmbox doctor --fix"
    fi
  else
    doc_pass "The appliance can follow the Storage Box to a new address."
  fi

  local -i moved=0
  storage_address_is_current "$addr" "$dns" || moved=1

  if [[ "$st" == "$STORAGE_SES_GOOD" ]] && (( ! moved )); then
    if (( refused > 0 )); then
      doc_warn "The Storage Box refused ${refused} login(s) in the last hour." \
        "The session is up again now. If this repeats: tmbox doctor --fix"
    else
      doc_pass "The Storage Box connection is up, to the address its name has now."
    fi
    return 0
  fi

  local why
  if (( moved )); then
    why="The Storage Box has moved: its name resolves to ${dns//,/, }, but the mount is still connected to ${addr}."
  elif [[ -z "$st" ]]; then
    why="There is no CIFS session to the Storage Box."
  else
    why="The CIFS session to the Storage Box is down (state ${st})."
  fi
  (( refused > 0 )) && why+=" It refused ${refused} login(s) in the last hour."

  if (( ! DOCTOR_FIX )); then
    doc_fail "$why" "Fix: tmbox doctor --fix; if writes stay stuck: tmbox restart"
    return 0
  fi

  (( fixed && moved )) && ui_item "With keyutils in place, the next reconnect resolves the name again."
  doctor_fix_credentials "$host" "$why"
}

# doctor_fix_credentials <host> <what-was-wrong>
#
# Probe with a separate mount first: if the box accepts the subaccount at its
# current address, the password is fine and the stuck session is the problem,
# which only a reconnect to the right host - or tmbox restart - cures. Only a
# definite refusal leads to a new password.
doctor_fix_credentials() {
  local host="$1" why="$2" probe
  ui_item "Checking that the Storage Box accepts the appliance's login…"
  probe="$(ssh_run "$host" "$(storage_probe_script)" 2>/dev/null)" || probe=""
  case "$probe" in
    *OK*)
      doc_fail "$why" \
        "The Storage Box accepts the appliance's login at its current address, so the stuck session is the problem. It reconnects by itself once it can resolve the name; if writes are still stuck in a few minutes: tmbox restart"
      return 0 ;;
    *REFUSED*) ;;
    *)
      doc_fail "$why" "Could not test the login from the appliance. If writes stay stuck: tmbox restart"
      return 0 ;;
  esac

  local box user token sub pw
  box="$(state_get box_id)"; user="$(state_get box_subaccount)"
  token="$(kc_get hetzner-token 2>/dev/null)" || token=""
  if [[ -z "$box" || -z "$user" || -z "$token" ]]; then
    doc_fail "The Storage Box refuses the appliance's login." \
      "No Storage Box, subaccount or API token is recorded on this Mac, so it cannot be given a new password here. In the Hetzner Console: reset the password of ${user:-the subaccount}, then put it in /etc/tmbox/cifs-creds on the appliance."
    return 0
  fi
  TMBOX_HCLOUD_TOKEN="$token"

  ui_item "The Storage Box refuses the login; giving the subaccount a new password…"
  pw="$(hb_password)"
  if ! sub="$(hb_subaccount_id "$box" "$user")" \
     || ! hb_subaccount_set_password "$box" "$sub" "$pw"; then
    doc_fail "The Storage Box refuses the appliance's login, and Hetzner did not accept a new password." \
      "The full exchange is in ${TMBOX_LOG_FILE}."
    return 0
  fi
  # This Mac's copy first: if the appliance step fails, the password Hetzner
  # now has is still on record and the next --fix can hand it over.
  kc_set subaccount-password "$pw" || true

  local out
  out="$(ssh_send_secret "$host" "$(storage_set_password_script)" "$pw" 2>/dev/null)" || out=""
  if [[ "$out" != *DONE* ]]; then
    doc_fail "The subaccount has a new password, but the appliance did not take it." \
      "It is saved in $(kc_path subaccount-password). Run tmbox doctor --fix again."
    return 0
  fi

  probe="$(ssh_run "$host" "$(storage_probe_script)" 2>/dev/null)" || probe=""
  if [[ "$probe" == *OK* ]]; then
    doc_pass "The Storage Box refused the old password; it has a new one and accepts it." \
      "The mount takes it at its next reconnect. If writes are still stuck in a few minutes: tmbox restart"
  else
    doc_fail "The subaccount has a new password and the Storage Box still refuses it." \
      "Ask Hetzner support whether ${user} is disabled. Then: tmbox restart"
  fi
}

# doctor_check_kernel <host> <report> - will the next boot have ZFS? (#36)
#
# unattended-upgrades installs kernels without headers unless the headers
# metapackage is there, and DKMS then skips them without a word. The appliance
# carries on fine on the kernel it booted with and fails only at the next
# reboot - which is usually the moment it is already in trouble.
doctor_check_kernel() {
  local host="$1" report="$2"
  if [[ -z "$report" ]]; then
    doc_warn "Could not read which kernel the appliance boots next."
    return 0
  fi
  local next zfs headers dpkg
  next="$(kv_field "$report" next)" || next=""
  zfs="$(kv_field "$report" zfs)" || zfs=""
  headers="$(kv_field "$report" headers)" || headers=""
  dpkg="$(kv_field "$report" dpkg)" || dpkg=ok

  if [[ "$zfs" == yes && "$headers" == yes && "$dpkg" == ok ]]; then
    doc_pass "The next boot has ZFS (kernel ${next})."
    return 0
  fi

  if (( DOCTOR_FIX )); then
    doctor_fix_packages "$host"
    return 0
  fi

  if [[ "$zfs" != yes ]]; then
    doc_fail "The next reboot will come up without ZFS: kernel ${next:-unknown} has no ZFS module." \
      "The pool would not import and the share would not come back. Fix: tmbox doctor --fix"
  elif [[ "$headers" != yes ]]; then
    doc_warn "Kernel updates will not get a ZFS module." \
      "The kernel headers metapackage is not installed, so the next kernel update leaves the appliance without ZFS at the following reboot. Fix: tmbox doctor --fix"
  else
    doc_warn "A package installation on the appliance was interrupted." \
      "Fix: tmbox doctor --fix, which finishes it"
  fi
}

# doctor_fix_packages <host> - keyutils, headers, and ZFS for the next kernel
#
# One remote run for both checks that need it; the second caller finds the
# work done. Building the module takes a few minutes on a CAX11.
typeset -gi DOCTOR_PACKAGES_FIXED=0
doctor_fix_packages() {
  local host="$1" out
  if (( DOCTOR_PACKAGES_FIXED )); then
    return 0
  fi
  ui_item "Installing keyutils and the kernel headers, and building ZFS for the next kernel - this can take a few minutes…"
  out="$(ssh_run "$host" "$(storage_packages_fix_script)" 2>/dev/null)" || out=""
  case "$out" in
    *DONE*)
      DOCTOR_PACKAGES_FIXED=1
      doc_pass "keyutils and the kernel headers are installed, and kernel ${out##* } has ZFS." ;;
    *NOMODULE*)
      doc_fail "The packages are installed, but ZFS did not build for kernel ${out##* }." \
        "Do not reboot the appliance until this is fixed. On the appliance: dkms status; dkms autoinstall -k ${out##* }"
      return 1 ;;
    *)
      doc_fail "Could not install the missing packages on the appliance." \
        "On the appliance: dpkg --configure -a; apt-get install keyutils linux-headers-\$(dpkg --print-architecture)"
      return 1 ;;
  esac
}

# doctor_check_watchdog <host> <report> - the appliance stops serving when stuck (#38)
#
# Missing or older than this tmbox's copy is a warning, and --fix installs it:
# it changes nothing until writes have been stuck for five minutes, and then
# only stops Samba, which cannot lose anything that could still be written.
doctor_check_watchdog() {
  local host="$1" report="$2" version timer held
  version="$(kv_field "$report" version)" || version=""
  timer="$(kv_field "$report" timer)" || timer=""
  held="$(kv_field "$report" held)" || held=""

  if [[ -n "$held" && "$held" != no ]]; then
    doc_fail "The appliance stopped serving the share at ${held}: writes stopped reaching the Storage Box." \
      "Its watchdog did this so Time Machine fails at once instead of hanging, and serves the share again by itself when writes flow. The checks above say why they stopped."
  fi

  if [[ "$version" == <-> ]] && (( version >= STORAGE_WATCHDOG_VERSION )) && [[ "$timer" == active ]]; then
    [[ -z "$held" || "$held" == no ]] && doc_pass "The appliance's watchdog is on."
    return 0
  fi

  if (( DOCTOR_FIX )); then
    local out; out="$(storage_watchdog_install "$host")" || out=""
    if [[ "$(kv_field "$out" timer 2>/dev/null)" == active ]]; then
      doc_pass "The appliance's watchdog is installed and on."
    else
      doc_fail "Could not install the appliance's watchdog." "The full exchange is in ${TMBOX_LOG_FILE}."
    fi
    return 0
  fi

  if [[ -z "$version" ]]; then
    doc_warn "The appliance has no watchdog." \
      "When writes stop reaching the Storage Box, Time Machine hangs on each attempt instead of failing at once. Fix: tmbox doctor --fix"
  else
    doc_warn "The appliance's watchdog is out of date or not running." "Fix: tmbox doctor --fix"
  fi
}

# doctor_check_watch - are failures like these put in front of anyone? (#38)
#
# Skipped when the agent itself is running: it would only report on itself.
doctor_check_watch() {
  (( DOCTOR_NOTIFY )) && return 0
  ui_blank
  ui_rule "Telling you"
  ui_blank

  if watch_is_on; then
    if (( DOCTOR_FIX )); then
      # Refresh the copy the agent runs, so it is this version.
      watch_on >/dev/null 2>&1
    fi
    doc_pass "This Mac checks the appliance every hour and tells you when something fails."
    return 0
  fi

  if (( DOCTOR_FIX )); then
    local err
    if err="$(watch_on 2>&1)"; then
      doc_pass "Background checks were off; this Mac now checks the appliance every hour."
    else
      doc_warn "Background checks are off and could not be turned on." "$err"
    fi
    return 0
  fi
  doc_warn "Nothing on this Mac checks the appliance in the background." \
    "When backups stop, Time Machine says so only after ten days. Fix: tmbox watch on"
}

# --- 4. Time Machine's own state --------------------------------------------

doctor_check_timemachine() {
  ui_blank
  ui_rule "Time Machine"
  ui_blank

  local share="tm-$(state_get mac_name)"
  local id; id="$(tm_destination_id "$share")"

  if [[ -z "$id" ]]; then
    doc_fail "Time Machine has no destination for this appliance." "Fix: tmbox setup"
    return 0
  fi

  # A destination recorded for a different appliance authenticates with the old
  # password and fails every backup with an error that blames the keychain.
  if [[ -n "$(state_get destination_server_id)" \
     && "$(state_get destination_server_id)" != "$(state_get server_id)" ]]; then
    doc_fail "The destination was set for an earlier appliance." \
             "Backups will fail with an authentication error. Fix: tmbox setup, then restart this Mac."
  else
    doc_pass "Time Machine has the right destination."
  fi

  local bundle; bundle="$(tm_bundle_path "$share" 2>/dev/null)" || bundle=""
  if [[ -z "$bundle" ]]; then
    ui_item "Encryption: not checked (needs administrator access, or no backup exists yet)."
  elif tm_bundle_is_encrypted "$bundle"; then
    doc_pass "Backups are encrypted by Time Machine."
  else
    doc_warn "Backups are NOT encrypted by Time Machine." \
      "This is the only layer nobody else can read, including us. System Settings → Time Machine."
  fi

  local latest rc=0
  latest="$(appliance_last_backup)" || rc=$?
  if (( rc == 3 )); then
    doc_pass "Last backup: $(status_backup_age "$latest"), before the change of transport." \
      "Time Machine has a new destination for the same share; its next backup continues this history."
  elif (( rc == 2 )) && [[ "$DOCTOR_APPLIANCE_LAST" == <-> ]]; then
    doctor_check_backup_seconds $(( $(date +%s) - DOCTOR_APPLIANCE_LAST )) \
      "$(date -r "$DOCTOR_APPLIANCE_LAST" '+%Y-%m-%d %H:%M'), as the share records it"
  elif (( rc == 2 )); then
    ui_item "Last backup: not checked - reading it needs Full Disk Access for $(fda_app_name)."
  elif [[ -z "$latest" ]]; then
    doc_warn "No backup to the appliance has completed yet."
  else
    doctor_check_backup_age "$latest"
  fi
}

# doctor_check_backup_age <path> - a last backup that is old is a fault (#35)
#
# It was reported as a pass at ten days old, on the day Time Machine itself
# said "No Backups for 10 Days". Two days is a warning - a Mac can be off for a
# weekend - and seven a failure, three days before Time Machine says anything.
typeset -gi DOCTOR_BACKUP_WARN_SECS=$(( 2 * 86400 ))
typeset -gi DOCTOR_BACKUP_FAIL_SECS=$(( 7 * 86400 ))
doctor_check_backup_age() {
  local latest="$1" age
  age="$(status_backup_seconds "$latest")" || age=""
  doctor_check_backup_seconds "$age" "$(status_backup_age "$latest")"
}

# doctor_check_backup_seconds <age-seconds|""> <how to show it>
doctor_check_backup_seconds() {
  local age="$1" shown="$2"
  if [[ "$age" != <-> ]] || (( age < DOCTOR_BACKUP_WARN_SECS )); then
    doc_pass "Last backup: ${shown}"
  elif tm_running "$(state_get destination_id)"; then
    # Old, but being made good right now: a warning, so the background agent
    # does not put up a dialog about a problem that is already going away.
    # Seen live: the first backup after #35's outage.
    doc_warn "No completed backup for $(doctor_duration "$age"); one to the appliance is running now." \
      "This clears when it completes. tmbox status shows how it is getting on."
  elif (( age < DOCTOR_BACKUP_FAIL_SECS )); then
    doc_warn "Last backup: ${shown}" \
      "If this Mac has been on and connected, the checks above say what is in the way."
  else
    doc_fail "No backup for $(doctor_duration "$age"); the last was ${shown}." \
      "Backups have stopped. If nothing above failed, start one and watch it: sudo tmutil startbackup --block --destination $(state_get destination_id)"
  fi
}

# --- the verdict ------------------------------------------------------------

doctor_summary() {
  ui_blank
  ui_rule "Verdict"
  ui_blank

  if (( DOCTOR_FAILED > 0 )); then
    ui_bad "${DOCTOR_FAILED} problem(s) need attention."
    (( DOCTOR_WARNED > 0 )) && ui_warn "${DOCTOR_WARNED} thing(s) worth knowing about."
    (( DOCTOR_FIX )) || ui_say "Some of these can be repaired automatically: tmbox doctor --fix"
    return 1
  fi

  if (( DOCTOR_WARNED > 0 )); then
    ui_warn "${DOCTOR_WARNED} thing(s) worth knowing about, nothing broken."
    return 2
  fi

  ui_ok "Everything checks out."
  return 0
}
