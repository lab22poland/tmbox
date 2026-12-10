#!/bin/zsh
#
# tmbox status - what the appliance is doing, in one screen.
#
# The everyday command. It answers the four questions a person actually has -
# is it working, is a backup running, how full is it, what is it costing - and
# nothing else. Anything that requires a judgement about whether something is
# *wrong* belongs in `tmbox doctor`.
#
# **Read-only, and it never changes anything.** Someone running this is usually
# worried; a command that repairs things while reporting on them makes the next
# question unanswerable.
#
# It also works when the appliance is unreachable, because that is exactly when
# it will be run. Everything remote is attempted once, briefly, and its absence
# is reported as a fact rather than as an error.

cmd_status() {
  ui_banner "tmbox status" "$(state_get mac_name) → $(state_get server_ip)"

  if ! state_has server_id && ! state_has box_id; then
    ui_warn "This Mac has no appliance recorded."
    ui_say "Run 'tmbox setup' to build one."
    return 3
  fi

  status_backup
  status_destination
  status_tunnel
  status_appliance
  status_cost

  ui_blank
  ui_dim "Something look wrong? Run: tmbox doctor"
}

# --- the backup itself ------------------------------------------------------

status_backup() {
  ui_rule "Backups"
  ui_blank

  # Only backups to the appliance count; see tm_running for why (#7).
  local dest; dest="$(state_get destination_id)"
  if tm_running "$dest"; then
    local phase; phase="$(tm_phase)"
    local pct;   pct="$(tm_percent)"
    ui_ok "A backup is running."
    ui_progress "$pct" 100 "${phase:-working}"
  elif tm_running_elsewhere "$dest"; then
    ui_item "No backup to the appliance is running; Time Machine is backing up to another destination."
  else
    ui_item "No backup is running."
  fi

  local latest rc=0
  latest="$(appliance_last_backup)" || rc=$?
  if (( rc == 0 )) && [[ -n "$latest" ]]; then
    ui_kv "Last backup" "$(status_backup_age "$latest")"
  elif (( rc == 3 )); then
    ui_kv "Last backup" "$(status_backup_age "$latest"), before the change of transport"
  elif (( rc == 2 )); then
    ui_kv "Last backup" "not readable without Full Disk Access for $(fda_app_name)"
  else
    ui_kv "Last backup" "none yet"
  fi
}

# status_backup_seconds <path> - how long ago that backup was taken, or status 1
status_backup_seconds() {
  local stamp="${${1:t}%%.*}" taken
  [[ "$stamp" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}$ ]] || return 1
  taken="$(date -j -f '%Y-%m-%d-%H%M%S' "$stamp" '+%s' 2>/dev/null)" || return 1
  [[ "$taken" == <-> ]] || return 1
  print -rn -- $(( $(date '+%s') - taken ))
}

# status_backup_age <path> - "2026-09-19 07:38 (3 hours ago)"
#
# The timestamp is in the path rather than in the file's metadata, because the
# path is what Time Machine treats as authoritative and the mtime of a
# directory on a network destination is not dependable.
status_backup_age() {
  # Not named `path`: that is $PATH in zsh, and declaring it local replaces the
  # command search path for the rest of the function.
  local leaf="${1:t}"
  # 2026-09-19-073758.backup, or the same without a suffix.
  local stamp="${leaf%%.*}"
  if [[ ! "$stamp" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{6}$ ]]; then
    print -rn -- "$leaf"
    return 0
  fi

  local pretty="${stamp[1,10]} ${stamp[12,13]}:${stamp[14,15]}"
  # `then` is a reserved word, so the timestamp gets a duller name.
  local -i taken now age
  taken="$(date -j -f '%Y-%m-%d-%H%M%S' "$stamp" '+%s' 2>/dev/null)" || {
    print -rn -- "$pretty"; return 0
  }
  now="$(date '+%s')"
  (( age = now - taken ))

  local ago
  if   (( age < 90 ));    then ago="just now"
  elif (( age < 120 ));   then ago="a minute ago"
  elif (( age < 5400 ));  then ago="$(( age / 60 )) minutes ago"
  elif (( age < 172800 )); then ago="$(( age / 3600 )) hours ago"
  else                         ago="$(( age / 86400 )) days ago"
  fi
  print -rn -- "${pretty} (${ago})"
}

# --- the destination --------------------------------------------------------

status_destination() {
  local share="tm-$(state_get mac_name)"
  local id; id="$(tm_destination_id "$share")"

  ui_blank
  if [[ -z "$id" ]]; then
    ui_warn "Time Machine has no destination for this appliance."
    ui_say "Run 'tmbox setup' to add it again."
    return 0
  fi

  local mp; mp="$(tm_destination_mountpoint "$share")" || mp=""
  if [[ -n "$mp" ]]; then
    ui_kv "Destination" "mounted"
  else
    # Not a fault. macOS mounts a network destination only while it is using
    # it, so "not mounted" is the resting state between backups.
    ui_kv "Destination" "not mounted (normal between backups)"
  fi

  status_encryption "$share"
}

# status_encryption <share>
#
# tm_bundle_is_encrypted answers with its exit status - 0 encrypted, 1 not,
# 2 no such bundle - and takes the sparsebundle's path rather than the share
# name. Finding that path needs root, because the destination is mounted under
# /Volumes/.timemachine, which is root-only. Without root the honest answer is
# "not checked", and saying so beats implying the backups are unencrypted.
status_encryption() {
  local share="$1" bundle
  bundle="$(tm_bundle_path "$share" 2>/dev/null)" || bundle=""

  if [[ -z "$bundle" ]]; then
    ui_item "Encryption: not checked (needs administrator access, or no backup exists yet)."
    return 0
  fi

  if tm_bundle_is_encrypted "$bundle"; then
    ui_ok "Backups are encrypted by Time Machine."
  else
    ui_warn "Backups are NOT encrypted by Time Machine."
    ui_say  "That is the only layer nobody else can read, including us. Turn it on in System Settings → Time Machine."
  fi
}

# --- the tunnel -------------------------------------------------------------

status_tunnel() {
  ui_blank
  case "$(transport_kind)" in
    wireguard) status_wireguard; return 0 ;;
    tailscale) status_tailscale; return 0 ;;
  esac

  if [[ ! -f "$TMBOX_TUNNEL_PLIST" ]]; then
    ui_warn "The tunnel is not installed."
    return 0
  fi

  # Two questions, because they have different answers and different fixes.
  if tunnel_listening; then
    ui_ok "Tunnel up - the appliance's Samba answered."
  elif tunnel_port_open; then
    ui_bad "Tunnel down - the port is bound but the appliance is not answering."
    ui_say "The appliance may be off, locked, or unreachable. Try: tmbox unlock"
  else
    ui_bad "Tunnel down - the daemon is not holding the port."
    ui_say "Try: tmbox tunnel restart"
  fi
}

# status_wireguard - the same question through WireGuard (#22)
status_wireguard() {
  if smb_probe "$TMBOX_WG_APPLIANCE"; then
    ui_ok "WireGuard up - the appliance's Samba answered."
    return 0
  fi
  if [[ "$(state_get wireguard_client)" == app ]]; then
    ui_bad "WireGuard down - nothing answers at ${TMBOX_WG_APPLIANCE}."
    ui_say "Is the tmbox tunnel active in the WireGuard app? On-Demand keeps it up."
  elif ! launchd_is_loaded "$TMBOX_WG_LABEL"; then
    ui_bad "WireGuard down - the tunnel's daemon is not running."
    ui_say "Try: tmbox tunnel restart"
  else
    ui_bad "WireGuard down - the tunnel is running but the appliance is not answering through it."
    ui_say "The appliance may be off, locked, or unreachable. tmbox doctor says which."
  fi
}

# status_tailscale - and through Tailscale
status_tailscale() {
  local ip; ip="$(state_get tailscale_ip)"
  if [[ -n "$ip" ]] && smb_probe "$ip"; then
    local peer; peer="$(ts_peer "$ip" 2>/dev/null)"
    case "$peer" in
      direct*) ui_ok "Tailscale up, direct - the appliance's Samba answered." ;;
      relay*)  ui_ok "Tailscale up, through a relay (${peer#relay }) - the appliance's Samba answered." ;;
      *)       ui_ok "Tailscale up - the appliance's Samba answered." ;;
    esac
    return 0
  fi
  local want have
  want="$(state_get tailscale_tailnet)"
  have="$(ts_field '.CurrentTailnet.Name' 2>/dev/null)"
  if [[ -n "$want" && -n "$have" && "$want" != "$have" ]]; then
    ui_bad "Tailscale is on the tailnet ${have}; the appliance is on ${want}."
    ui_say "Switch back in the Tailscale menu. Backups fail until then."
    return 0
  fi
  ui_bad "Tailscale down - nothing answers at ${ip:-the appliance's tailnet address}."
  ui_say "Is Tailscale on, and on the tailnet the appliance joined? tmbox doctor checks both."
}

# --- the appliance ----------------------------------------------------------
#
# One SSH round trip for everything, because each one costs a second or two on
# a WAN link and a status screen that takes ten seconds gets run less often.

status_appliance() {
  local host; host="$(appliance_host)"
  [[ -n "$host" ]] || return 0

  ui_blank
  local out
  if ! out="$(ssh_run "$host" "$(status_remote_script)" 2>/dev/null)"; then
    ui_warn "The appliance did not answer on ssh."
    ui_say "It may be off, or your address may have changed - tmbox doctor checks that."
    return 0
  fi

  local keystatus pool used quota shaper
  keystatus="$(print -r -- "$out" | sed -n '1p')"
  pool="$(print -r -- "$out"      | sed -n '2p')"
  used="$(print -r -- "$out"      | sed -n '3p')"
  quota="$(print -r -- "$out"     | sed -n '4p')"
  shaper="$(print -r -- "$out"    | sed -n '5p')"

  case "$keystatus" in
    available) ;;
    *) ui_bad "The appliance is locked - it is not serving the share."
       ui_say "Run: tmbox unlock" ;;
  esac

  [[ -n "$pool" ]] && ui_kv "Pool" "$pool"
  if [[ -n "$used" && -n "$quota" ]]; then
    ui_kv "Used" "${used} of ${quota}"
  fi
  local limit; limit="$(uplink_field "$shaper" active)" || limit=off
  ui_kv "Upload limit" "$(uplink_fmt "$limit")"
}

# status_remote_script - five facts, one line each, in a fixed order
#
# Fixed order rather than key=value because the reader above is positional and
# a missing value must still occupy its line. `echo` on failure keeps the line
# count right when a command is absent.
status_remote_script() {
  local mac; mac="$(state_get mac_name)"
  print -r -- "zfs get -H -o value keystatus tank/tm 2>/dev/null || echo unknown
zpool list -H -o health tank 2>/dev/null || echo unknown
zfs get -H -o value used tank/tm/${mac} 2>/dev/null || echo ''
zfs get -H -o value refquota tank/tm/${mac} 2>/dev/null || echo ''
${UPLINK_SHAPER} show 2>/dev/null || echo ''"
}

# --- what it costs ----------------------------------------------------------

#
# Read live, from what exists, every time (#29). The figure setup recorded is
# right on the day of the install and goes stale without saying so: Hetzner
# changed its prices in June 2026, and the Console offers "Rescale" on both the
# server and the Storage Box. The breakdown is shown because the Console never
# shows the total - the primary IPv4 is billed apart from the server, so its
# server page and its Storage Box page add up to 0.50 less than this does.
#
# Still read-only: a changed price is reported, not written back over the
# recorded one. And still fast when things are down, which is when status is
# run: one attempt per request and a short timeout, then the recorded figure.

typeset -g STATUS_COST_SERVER="" STATUS_COST_SERVER_TYPE=""
typeset -g STATUS_COST_BOX=""    STATUS_COST_BOX_TYPE=""
typeset -g STATUS_COST_IPV4=""

status_cost() {
  local recorded; recorded="$(state_get monthly_eur)"

  if ! status_cost_read; then
    [[ -n "$recorded" ]] || return 0
    ui_blank
    ui_kv "Cost" "about EUR ${recorded} / month, net"
    ui_kv ""     "${C_MUTED}at setup; current prices not readable${C_RESET}"
    return 0
  fi

  local -F total=$(( STATUS_COST_SERVER + STATUS_COST_BOX + ${STATUS_COST_IPV4:-0} ))
  local now; now="$(printf '%.2f' $total)"

  local parts
  parts="$(printf 'server %s %.2f' "${(U)STATUS_COST_SERVER_TYPE}" $STATUS_COST_SERVER)"
  [[ -n "$STATUS_COST_IPV4" ]] && parts+="$(printf ' · IPv4 %.2f' $STATUS_COST_IPV4)"
  parts+="$(printf ' · Storage Box %s %.2f' "${(U)STATUS_COST_BOX_TYPE}" $STATUS_COST_BOX)"

  ui_blank
  ui_kv "Cost" "EUR ${now} / month, net"
  ui_kv ""     "${C_MUTED}${parts}${C_RESET}"
  if [[ -n "$recorded" && "$recorded" != "$now" ]]; then
    ui_kv ""   "${C_MUTED}EUR ${recorded} when it was set up${C_RESET}"
  fi
}

# status_cost_read - fill STATUS_COST_*, or return 1 having shown nothing
#
# Three requests: the server and the Storage Box each carry their own type with
# its prices, so a rescale is priced as what it became; the IPv4 is only in
# /pricing. Prices are for the location each resource is actually in. Globals
# rather than stdout, because http_request sets its results in the caller's
# shell and a $( ) would discard them.
status_cost_read() {
  STATUS_COST_SERVER="" STATUS_COST_SERVER_TYPE=""
  STATUS_COST_BOX=""    STATUS_COST_BOX_TYPE=""
  STATUS_COST_IPV4=""

  local server_id box_id
  server_id="$(state_get server_id)"
  box_id="$(state_get box_id)"
  [[ -n "$server_id" && -n "$box_id" ]] || return 1

  local TMBOX_HCLOUD_TOKEN
  TMBOX_HCLOUD_TOKEN="$(kc_get hetzner-token 2>/dev/null)" || return 1
  [[ -n "$TMBOX_HCLOUD_TOKEN" ]] || return 1
  http_init || return 1

  local -i HTTP_MAX_ATTEMPTS=1 HTTP_CONNECT_TIMEOUT=5 HTTP_MAX_TIME=10

  local type where
  hc GET "/servers/${server_id}" || return 1
  type="$(print -r -- "$HTTP_BODY" | jq -c '.server.server_type // empty' 2>/dev/null)"
  where="$(print -r -- "$HTTP_BODY" | jq -r \
    '.server.location.name // .server.datacenter.location.name // empty' 2>/dev/null)"
  [[ -n "$where" ]] || where="$(state_get region)"
  STATUS_COST_SERVER_TYPE="$(print -r -- "$type" | jq -r '.name // empty' 2>/dev/null)"
  STATUS_COST_SERVER="$(hc_type_price "$type" "$where")"

  if state_has primary_ip_id; then
    hc GET "/pricing" || return 1
    STATUS_COST_IPV4="$(hc_pricing_ipv4 "$HTTP_BODY" "$where")"
    [[ -n "$STATUS_COST_IPV4" ]] || return 1
  fi

  hb GET "/storage_boxes/${box_id}" || return 1
  type="$(print -r -- "$HTTP_BODY" | jq -c '.storage_box.storage_box_type // empty' 2>/dev/null)"
  where="$(print -r -- "$HTTP_BODY" | jq -r '.storage_box.location.name // empty' 2>/dev/null)"
  [[ -n "$where" ]] || where="$(state_get region)"
  STATUS_COST_BOX_TYPE="$(print -r -- "$type" | jq -r '.name // empty' 2>/dev/null)"
  STATUS_COST_BOX="$(hc_type_price "$type" "$where")"

  [[ -n "$STATUS_COST_SERVER" && -n "$STATUS_COST_BOX" ]]
}
