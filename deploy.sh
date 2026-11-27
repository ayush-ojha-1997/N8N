#!/usr/bin/env bash
set -euo pipefail
WAR_URL="${1:?Usage: ./deploy.sh WAR_URL [TOMCAT_WEBAPPS_DIR]}"
WEBAPPS="${2:-/usr/local/tomcat/webapps}"
mkdir -p "$WEBAPPS"
curl -fL --retry 3 "$WAR_URL" -o "$WEBAPPS/calendar.war"
echo "Deployed: $WEBAPPS/calendar.war"
