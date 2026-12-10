#!/bin/zsh
#
# tmbox watch [on | off] - background checks on this Mac (#38).
#
# With no argument, says whether they are on. See lib/watch.zsh for what they
# do and why a failure arrives as a dialog.

cmd_watch() {
  local action="${1:-}"
  (( $# > 1 )) && ui_die "tmbox watch: one of on, off, or nothing"

  case "$action" in
    "")
      ui_banner "tmbox watch" "Background checks on this Mac"
      watch_report
      ;;
    on)
      ui_banner "tmbox watch on" "Check the appliance every hour"
      local err
      if ! err="$(watch_on 2>&1)"; then
        ui_bad "Background checks are not on."
        ui_say "$err"
        return 1
      fi
      ui_ok "This Mac checks the appliance every hour."
      ui_say "When something fails you get a dialog saying what, with a button that opens Terminal on tmbox doctor --fix. The same problem is shown again after a day. Turn it off with: tmbox watch off"
      ;;
    off)
      ui_banner "tmbox watch off" "Stop the background checks"
      watch_off
      ui_ok "Background checks are off."
      ui_say "Nothing tells you when backups stop until Time Machine does, after ten days. Turn them on again with: tmbox watch on"
      ;;
    *) ui_die "tmbox watch: unknown action '${action}' - use on, off, or nothing" ;;
  esac
}

watch_report() {
  if watch_is_on; then
    ui_ok "This Mac checks the appliance every hour."
    ui_kv "Agent" "$(watch_plist)"
    [[ -f "$(watch_marker)" ]] && ui_kv "Last problem shown" "$(date -r "$(cut -d' ' -f2 < "$(watch_marker)")" '+%Y-%m-%d %H:%M')"
  else
    ui_warn "Background checks are off."
    ui_say "Nothing tells you when backups stop until Time Machine does, after ten days. Turn them on: tmbox watch on"
  fi
}
