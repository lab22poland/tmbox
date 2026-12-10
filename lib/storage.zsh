#!/bin/zsh
#
# The appliance's hold on the Storage Box, and on the kernel that holds it.
#
# Everything here exists because of one outage (#35, #36). Hetzner moved a
# Storage Box to another host. The kernel's CIFS client re-resolves the box's
# name on every reconnect, but only through the dns_resolver key upcall, and
# that needs `keyutils`, which Hetzner's Debian image does not install - so the
# client kept reconnecting to the old host, which refused the login, for ten
# days. The mount is hard, deliberately (see the mount check in doctor), so
# every write waited, the pool waited behind them, and Time Machine failed
# every backup with a write timeout. Reads still came from cache: Samba
# answered, the pool said ONLINE, and every check doctor had stayed green.
#
# The reboot that ended it then came up without ZFS, because the kernel it
# booted had been installed by unattended-upgrades without headers, so DKMS had
# never built the module for it.
#
# So this file answers three questions doctor did not ask:
#
#   - do writes still reach the Storage Box?        (the age of the open txg)
#   - is the CIFS session up, and to the right host? (DebugData against DNS)
#   - will the next boot have ZFS?                   (modinfo for that kernel)
#
# and carries the remote halves of what `doctor --fix` and `tmbox restart` do
# about the answers.

# How long the open transaction group may stay open before writes count as
# stuck. ZFS closes one every five seconds (zfs_txg_timeout) even on an idle
# pool - measured on the appliance: a new txg every 5.12 s with nothing
# written - so anything near this figure is far outside normal.
typeset -gi STORAGE_TXG_STUCK_SECS=120

# The kernel's ses_status_enum: SES_NEW, SES_GOOD, SES_EXITING, SES_NEED_RECON,
# SES_IN_SETUP. DebugData prints the number. Only SES_GOOD is a session that is
# carrying I/O; the stuck appliance showed 3.
typeset -g STORAGE_SES_GOOD=1

# ip_canon <address> - one spelling per address, so two can be compared
#
# The kernel prints IPv6 addresses in DebugData fully expanded
# (2a01:04f8:bacc:0002:0200:0000:0000:0e1b) and getent prints them compressed
# (2a01:4f8:bacc:2:200::e1b). Comparing the strings would report every healthy
# mount as pointing at the wrong host. IPv4 passes through unchanged. Brackets
# and a zone suffix are dropped. Status 1, and the input echoed back, for
# something that is not an address.
ip_canon() {
  local a="${1#\[}"
  a="${a%\]}"
  a="${a%%\%*}"
  if [[ "$a" != *:* ]]; then
    print -rn -- "$a"
    return 0
  fi
  a="${(L)a}"

  local -a groups=()
  if [[ "$a" == *::* ]]; then
    local head="${a%%::*}" tail="${a#*::}"
    local -a h=() t=() z=()
    [[ -n "$head" ]] && h=( "${(@s.:.)head}" )
    [[ -n "$tail" ]] && t=( "${(@s.:.)tail}" )
    local -i fill=$(( 8 - ${#h} - ${#t} ))
    (( fill >= 1 )) || { print -rn -- "$a"; return 1 }
    repeat $fill z+=( 0 )
    groups=( $h $z $t )
  else
    groups=( "${(@s.:.)a}" )
  fi

  (( ${#groups} == 8 )) || { print -rn -- "$a"; return 1 }
  local g out=""
  for g in $groups; do
    [[ "$g" =~ ^[0-9a-f]{1,4}$ ]] || { print -rn -- "$a"; return 1 }
    out+="${(l:4::0:)g}:"
  done
  print -rn -- "${out%:}"
}

# kv_field <report> <key> - the value of key=value in a one-line report
#
# Status 1 when the key is absent, so "absent" and "empty" stay different: a
# report from an older appliance script has no such word at all.
kv_field() {
  local report="$1" key="$2" word
  for word in ${=report}; do
    if [[ "$word" == "${key}="* ]]; then
      print -rn -- "${word#*=}"
      return 0
    fi
  done
  return 1
}

# storage_address_is_current <session-address> <comma-separated-dns-addresses>
#
# True when the address the CIFS session uses is one the box's name resolves
# to now. An empty DNS answer proves nothing either way, so it counts as current;
# the check that matters is a definite answer that does not include it.
storage_address_is_current() {
  local session="$1" dns="$2" a want
  [[ -n "$session" && -n "$dns" ]] || return 0
  want="$(ip_canon "$session")"
  for a in ${(s:,:)dns}; do
    [[ "$(ip_canon "$a")" == "$want" ]] && return 0
  done
  return 1
}

# --- the facts, as lines of doctor's remote script ---------------------------
#
# Each is one line of shell and prints exactly one line, whatever fails: doctor
# reads its facts by position. They are kept in quoted heredocs so that the awk
# and sed programs reach the appliance exactly as written here.

# storage_txg_fact - seconds since the open transaction group was born
storage_txg_fact() {
  cat <<'EOF'
awk -v up="$(cut -d' ' -f1 /proc/uptime 2>/dev/null)" '$3 == "O" { b = $2 } END { if (b != "" && up != "") printf "%d\n", up - b / 1e9; else print "" }' /proc/spl/kstat/zfs/tank/txgs 2>/dev/null || echo ''
EOF
}

# storage_cifs_fact - the CIFS session, the name's addresses, recent refusals,
# and whether the kernel can resolve names at all
storage_cifs_fact() {
  cat <<'EOF'
s=$(systemctl show -p What --value mnt-sbox.mount 2>/dev/null); h=${s#//}; h=${h%%/*}; d=/proc/fs/cifs/DebugData; printf 'status=%s addr=%s dns=%s refused=%s upcall=%s\n' "$(sed -n 's/.*Session Status: *\([0-9]*\).*/\1/p' $d 2>/dev/null | head -1)" "$(sed -n 's/.*Address: *\([^ ]*\).*/\1/p' $d 2>/dev/null | head -1)" "$( [ -n "$h" ] && getent ahosts "$h" 2>/dev/null | awk '{ print $1 }' | sort -u | paste -sd, - )" "$(journalctl -k --since -1h --no-pager 2>/dev/null | grep -cE 'STATUS_LOGON_FAILURE|STATUS_ACCOUNT_DISABLED')" "$( { command -v request-key && { [ -x /usr/sbin/key.dns_resolver ] || [ -x /sbin/key.dns_resolver ]; }; } >/dev/null 2>&1 && echo yes || echo no)"
EOF
}

# storage_kernel_fact - the kernel the next boot picks, and whether it has ZFS
#
# GRUB's default on Debian is the newest installed kernel, which is what
# `linux-version sort | tail -1` names.
storage_kernel_fact() {
  cat <<'EOF'
k=$(linux-version list 2>/dev/null | linux-version sort 2>/dev/null | tail -1); z=no; [ -n "$k" ] && modinfo -k "$k" zfs >/dev/null 2>&1 && z=yes; hd=no; [ "$(dpkg-query -W -f='${Status}' "linux-headers-$(dpkg --print-architecture 2>/dev/null)" 2>/dev/null)" = "install ok installed" ] && hd=yes; au=ok; [ -n "$(dpkg --audit 2>/dev/null)" ] && au=interrupted; echo "next=${k:-unknown} running=$(uname -r) zfs=$z headers=$hd dpkg=$au"
EOF
}

# --- the repairs, run on the appliance ---------------------------------------

# storage_packages_fix_script - keyutils, the headers metapackage, and ZFS for
# the kernel the next boot will use. Prints "DONE <kernel>", "NOMODULE
# <kernel>" or "FAILED".
#
# All three are safe to do unasked: they add packages Debian would have
# installed with recommends on, and build a module for a kernel that is not
# running. An interrupted dpkg is finished first, because apt refuses to do
# anything else until it is - which is the state the stuck appliance was in.
storage_packages_fix_script() {
  cat <<'EOF'
export DEBIAN_FRONTEND=noninteractive
o="-o DPkg::Lock::Timeout=300"
dpkg --configure -a >/dev/null 2>&1 || true
apt-get $o update -qq >/dev/null 2>&1 || true
apt-get $o install -y -qq keyutils "linux-headers-$(dpkg --print-architecture)" >/dev/null 2>&1 || { echo FAILED; exit 0; }
k=$(linux-version list | linux-version sort | tail -1)
if ! modinfo -k "$k" zfs >/dev/null 2>&1; then
  apt-get $o install -y -qq "linux-headers-$k" >/dev/null 2>&1 || true
  dkms autoinstall -k "$k" >/dev/null 2>&1 || true
fi
if modinfo -k "$k" zfs >/dev/null 2>&1; then echo "DONE $k"; else echo "NOMODULE $k"; fi
EOF
}

# storage_probe_script - does the Storage Box accept the subaccount's
# credentials now? Prints OK, REFUSED or FAILED.
#
# A second, separate mount: read-only, soft, and with its own connection
# (nosharesock), so it neither shares the stuck session nor can block on it.
# It goes wherever the name resolves now, which is the question - the stuck
# mount may still be talking to a host the box has left.
storage_probe_script() {
  cat <<'EOF'
s=$(systemctl show -p What --value mnt-sbox.mount 2>/dev/null); d=$(mktemp -d) || { echo FAILED; exit 0; }
if out=$(timeout 60 mount -t cifs "$s" "$d" -o credentials=/etc/tmbox/cifs-creds,vers=3.1.1,seal,soft,ro,nosharesock 2>&1); then umount "$d" 2>/dev/null; echo OK
elif printf '%s' "$out" | grep -q 'error(13)'; then echo REFUSED
else echo FAILED; fi
rmdir "$d" 2>/dev/null || true
EOF
}

# storage_set_password_script - the new subaccount password, from stdin, into
# the credentials file and the live mount. Prints DONE.
#
# ssh_send_secret sends the secret without a trailing newline, so `read` meets
# end-of-file and returns 1 although it read the whole value; under `set -e`
# that ended the script before it wrote anything. The `||` keeps a value read
# that way and still stops on a truly empty stdin.
#
# The password travels on stdin and into the file; the remount reads it from
# there, so it is on no command line. The remount is what the kernel (6.9 and
# later) offers for exactly this: a session that lost its password takes the
# new one at its next reconnect.
storage_set_password_script() {
  cat <<'EOF'
set -e
IFS= read -r p || [ -n "$p" ]
f=/etc/tmbox/cifs-creds
umask 077
{ grep -v '^password=' "$f"; printf 'password=%s\n' "$p"; } > "$f.new"
mv "$f.new" "$f"
mount -o remount,credentials="$f" /mnt/sbox >/dev/null 2>&1 || true
echo DONE
EOF
}

# --- the watchdog on the appliance (#38) --------------------------------------
#
# appliance/watchdog.sh stops Samba while writes cannot reach the Storage Box,
# so Time Machine fails at once instead of hanging for an hour per attempt. It
# is sent from here rather than only by the bootstrap, so appliances built
# before it get it from doctor --fix, and an older copy is replaced.

typeset -g STORAGE_WATCHDOG=/usr/local/sbin/tmbox-watchdog
typeset -gi STORAGE_WATCHDOG_VERSION=1

# storage_watchdog_source - the appliance half, embedded or from the checkout
storage_watchdog_source() {
  if (( ${+TMBOX_WATCHDOG_B64} )) && [[ -n "$TMBOX_WATCHDOG_B64" ]]; then
    print -rn -- "$TMBOX_WATCHDOG_B64" | base64 -d
    return 0
  fi
  local src="${TMBOX_ROOT:-}/appliance/watchdog.sh"
  [[ -f "$src" ]] || return 1
  cat -- "$src"
}

# storage_watchdog_install <host> - install or update it; prints its report
storage_watchdog_install() {
  local host="$1" src
  src="$(storage_watchdog_source)" || return 1
  ssh_put_data "$host" "$src" "$STORAGE_WATCHDOG" 0755 >/dev/null 2>&1 || return 1
  ssh_run "$host" "$STORAGE_WATCHDOG install" 2>/dev/null
}

# storage_watchdog_fact - its report, one line, empty when it is not installed
storage_watchdog_fact() {
  print -r -- "${STORAGE_WATCHDOG} show 2>/dev/null || echo ''"
}

# storage_lastbackup_fact <mac-name> - the newest completed backup, as epoch
#
# Read from the share itself: Time Machine records each completed backup in
# com.apple.TimeMachine.SnapshotHistory.plist inside the sparsebundle. This is
# what doctor uses when this Mac cannot read Time Machine's own record, which
# needs Full Disk Access - and the background agent never has it (#38). Bounded
# by `timeout`, because a read from a stuck pool can wait like a write.
storage_lastbackup_fact() {
  print -r -- "d=\$(timeout 10 sh -c 'cat /srv/tm/${1}/*.sparsebundle/com.apple.TimeMachine.SnapshotHistory.plist' 2>/dev/null | grep -oE '<date>[^<]+</date>' | sed 's/<[^>]*>//g' | sort | tail -1); if [ -n \"\$d\" ]; then date -u -d \"\$d\" +%s 2>/dev/null || echo ''; else echo ''; fi"
}
