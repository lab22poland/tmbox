#!/bin/zsh
#
# lib/storage.zsh, the doctor checks built on it, and tmbox restart (#35, #36).
#
# The facts are shell that runs on the appliance, so lint never sees inside
# them. They are run here, under bash, against fixtures captured from the
# appliance that was stuck for ten days and from the same appliance healthy -
# with the commands a Mac does not have replaced by functions.

source "$TMBOX_ROOT/lib/answers.zsh"
source "$TMBOX_ROOT/lib/log.zsh"
source "$TMBOX_ROOT/lib/ui.zsh"
source "$TMBOX_ROOT/lib/json.zsh"
source "$TMBOX_ROOT/lib/http.zsh"
source "$TMBOX_ROOT/lib/state.zsh"
source "$TMBOX_ROOT/lib/secrets.zsh"
source "$TMBOX_ROOT/lib/sshx.zsh"
source "$TMBOX_ROOT/lib/macos.zsh"
source "$TMBOX_ROOT/lib/transport.zsh"
source "$TMBOX_ROOT/lib/uplink.zsh"
source "$TMBOX_ROOT/lib/hcloud.zsh"
source "$TMBOX_ROOT/lib/hbox.zsh"
source "$TMBOX_ROOT/lib/storage.zsh"
source "$TMBOX_ROOT/lib/watch.zsh"
source "$TMBOX_ROOT/cmd/tunnel.zsh"
source "$TMBOX_ROOT/cmd/transport.zsh"
source "$TMBOX_ROOT/cmd/status.zsh"
source "$TMBOX_ROOT/cmd/doctor.zsh"
source "$TMBOX_ROOT/cmd/unlock.zsh"
source "$TMBOX_ROOT/cmd/restart.zsh"

ui_init --no-tty-ok
exec {TMBOX_UI_FD}>/dev/null

typeset -g FX="$TMBOX_ROOT/test/fixtures"

_reset() { DOCTOR_FAILED=0; DOCTOR_WARNED=0; DOCTOR_FIX=0; DOCTOR_PACKAGES_FIXED=0; DOCTOR_FAILURES=() }

# The mocks below are called inside command substitutions, so anything they
# record has to outlive the subshell: a file, read back by _calls.
typeset -g CALLS_FILE="$HOME/storage-calls"
_call()  { print -r -- "$1" >> "$CALLS_FILE" }
_calls() { [[ -f "$CALLS_FILE" ]] && print -r -- ${(f)"$(<"$CALLS_FILE")"} }
_count() { [[ -f "$CALLS_FILE" ]] && grep -c -x -- "$1" "$CALLS_FILE" || print 0 }
_calls_reset() { rm -f -- "$CALLS_FILE" }

# _run_fact <fact-text> [debugdata] [txgs] [uptime] - one fact, under bash,
# against fixtures. The appliance's paths are swapped for the fixtures', and
# the Debian-only commands are functions with canned answers.
_run_fact() {
  local fact="$1" dd="${2:-/nonexistent}" txgs="${3:-/nonexistent}" up="${4:-/nonexistent}"
  fact="${fact//\/proc\/fs\/cifs\/DebugData/$dd}"
  fact="${fact//\/proc\/spl\/kstat\/zfs\/tank\/txgs/$txgs}"
  fact="${fact//\/proc\/uptime/$up}"
  /bin/bash -c "
systemctl() { echo //u100000-sub1.your-storagebox.de/u100000-sub1; }
getent() { printf '%s STREAM %s\n%s DGRAM\n%s STREAM\n' 2a01:4f8:bacc:2:200::e1b \"\$2\" 2a01:4f8:bacc:2:200::e1b 91.98.246.27; }
journalctl() { printf 'CIFS: Status code returned 0xc000006d STATUS_LOGON_FAILURE\n%.0s' 1 2 3; }
linux-version() { if [ \"\$1\" = list ]; then printf '6.12.107+deb13-arm64\n6.12.121+deb13-arm64\n'; else sort -V; fi; }
modinfo() { [ \"\$2\" = \"\${TEST_ZFS_FOR:-6.12.121+deb13-arm64}\" ]; }
dpkg-query() { [ -n \"\${TEST_HEADERS:-}\" ] && printf 'install ok installed'; }
dpkg() { case \"\$1\" in --print-architecture) echo arm64 ;; --audit) printf '%s' \"\${TEST_AUDIT:-}\" ;; esac; }
$fact"
}

# --- addresses ---------------------------------------------------------------

test_the_kernels_spelling_and_dns_spelling_of_one_address_compare_equal() {
  # The whole check rests on this: DebugData prints every group in full,
  # getent compresses. Compared as strings, every healthy mount looks moved.
  assert_eq "$(ip_canon 2a01:04f8:bacc:0002:0200:0000:0000:0e1b)" \
            "$(ip_canon 2a01:4f8:bacc:2:200::e1b)" "the address the stuck appliance moved to"
  assert_eq "2a01:04f8:bacc:0002:0200:0000:0000:0e1b" "$(ip_canon 2A01:4F8:BACC:2:200::E1B)" "case does not matter"
  assert_eq "0000:0000:0000:0000:0000:0000:0000:0001" "$(ip_canon ::1)" "a leading ::"
  assert_eq "fe80:0000:0000:0000:0000:0000:0000:0000" "$(ip_canon fe80::)" "a trailing ::"
  assert_eq "fe80:0000:0000:0000:0000:0000:0000:0001" "$(ip_canon '[fe80::1%eth0]')" "brackets and a zone"
  assert_eq "91.98.246.27" "$(ip_canon 91.98.246.27)" "IPv4 passes through"
  assert_status 1 ip_canon "1::2::3"
}

test_the_old_host_is_not_current_and_the_new_one_is() {
  local dns="2a01:4f8:bacc:2:200::e1b,91.98.246.27"
  assert_status 1 storage_address_is_current 2a01:04f8:bacc:0002:0200:0000:0000:0826 "$dns"
  assert_status 0 storage_address_is_current 2a01:04f8:bacc:0002:0200:0000:0000:0e1b "$dns"
  assert_status 0 storage_address_is_current 91.98.246.27 "$dns"
  # No answer from DNS is not evidence of a move.
  assert_status 0 storage_address_is_current 2a01:04f8:bacc:0002:0200:0000:0000:0826 ""
}

test_kv_field_tells_absent_from_empty() {
  assert_eq "3" "$(kv_field "status=3 addr=x" status)"
  assert_eq "" "$(kv_field "status= addr=x" status)"
  assert_status 0 kv_field "status= addr=x" status
  assert_status 1 kv_field "addr=x" status
}

# --- the facts, run ----------------------------------------------------------

test_every_fact_is_one_line_of_valid_bash() {
  # doctor reads its facts by position, one per line of the script.
  local fact name
  for name in storage_txg_fact storage_cifs_fact storage_kernel_fact; do
    fact="$($name)"
    assert_eq 1 "$(print -r -- "$fact" | grep -c .)" "$name is one line"
    assert_status 0 /bin/bash -n -c "$fact"
  done
  for name in storage_packages_fix_script storage_probe_script storage_set_password_script; do
    assert_status 0 /bin/bash -n -c "$($name)"
  done
}

test_the_txg_fact_reads_a_flowing_pool_as_seconds_old() {
  local age; age="$(_run_fact "$(storage_txg_fact)" "" "$FX/txgs_flowing.txt" "$FX/uptime_flowing.txt")"
  assert_eq "4" "$age" "the open txg was born 4.8 s before the uptime reading"
}

test_the_txg_fact_reads_the_stuck_pool_as_days_old() {
  local age; age="$(_run_fact "$(storage_txg_fact)" "" "$FX/txgs_stuck.txt" "$FX/uptime_stuck.txt")"
  assert_matches "$age" '^[0-9]+$' "a number"
  (( age > 860000 )) || fail "expected about ten days, got [$age]"
}

test_the_txg_fact_still_prints_a_line_without_a_pool() {
  local out; out="$(_run_fact "$(storage_txg_fact)")"
  assert_eq "" "$out" "nothing to read, an empty line - not a shifted one"
}

test_the_cifs_fact_reads_the_stuck_session() {
  local out; out="$(_run_fact "$(storage_cifs_fact)" "$FX/cifs_debugdata_stuck.txt")"
  assert_eq 3 "$(kv_field "$out" status)" "the session state"
  assert_eq 2a01:04f8:bacc:0002:0200:0000:0000:0826 "$(kv_field "$out" addr)" "the old host"
  assert_eq "2a01:4f8:bacc:2:200::e1b,91.98.246.27" "$(kv_field "$out" dns)" "where the name points now"
  assert_eq 3 "$(kv_field "$out" refused)" "refusals from the kernel log"
  assert_eq no "$(kv_field "$out" upcall)" "a Mac has no key.dns_resolver"
}

test_the_cifs_fact_reads_a_healthy_session() {
  local out; out="$(_run_fact "$(storage_cifs_fact)" "$FX/cifs_debugdata_good.txt")"
  assert_eq 1 "$(kv_field "$out" status)"
  assert_eq 2a01:04f8:bacc:0002:0200:0000:0000:0e1b "$(kv_field "$out" addr)"
}

test_the_kernel_fact_finds_the_next_boot_without_zfs() {
  local out
  out="$(TEST_ZFS_FOR=6.12.107+deb13-arm64 _run_fact "$(storage_kernel_fact)")"
  assert_eq "6.12.121+deb13-arm64" "$(kv_field "$out" next)" "the newest kernel is the next boot"
  assert_eq no "$(kv_field "$out" zfs)" "ZFS only for the kernel setup ran on"
  assert_eq no "$(kv_field "$out" headers)"
  assert_eq ok "$(kv_field "$out" dpkg)"

  out="$(TEST_HEADERS=1 TEST_AUDIT="linux-image half-configured" _run_fact "$(storage_kernel_fact)")"
  assert_eq yes "$(kv_field "$out" zfs)"
  assert_eq yes "$(kv_field "$out" headers)"
  assert_eq interrupted "$(kv_field "$out" dpkg)"
}

test_the_password_reaches_the_file_and_not_a_command_line() {
  local dir; dir="$(mktemp -d)"
  printf 'username=u100000-sub1\npassword=old\n' > "$dir/creds"
  local script; script="$(storage_set_password_script)"
  script="${script//\/etc\/tmbox\/cifs-creds/$dir/creds}"
  assert_not_contains "$script" 'password="$p"' "the remount reads the file"
  local out
  out="$(print -rn -- 'n3w-Pass' | /bin/bash -c "mount() { echo \"\$*\" > '$dir/argv'; }; $script")"
  assert_eq DONE "$out"
  assert_eq $'username=u100000-sub1\npassword=n3w-Pass' "$(<"$dir/creds")" "username kept, password replaced"
  assert_eq "600" "$(stat -f '%Lp' "$dir/creds")" "still private"
  assert_not_contains "$(<"$dir/argv")" "n3w-Pass" "not in mount's arguments"
  rm -rf -- "$dir"
}

test_the_share_tells_when_the_last_backup_completed() {
  # The background agent has no Full Disk Access, so this is the age it sees
  # (#38). The fixture's newest entry is the last backup before #35's outage,
  # and it is not the last one in the file.
  local fact; fact="$(storage_lastbackup_fact mac1)"
  fact="${fact//\/srv\/tm\//$FX/srv-tm/}"
  local out
  out="$(/bin/bash -c "
timeout() { shift; \"\$@\"; }
date() { if [ \"\$1\" = -u ] && [ \"\$2\" = -d ]; then /bin/date -j -u -f '%Y-%m-%dT%H:%M:%SZ' \"\$3\" +%s; else /bin/date \"\$@\"; fi; }
$fact")"
  assert_eq "$(/bin/date -j -u -f '%Y-%m-%dT%H:%M:%SZ' 2026-11-30T09:06:38Z +%s)" "$out" "the newest completion"

  out="$(/bin/bash -c "timeout() { shift; \"\$@\"; }; ${fact//mac1/nosuchmac}")"
  assert_eq "" "$out" "no share, an empty line"
}

test_the_age_from_the_share_is_judged_like_the_macs_own() {
  # This Mac may be running a real backup; the answer must not depend on it.
  tm_running() { return 1 }
  _reset; doctor_check_backup_seconds 3600 "x" >/dev/null
  assert_eq 0 $(( DOCTOR_FAILED + DOCTOR_WARNED ))
  _reset; doctor_check_backup_seconds $(( 8 * 86400 )) "x" >/dev/null
  assert_eq 1 $DOCTOR_FAILED
  assert_contains "${DOCTOR_FAILURES[*]}" "No backup for 8 days" "the title the dialog shows"

  # The same age while a backup to the appliance runs: it is being made good,
  # so no dialog. Seen live, the first backup after #35's outage.
  tm_running() { return 0 }
  _reset; doctor_check_backup_seconds $(( 10 * 86400 )) "x" >/dev/null
  assert_eq 0 $DOCTOR_FAILED "not a failure while a backup runs"
  assert_eq 1 $DOCTOR_WARNED
  unfunction tm_running; source "$TMBOX_ROOT/lib/macos.zsh"
}

# --- the checks --------------------------------------------------------------

test_writes_fail_after_two_minutes_and_not_before() {
  _reset; doctor_check_writes 5 >/dev/null
  assert_eq 0 $(( DOCTOR_FAILED + DOCTOR_WARNED )) "five seconds is a pool at rest"
  _reset; doctor_check_writes $STORAGE_TXG_STUCK_SECS >/dev/null
  assert_eq 0 $DOCTOR_FAILED "the threshold itself still passes"
  _reset; doctor_check_writes 869230 >/dev/null
  assert_eq 1 $DOCTOR_FAILED "ten days is stuck"
  _reset; doctor_check_writes "" >/dev/null
  assert_eq 1 $DOCTOR_WARNED "unreadable is a warning, not a pass"
}

test_the_stuck_appliance_fails_the_cifs_check_twice() {
  # Exactly what the appliance reported: no upcall, the old host, state 3.
  _reset
  doctor_check_cifs host "status=3 addr=2a01:04f8:bacc:0002:0200:0000:0000:0826 dns=2a01:4f8:bacc:2:200::e1b,91.98.246.27 refused=854610 upcall=no" >/dev/null
  assert_eq 2 $DOCTOR_FAILED "cannot follow a move, and has not followed this one"
}

test_a_moved_box_fails_even_when_the_session_says_good() {
  _reset
  doctor_check_cifs host "status=1 addr=2a01:04f8:bacc:0002:0200:0000:0000:0826 dns=2a01:4f8:bacc:2:200::e1b refused=0 upcall=yes" >/dev/null
  assert_eq 1 $DOCTOR_FAILED
}

test_a_healthy_session_passes_and_recent_refusals_warn() {
  local good
  good="status=1 addr=2a01:04f8:bacc:0002:0200:0000:0000:0e1b dns=2a01:4f8:bacc:2:200::e1b,91.98.246.27 upcall=yes"
  _reset; doctor_check_cifs host "$good refused=0" >/dev/null
  assert_eq 0 $(( DOCTOR_FAILED + DOCTOR_WARNED )) "the appliance after the fix"
  _reset; doctor_check_cifs host "$good refused=4" >/dev/null
  assert_eq 0 $DOCTOR_FAILED
  assert_eq 1 $DOCTOR_WARNED "up now, but it was refused"
}

test_the_cifs_fix_installs_keyutils_then_probes_before_touching_the_password() {
  # The probe says the login works, so no password is changed: the stuck
  # session is the problem, and that is what the advice says.
  _calls_reset
  ssh_run() {
    case "$2" in
      *keyutils*)    _call packages; print DONE 6.12.121+deb13-arm64 ;;
      *nosharesock*) _call probe;    print OK ;;
      *)             _call other ;;
    esac
  }
  hb_subaccount_set_password() { _call reset; return 0 }
  _reset; DOCTOR_FIX=1
  doctor_check_cifs host "status=3 addr=2a01:04f8:bacc:0002:0200:0000:0000:0826 dns=2a01:4f8:bacc:2:200::e1b refused=9 upcall=no" >/dev/null
  assert_eq "packages probe" "$(_calls)" "keyutils first, then the probe, and no reset"
  assert_eq 1 $DOCTOR_FAILED "still stuck until it reconnects, and says so"
  unfunction ssh_run hb_subaccount_set_password
  source "$TMBOX_ROOT/lib/sshx.zsh"; source "$TMBOX_ROOT/lib/hbox.zsh"
}

test_a_refused_login_gets_a_new_password_through_the_api() {
  _calls_reset
  ssh_run() {
    case "$2" in
      *nosharesock*) _call probe; (( $(_count probe) == 1 )) && print REFUSED || print OK ;;
    esac
  }
  ssh_send_secret() { _call "send:$3"; print DONE }
  hb_subaccount_id() { print 325937 }
  hb_subaccount_set_password() { _call "api:$1/$2"; return 0 }
  hb_password() { print -rn -- "Fresh1234567890abcdefghijAa1-" }
  state_set box_id 664308; state_set box_subaccount u100000-sub1
  kc_set hetzner-token "test-token" >/dev/null 2>&1

  _reset; DOCTOR_FIX=1
  doctor_check_cifs host "status=3 addr=2a01:04f8:bacc:0002:0200:0000:0000:0e1b dns=2a01:4f8:bacc:2:200::e1b refused=12 upcall=yes" >/dev/null
  assert_eq "probe api:664308/325937 send:Fresh1234567890abcdefghijAa1- probe" "$(_calls)" \
    "probe, Hetzner, the appliance, probe again"
  assert_eq "Fresh1234567890abcdefghijAa1-" "$(kc_get subaccount-password)" "and this Mac keeps a copy"
  assert_eq 0 $DOCTOR_FAILED "the probe after it passes"
  unfunction ssh_run ssh_send_secret hb_subaccount_id hb_subaccount_set_password hb_password
  source "$TMBOX_ROOT/lib/sshx.zsh"; source "$TMBOX_ROOT/lib/hbox.zsh"
}

test_a_next_boot_without_zfs_fails_and_missing_headers_warn() {
  _reset; doctor_check_kernel host "next=6.12.121 running=6.12.107 zfs=no headers=no dpkg=ok" >/dev/null
  assert_eq 1 $DOCTOR_FAILED "the appliance would not come back"
  _reset; doctor_check_kernel host "next=6.12.121 running=6.12.121 zfs=yes headers=no dpkg=ok" >/dev/null
  assert_eq 0 $DOCTOR_FAILED
  assert_eq 1 $DOCTOR_WARNED "fine until the next kernel update"
  _reset; doctor_check_kernel host "next=6.12.121 running=6.12.121 zfs=yes headers=yes dpkg=ok" >/dev/null
  assert_eq 0 $(( DOCTOR_FAILED + DOCTOR_WARNED ))
}

test_the_package_fix_runs_once_for_both_checks() {
  _calls_reset
  ssh_run() { _call run; print DONE 6.12.121+deb13-arm64 }
  _reset; DOCTOR_FIX=1
  doctor_check_cifs host "status=1 addr=2a01:04f8:bacc:0002:0200:0000:0000:0e1b dns=2a01:4f8:bacc:2:200::e1b refused=0 upcall=no" >/dev/null
  doctor_check_kernel host "next=6.12.121 running=6.12.107 zfs=no headers=no dpkg=ok" >/dev/null
  assert_eq 1 "$(_count run)" "one remote run"
  assert_eq 0 $DOCTOR_FAILED
  unfunction ssh_run; source "$TMBOX_ROOT/lib/sshx.zsh"
}

test_an_old_backup_warns_then_fails() {
  tm_running() { return 1 }
  local day=86400 stamp
  for age want in 3600 pass $(( 3 * day )) warn $(( 10 * day )) fail; do
    stamp="$(date -j -r $(( $(date +%s) - age )) '+%Y-%m-%d-%H%M%S')"
    _reset; doctor_check_backup_age "/Volumes/.timemachine/X/${stamp}.backup/${stamp}.backup" >/dev/null
    case "$want" in
      pass) assert_eq 0 $(( DOCTOR_FAILED + DOCTOR_WARNED )) "an hour old" ;;
      warn) assert_eq 1 $DOCTOR_WARNED "three days old" ;;
      fail) assert_eq 1 $DOCTOR_FAILED "ten days old, the day Time Machine complained" ;;
    esac
  done
  unfunction tm_running; source "$TMBOX_ROOT/lib/macos.zsh"
}

# --- restart ------------------------------------------------------------------

test_restart_sees_a_reboot_that_hangs_and_one_that_does_not() {
  RESTART_POLL_SECS=0
  restart_boot_id() { print -rn -- old }
  assert_status 1 restart_wait_down host old 0 "the same boot after the wait: reset it"

  restart_boot_id() { return 1 }
  assert_status 0 restart_wait_down host old 5 "not answering: it went down"

  # Called in a command substitution, so the count lives in a file.
  local seen; seen="$(mktemp)"
  restart_boot_id() { print x >> "$seen"; (( $(wc -l < "$seen") < 3 )) && { print -rn -- old; return 0 }; print -rn -- new }
  appliance_host() { print -rn -- host }
  assert_status 0 restart_wait_new_boot old 5 "a new boot id, after two of the old"
  assert_eq 3 "$(wc -l < "$seen" | tr -d ' ')" "asked three times"
  rm -f -- "$seen"
  unfunction restart_boot_id appliance_host
  source "$TMBOX_ROOT/cmd/restart.zsh"; source "$TMBOX_ROOT/lib/transport.zsh"
}

test_restart_does_nothing_without_a_yes() {
  _calls_reset
  ssh_run() { [[ "$2" == *reboot* ]] && _call reboot; print -rn -- bootid }
  appliance_host() { print -rn -- host }
  TMBOX_NONINTERACTIVE=1
  cmd_restart >/dev/null 2>&1
  TMBOX_NONINTERACTIVE=0
  assert_eq 0 "$(_count reboot)" "unattended, the default is no"
  unfunction ssh_run appliance_host
  source "$TMBOX_ROOT/lib/sshx.zsh"; source "$TMBOX_ROOT/lib/transport.zsh"
}

test_restart_resets_when_the_reboot_hangs_and_waits_for_the_tunnel() {
  # The whole command, with the network replaced: a reboot that does not take,
  # then the API reset, the new boot, the unlock - and it is not done until
  # the tunnel reaches Samba again, which it did not at once the first time.
  _calls_reset
  ssh_run() { [[ "$2" == *reboot* ]] && _call reboot; print -rn -- old-boot }
  appliance_host() { print -rn -- host }
  restart_wait_down() { _call wait-down; return 1 }
  restart_hard_reset() { _call reset; return 0 }
  restart_wait_new_boot() { _call wait-up; return 0 }
  cmd_unlock() { _call unlock; return 0 }
  transport_kind() { print -rn -- ssh }
  tunnel_wait_listening() { _call tunnel; return 0 }

  TMBOX_ASSUME_YES=1
  cmd_restart >/dev/null 2>&1
  local rc=$?
  TMBOX_ASSUME_YES=0
  assert_eq 0 $rc
  assert_eq "reboot wait-down reset wait-up unlock tunnel" "$(_calls)" "in that order"

  # And a reboot that does go down is not followed by a reset.
  _calls_reset
  restart_wait_down() { _call wait-down; return 0 }
  TMBOX_ASSUME_YES=1; cmd_restart >/dev/null 2>&1; TMBOX_ASSUME_YES=0
  assert_eq "reboot wait-down wait-up unlock tunnel" "$(_calls)" "no reset"

  unfunction ssh_run appliance_host restart_wait_down restart_hard_reset restart_wait_new_boot \
    cmd_unlock transport_kind tunnel_wait_listening
  source "$TMBOX_ROOT/lib/sshx.zsh"; source "$TMBOX_ROOT/lib/transport.zsh"
  source "$TMBOX_ROOT/cmd/tunnel.zsh"; source "$TMBOX_ROOT/cmd/unlock.zsh"
  source "$TMBOX_ROOT/cmd/restart.zsh"
}

# --- the bootstrap -------------------------------------------------------------

test_new_appliances_get_keyutils_and_the_headers_metapackage() {
  local b; b="$(grep -vE '^[[:space:]]*#' -- "$TMBOX_ROOT/appliance/bootstrap.sh")"
  assert_contains "$b" "keyutils" "without it the mount cannot follow a moved Storage Box (#35)"
  assert_contains "$b" 'linux-headers-$(dpkg --print-architecture)' \
    "without it kernel updates get no ZFS module (#36)"
  assert_contains "$b" 'linux-headers-$(uname -r)' "and the running kernel's, to build ZFS now"
}
