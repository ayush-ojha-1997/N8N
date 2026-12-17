#!/usr/bin/env bash
# Sourced by install.sh only after matching approval.
BACKUP="$ROOT/backups/server-before.p12"
cp -p "$KEY" "$BACKUP"
rollback() {
  trap - ERR
  "$CATALINA_HOME/bin/shutdown.sh" 20 -force || true
  cp -p "$BACKUP" "$KEY"
  start_tomcat || true
  if restored=$(wait_health before); then render_dashboard "$restored" null "Renewal failed — original certificate restored" || true; fi
  failure "$1"
  exit 1
}
trap 'rollback $LINENO' ERR
"$CATALINA_HOME/bin/shutdown.sh" 20 -force
generate 365
start_tomcat
AFTER=$(wait_health after)
sleep 2
SECOND=$(measure after)
[[ $(jq -r '.days' <<<"$AFTER") -ge 364 ]]
[[ $(jq -r '.fingerprint' <<<"$AFTER") != "$(jq -r '.fingerprint' <<<"$BEFORE")" ]]
[[ $(jq -r '.fingerprint' <<<"$AFTER") == "$(jq -r '.fingerprint' <<<"$SECOND")" ]]
render_dashboard "$AFTER" "$BEFORE" "Renewed — certificate verified twice"
REPORT=$(jq --arg backup "$BACKUP" --argjson before "$BEFORE" '. + {backup:$backup,checks:2,before:$before}' <<<"$AFTER")
publish after "$REPORT"
printf '%s\n' "$REPORT" >"$STATE/after.json"
trap - ERR
