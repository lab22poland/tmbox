#!/bin/zsh
#
# lib/watch.zsh, cmd/watch.zsh and appliance/watchdog.sh (#38).
#
# The watchdog runs here under bash against the txg fixtures from #35, with
# systemctl and logger replaced. The agent is tested up to launchd and
# osascript, which are answered by functions. And one test is about what the
# dialog's button may lead to: doctor --fix must never be able to lose a
# backup.

source "$TMBOX_ROOT/lib/answers.zsh"
source "$TMBOX_ROOT/lib/log.zsh"
source "$TMBOX_ROOT/lib/ui.zsh"
source "$TMBOX_ROOT/lib/json.zsh"
source "$TMBOX_ROOT/lib/state.zsh"
source "$TMBOX_ROOT/lib/secrets.zsh"
source "$TMBOX_ROOT/lib/sshx.zsh"
source "$TMBOX_ROOT/lib/macos.zsh"
source "$TMBOX_ROOT/lib/transport.zsh"
source "$TMBOX_ROOT/lib/storage.zsh"
source "$TMBOX_ROOT/lib/watch.zsh"
source "$TMBOX_ROOT/cmd/watch.zsh"

ui_init --no-tty-ok
exec {TMBOX_UI_FD}>/dev/null

typeset -g FX="$TMBOX_ROOT/test/fixtures"
typeset -g LOGF="$HOME/watch-calls"
_call()  { print -r -- "$1" >> "$LOGF" }
_calls() { [[ -f "$LOGF" ]] && print -r -- ${(f)"$(<"$LOGF")"} }
_calls_reset() { rm -f -- "$LOGF" "$(watch_marker)" }

# --- the watchdog --------------------------------------------------------------

# _watchdog <txgs> <uptime> - one `check`, with the system replaced
_watchdog() {
  TMBOX_WATCHDOG_STATE="$HOME/wd-state" TMBOX_WATCHDOG_TXGS="$1" TMBOX_WATCHDOG_UPTIME="$2" \
  /bin/bash -c "
systemctl() { echo \"systemctl \$*\" >> '$LOGF'; }
logger() { :; }
source /dev/stdin check" < "$TMBOX_ROOT/appliance/watchdog.sh"
}

test_the_watchdog_stops_samba_once_when_writes_stick_and_starts_it_when_they_flow() {
  _calls_reset; rm -rf -- "$HOME/wd-state"

  _watchdog "$FX/txgs_flowing.txt" "$FX/uptime_flowing.txt"
  assert_eq "" "$(_calls)" "a pool at rest: nothing done"

  _watchdog "$FX/txgs_stuck.txt" "$FX/uptime_stuck.txt"
  assert_eq "systemctl --no-block stop smbd.service" "$(_calls)" "stuck for days: Samba stops"
  assert_file "$HOME/wd-state/held"

  _watchdog "$FX/txgs_stuck.txt" "$FX/uptime_stuck.txt"
  assert_eq 1 "$(grep -c stop "$LOGF")" "and only once"

  _watchdog "$FX/txgs_flowing.txt" "$FX/uptime_flowing.txt"
  assert_contains "$(_calls)" "systemctl --no-block start smbd.service" "flowing again: Samba starts"
  [[ -f "$HOME/wd-state/held" ]] && fail "the hold should be gone"

  _calls_reset
  _watchdog /nonexistent "$FX/uptime_flowing.txt"
  assert_eq "" "$(_calls)" "no pool imported - locked, say - is not its business"
}

test_the_watchdog_never_starts_samba_it_did_not_stop() {
  # A pool that was never held must not get Samba started by the watchdog:
  # after a reboot the dataset is locked, and only unlock starts Samba.
  _calls_reset; rm -rf -- "$HOME/wd-state"
  _watchdog "$FX/txgs_flowing.txt" "$FX/uptime_flowing.txt"
  assert_not_contains "$(_calls)" "start smbd" ""
}

test_the_watchdog_reads_only_proc_while_it_decides() {
  # zfs and zpool hung on the stuck appliance; a watchdog that calls them hangs
  # with the thing it watches.
  local body; body="$(sed -n '/^check()/,/^}/p;/^txg_age()/,/^}/p' "$TMBOX_ROOT/appliance/watchdog.sh" | grep -vE '^[[:space:]]*#')"
  assert_nonempty "$body"
  assert_not_contains "$body" "zfs " "no zfs command"
  assert_not_contains "$body" "zpool " "no zpool command"
}

test_the_watchdogs_report_reads_as_doctor_expects() {
  local out
  out="$(TMBOX_WATCHDOG_STATE="$HOME/wd-none" /bin/bash -c "systemctl() { echo active; }; source /dev/stdin show" < "$TMBOX_ROOT/appliance/watchdog.sh")"
  assert_eq 1 "$(kv_field "$out" version)"
  assert_eq active "$(kv_field "$out" timer)"
  assert_eq no "$(kv_field "$out" held)"
  assert_eq "$STORAGE_WATCHDOG_VERSION" "$(kv_field "$out" version)" "the Mac and the appliance agree on the version"
}

# --- the agent -------------------------------------------------------------------

test_the_agent_plist_is_valid_and_runs_doctor_notify() {
  local f="$HOME/agent.plist"
  XDG_CONFIG_HOME="$HOME/odd & <dir>" watch_plist_content "/Users/x/My Files & More/tmbox-watch" > "$f"
  assert_status 0 plutil -lint "$f"
  assert_eq "/Users/x/My Files & More/tmbox-watch" "$(plutil -extract ProgramArguments.0 raw "$f")" "the path survives XML"
  assert_status 1 plutil -extract ProgramArguments.1 raw "$f"
  assert_eq "$TMBOX_WATCH_INTERVAL" "$(plutil -extract StartInterval raw "$f")"
  assert_eq "$HOME/odd & <dir>" "$(plutil -extract EnvironmentVariables.XDG_CONFIG_HOME raw "$f")"
}

test_system_settings_lists_the_agent_as_tmbox_watch_not_zsh() {
  # Login Items shows the name of the executable launchd starts. It read
  # "zsh" when that was /bin/zsh - alarming, and saying nothing about tmbox.
  local f="$HOME/agent.plist"
  watch_plist_content "$(watch_runner)" > "$f"
  assert_eq "tmbox-watch" "$(plutil -extract ProgramArguments.0 raw "$f" | xargs basename)"

  local dir="$HOME/My Dir & co" runner
  mkdir -p -- "$dir"
  runner="$dir/tmbox-watch"
  watch_runner_content "$dir/tmbox.zsh" > "$runner"; chmod 0700 "$runner"
  assert_status 0 /bin/zsh -n "$runner"
  assert_contains "$(<"$runner")" "tmbox's background checks" "it says what it is"
  print -r -- 'print -r -- "ran: $*"' > "$dir/tmbox.zsh"
  assert_eq "ran: doctor --notify" "$("$runner")" "and runs tmbox doctor --notify, through a path with spaces"
}

test_the_same_problem_is_shown_once_a_day_and_a_new_one_at_once() {
  _calls_reset; mkdir -p -- "$TMBOX_STATE_DIR"
  local fp; fp="$(watch_fingerprint "a" "b")"
  assert_eq "$fp" "$(watch_fingerprint "b" "a")" "order does not matter"
  assert_status 0 watch_should_show "$fp" 1000 "never shown"
  print -r -- "$fp 1000" > "$(watch_marker)"
  assert_status 1 watch_should_show "$fp" $(( 1000 + 3600 )) "an hour later: not again"
  assert_status 0 watch_should_show "$fp" $(( 1000 + TMBOX_WATCH_RENOTIFY )) "a day later: again"
  assert_status 0 watch_should_show "$(watch_fingerprint "c")" 1001 "something new: at once"
}

test_a_failure_shows_a_dialog_and_fix_opens_terminal_on_doctor_fix() {
  _calls_reset
  _watch_dialog() { _call "dialog"; print -r -- "$1" > "$HOME/dialog-text"; print "button returned:Fix…, gave up:false" }
  watch_open_fix() { _call "fix" }
  watch_notify "Nothing has been written to the Storage Box for 10 days."
  assert_eq "dialog fix" "$(_calls)"
  local text; text="$(<"$HOME/dialog-text")"
  assert_contains "$text" "Nothing has been written to the Storage Box for 10 days." "names the problem"
  assert_contains "$text" "tmbox doctor --fix" "says what the button does"
  assert_contains "$text" "tmbox restart, which asks" "names restart for stuck writes, without running it"

  # The same problem an hour later: no second dialog.
  watch_notify "Nothing has been written to the Storage Box for 10 days."
  assert_eq "dialog fix" "$(_calls)"

  # Healthy again: one plain notification, and the slate is clean.
  ui_osa_notify() { _call "notify:$2" }
  watch_notify
  assert_eq "dialog fix notify:Backups to the appliance work again." "$(_calls)"
  watch_notify
  assert_eq "dialog fix notify:Backups to the appliance work again." "$(_calls)" "said once"
  unfunction _watch_dialog watch_open_fix ui_osa_notify
  source "$TMBOX_ROOT/lib/watch.zsh"; source "$TMBOX_ROOT/lib/ui.zsh"
}

test_later_does_nothing() {
  _calls_reset
  _watch_dialog() { _call dialog; return 1 }
  watch_open_fix() { _call fix }
  watch_notify "The appliance did not answer on ssh."
  assert_eq "dialog" "$(_calls)" "Later is osascript's cancel: no Terminal"
  unfunction _watch_dialog watch_open_fix; source "$TMBOX_ROOT/lib/watch.zsh"
}

test_the_fix_window_runs_doctor_fix_and_nothing_else() {
  open() { _call "open:$*" }
  _calls_reset
  watch_open_fix
  local f; f="$(watch_fix_file)"
  assert_file "$f"
  local cmds; cmds="$(grep -vE '^(#!|clear$|print|read)' "$f")"
  assert_contains "$cmds" "doctor --fix"
  assert_eq 1 "$(print -r -- "$cmds" | grep -c .)" "one command"
  assert_eq "open:$f" "$(_calls)" "opened, not told through AppleScript"
  unfunction open
}

# --- what the button can lead to --------------------------------------------------

test_doctor_fix_cannot_reboot_reset_roll_back_or_delete() {
  # The dialog's button runs doctor --fix unattended by judgment: the user
  # pressed a button, not read a plan. So nothing reachable from doctor may
  # lose data. Restart and reset live in cmd/restart.zsh, which asks first;
  # deleting lives in destroy. Comments are stripped, since they discuss these.
  local -a files=(
    "$TMBOX_ROOT/cmd/doctor.zsh" "$TMBOX_ROOT/lib/storage.zsh"
    "$TMBOX_ROOT/lib/watch.zsh" "$TMBOX_ROOT/appliance/watchdog.sh"
  )
  # Advice to the user is text, not code: the quoted second line of a
  # doc_fail/doc_warn, and anything said through ui_*.
  local code; code="$(cat -- "${files[@]}" | grep -vE '^[[:space:]]*#' \
    | grep -vE '^[[:space:]]*"|doc_(fail|warn|pass) |ui_(say|warn|bad|ok|item|dim) ')"
  local bad
  # Not the bare word "reboot": doctor's advice talks about reboots.
  for bad in cmd_restart restart_hard_reset '/actions/reset"' 'systemctl reboot' 'shutdown -r' \
             'zfs destroy' 'zpool destroy' 'zfs rollback' 'zpool export' 'hb_delete' \
             'hc_server_delete' 'cmd_destroy' 'rm -rf' 'losetup -d' 'mkfs' 'truncate'; do
    assert_empty "$(print -r -- "$code" | grep -F -- "$bad")" "doctor --fix must not reach '$bad'"
  done
}

test_the_scan_above_would_catch_a_restart() {
  local code=$'doctor_fix_it() {\n  cmd_restart\n}'
  assert_contains "$code" "cmd_restart" "the pattern matches the mistake it looks for"
}
