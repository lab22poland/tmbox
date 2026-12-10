#!/bin/zsh
#
# Background checks on this Mac, and telling the user when they fail (#38).
#
# When writes stopped reaching the Storage Box (#35), Time Machine failed every
# backup from the first hour - and macOS said nothing until ten days without
# one, a threshold nobody can change. tmbox doctor knew within minutes, but only
# when somebody ran it. This runs it every hour from a LaunchAgent and puts a
# failure in front of the user.
#
# **A dialog, not a notification.** A notification with buttons needs a signed
# application bundle; a script gets only a banner that does nothing when
# clicked. `display dialog` is native, needs nothing installed and offers a
# button. That button opens Terminal on `tmbox doctor --fix`, so every step of
# the repair is in front of the user, and --fix only ever repairs what cannot
# harm the backups (test/unit/watch.zsh pins that). `tmbox restart`, which can
# lose writes the appliance had not yet made, is named in the dialog and never
# run from it.
#
# **The agent runs a copy.** tmbox does not install itself and the file the
# user ran may move or go; the agent runs a copy in the state directory, which
# `tmbox watch on` and `doctor --fix` refresh. From a checkout it runs the
# checkout in place.
#
# **Once a day per problem.** The same set of failures is shown again only
# after TMBOX_WATCH_RENOTIFY; a new failure is shown at once, and a recovery
# gets a plain notification, once.

typeset -g TMBOX_WATCH_LABEL="pl.lab22.tmbox.watch"
typeset -gi TMBOX_WATCH_INTERVAL=${TMBOX_WATCH_INTERVAL:-3600}
typeset -gi TMBOX_WATCH_RENOTIFY=${TMBOX_WATCH_RENOTIFY:-86400}
# Shorter than the interval, so a dialog nobody answered is gone before the
# next run wants to show one.
typeset -gi TMBOX_WATCH_DIALOG_SECS=${TMBOX_WATCH_DIALOG_SECS:-3300}

watch_plist()    { print -rn -- "${TMBOX_WATCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}/${TMBOX_WATCH_LABEL}.plist" }
watch_copy()     { print -rn -- "${TMBOX_STATE_DIR}/tmbox.zsh" }
watch_marker()   { print -rn -- "${TMBOX_STATE_DIR}/watch-notified" }
watch_fix_file() { print -rn -- "${TMBOX_STATE_DIR}/fix.command" }
watch_runner()   { print -rn -- "${TMBOX_STATE_DIR}/tmbox-watch" }
watch_domain()   { print -rn -- "gui/$(id -u)" }

# watch_program - the file the agent should run, refreshing the copy if needed
#
# Status 1 when there is none: tmbox piped into zsh has no file to copy, and
# says so rather than installing an agent that runs nothing.
watch_program() {
  if (( ${+TMBOX_BUNDLED} )); then
    local self="${TMBOX_SELF:-}" copy; copy="$(watch_copy)"
    if [[ -n "$self" && -f "$self" && "$self" != "$copy" ]] \
       && grep -q '^typeset -g TMBOX_BUNDLED=1' -- "$self" 2>/dev/null; then
      install -m 0700 "$self" "$copy" 2>/dev/null || return 1
    fi
    [[ -f "$copy" ]] || return 1
    print -rn -- "$copy"
    return 0
  fi
  [[ -f "${TMBOX_ROOT:-}/bin/tmbox.zsh" ]] || return 1
  print -rn -- "${TMBOX_ROOT}/bin/tmbox.zsh"
}

# _watch_xml <text> - escaped for a plist string
_watch_xml() {
  local s="${1//&/&amp;}"
  s="${s//</&lt;}"
  print -rn -- "${s//>/&gt;}"
}

# watch_runner_content <program> - what launchd runs
#
# launchd runs this file and not /bin/zsh directly, because System Settings
# lists a background item by the name of the executable it starts: with zsh
# as the program the item read "zsh", with nothing to say it was tmbox. The
# tunnel's helper, tmbox-tunnel, sits on the same list under its own name; this
# is named to match it.
watch_runner_content() {
  print -r -- "#!/bin/zsh
#
# tmbox-watch - tmbox's background checks. launchd runs this every hour (see
# 'tmbox watch'); it runs tmbox doctor and shows a dialog when something fails.
# Remove it with: tmbox watch off
exec /bin/zsh ${(qq)1} doctor --notify"
}

# watch_plist_content <runner>
watch_plist_content() {
  local runner; runner="$(_watch_xml "$1")"
  local env=""
  # The agent starts with launchd's environment, not the shell's: a state
  # directory moved with XDG_CONFIG_HOME would not be found without this.
  if [[ -n "${XDG_CONFIG_HOME:-}" ]]; then
    env="  <key>EnvironmentVariables</key>
  <dict>
    <key>XDG_CONFIG_HOME</key><string>$(_watch_xml "$XDG_CONFIG_HOME")</string>
  </dict>
"
  fi
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${TMBOX_WATCH_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${runner}</string>
  </array>
${env}  <key>StartInterval</key><integer>${TMBOX_WATCH_INTERVAL}</integer>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>LowPriorityIO</key><true/>
  <key>StandardOutPath</key><string>/dev/null</string>
  <key>StandardErrorPath</key><string>$(_watch_xml "${TMBOX_STATE_DIR}/watch.log")</string>
</dict>
</plist>
EOF
}

# watch_on - install or refresh the agent; status 1 with a reason on stderr
watch_on() {
  local prog plist; plist="$(watch_plist)"
  if ! prog="$(watch_program)"; then
    print -u2 -r -- "There is no tmbox file to run: save tmbox.zsh to a file and run 'zsh tmbox.zsh watch on' from it."
    return 1
  fi
  local runner; runner="$(watch_runner)"
  mkdir -p -- "${plist:h}" "${runner:h}" || return 1
  watch_runner_content "$prog" > "$runner" && chmod 0700 "$runner" || return 1
  watch_plist_content "$runner" > "$plist" || return 1
  plutil -lint "$plist" >/dev/null 2>&1 || { print -u2 -r -- "The agent's plist did not validate."; return 1 }
  launchctl bootout "$(watch_domain)/${TMBOX_WATCH_LABEL}" >/dev/null 2>&1
  launchctl bootstrap "$(watch_domain)" "$plist" >/dev/null 2>&1 \
    || { print -u2 -r -- "launchd did not load ${plist}."; return 1 }
  state_set watch on
  return 0
}

# watch_off - remove the agent and everything it uses
watch_off() {
  launchctl bootout "$(watch_domain)/${TMBOX_WATCH_LABEL}" >/dev/null 2>&1
  rm -f -- "$(watch_plist)" "$(watch_marker)" "$(watch_fix_file)" "$(watch_runner)"
  (( ${+TMBOX_BUNDLED} )) && rm -f -- "$(watch_copy)"
  state_set watch off
  return 0
}

# watch_is_on - the agent exists and launchd has it
watch_is_on() {
  [[ -f "$(watch_plist)" ]] && launchctl print "$(watch_domain)/${TMBOX_WATCH_LABEL}" >/dev/null 2>&1
}

# --- telling the user ---------------------------------------------------------

# watch_fingerprint <failure...> - one short id for a set of failures
watch_fingerprint() {
  print -rl -- "${(@o)@}" | shasum -a 256 | cut -c1-16
}

# watch_should_show <fingerprint> [now] - status 0 when this set is due
watch_should_show() {
  local fp="$1" now="${2:-$(date +%s)}" marker last_fp last_at
  marker="$(watch_marker)"
  [[ -f "$marker" ]] || return 0
  read -r last_fp last_at < "$marker" || return 0
  [[ "$last_fp" == "$fp" && "$last_at" == <-> ]] || return 0
  (( now - last_at >= TMBOX_WATCH_RENOTIFY ))
}

# watch_notify <failure...> - called by doctor --notify with what failed
watch_notify() {
  local marker; marker="$(watch_marker)"

  if (( $# == 0 )); then
    # Healthy. Say so once, if the last thing said was a problem.
    if [[ -f "$marker" ]]; then
      rm -f -- "$marker"
      ui_osa_notify "tmbox" "Backups to the appliance work again."
    fi
    return 0
  fi

  local fp; fp="$(watch_fingerprint "$@")"
  watch_should_show "$fp" || return 0
  mkdir -p -- "${marker:h}" && print -r -- "$fp $(date +%s)" > "$marker"

  local f msg="Backups to your tmbox appliance need attention:"$'\n'
  for f in "$@"; do msg+=$'\n'"• ${f}"; done
  msg+=$'\n\n'"Fix opens Terminal and runs tmbox doctor --fix, which repairs only what cannot harm your backups, and shows every step."
  if [[ "$*" == *"written to the Storage Box"* ]]; then
    msg+=" If writes stay stuck after it, the next step is tmbox restart, which asks before it does anything."
  fi

  local answer
  answer="$(_watch_dialog "$msg")" || answer=""
  [[ "$answer" == *"button returned:Fix"* ]] && watch_open_fix
  return 0
}

# _watch_dialog <message> - osascript's answer, e.g. "button returned:Fix…, gave up:false"
#
# A function of its own so the tests can answer it.
_watch_dialog() {
  (( $+commands[osascript] )) || return 1
  osascript -e "display dialog $(_ui_osa_quote "$1") with title \"tmbox\" buttons {\"Later\", \"Fix…\"} default button \"Fix…\" cancel button \"Later\" with icon caution giving up after ${TMBOX_WATCH_DIALOG_SECS}" 2>/dev/null
}

# watch_open_fix - Terminal, on doctor --fix
#
# A .command file opened with `open`, rather than AppleScript telling Terminal
# to run something: the latter needs the user to grant Automation permission,
# the first time, in a prompt that appears behind the dialog they just answered.
watch_open_fix() {
  local prog file; file="$(watch_fix_file)"
  prog="$(watch_program)" || return 1
  mkdir -p -- "${file:h}" || return 1
  print -r -- "#!/bin/zsh
clear
/bin/zsh ${(q)prog} doctor --fix
print
print -n 'Press Return to close this window. '
read -r" > "$file" || return 1
  chmod 0700 "$file"
  open "$file" >/dev/null 2>&1
}
