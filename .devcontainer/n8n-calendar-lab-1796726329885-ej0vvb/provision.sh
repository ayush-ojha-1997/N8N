#!/usr/bin/env bash
set -Eeuo pipefail
umask 022
T=/usr/share/tomcat
V=9.0.124
LOG="$HOME/tomcat-lab.log"
exec > >(tee -a "$LOG") 2>&1
report(){
  local state="$1" desc="$2" sha
  sha=$(git rev-parse HEAD) || return 0
  if command -v gh >/dev/null && [[ -n "${GITHUB_REPOSITORY:-}" && -n "${CODESPACE_NAME:-}" ]]; then
    gh api --method POST "repos/$GITHUB_REPOSITORY/statuses/$sha" -f state="$state" -f context="tomcat-lab/$CODESPACE_NAME" -f description="$desc" >/dev/null 2>&1 || echo "GitHub status reporting unavailable; check $LOG"
  fi
}
trap 'report failure "Provisioning failed; inspect tomcat-lab.log"' ERR
report pending "Installing Java and Tomcat"
if ! dpkg -s openjdk-17-jdk-headless >/dev/null 2>&1; then
  sudo apt-get update
  sudo apt-get install -y openjdk-17-jdk-headless curl unzip ca-certificates
fi
export JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64
if [[ ! -x "$JAVA_HOME/bin/java" ]]; then
  JAVA_HOME=$(dirname "$(dirname "$(dpkg -L openjdk-17-jdk-headless | grep '/bin/javac$' | head -1)")")
fi
export CATALINA_HOME=/usr/share/tomcat
export CATALINA_BASE="$CATALINA_HOME" CATALINA_PID="$T/temp/tomcat.pid"
unset JRE_HOME
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
if [[ ! -f "$T/.n8n-lab-version" ]]; then
  if [[ -e "$T" ]]; then echo "Refusing to overwrite existing $T"; exit 1; fi
  base="https://archive.apache.org/dist/tomcat/tomcat-9/v$V/bin"
  curl -fL --retry 3 --max-time 180 "$base/apache-tomcat-$V.tar.gz" -o "$tmp/tomcat.tar.gz"
  curl -fL --retry 3 --max-time 60 "$base/apache-tomcat-$V.tar.gz.sha512" -o "$tmp/checksum"
  expected=$(grep -Eo '[0-9a-fA-F]{128}' "$tmp/checksum" | head -1)
  [[ "$expected" =~ ^[0-9a-fA-F]{128}$ ]]
  echo "$expected  $tmp/tomcat.tar.gz" | sha512sum -c -
  sudo mkdir -p "$T"
  sudo tar -xzf "$tmp/tomcat.tar.gz" --strip-components=1 -C "$T"
  sudo chown -R "$(id -u):$(id -g)" "$T"
  printf '%s\n' "$V" > "$T/.n8n-lab-version"
  rm -rf "$T/webapps/ROOT" "$T/webapps/docs" "$T/webapps/examples" "$T/webapps/manager" "$T/webapps/host-manager"
fi
[[ "$(cat "$T/.n8n-lab-version")" = "$V" ]]
if [[ ! -f "$T/webapps/calendar.war" ]]; then
  curl -fL --retry 3 --max-time 180 'https://downloads.sourceforge.net/project/scalendar/OldFiles/calendar.war' -o "$tmp/calendar.war"
  unzip -tq "$tmp/calendar.war"
  unzip -Z1 "$tmp/calendar.war" > "$tmp/war-entries"
  grep -q '^WEB-INF/' "$tmp/war-entries"
  mv "$tmp/calendar.war" "$T/webapps/calendar.war"
fi
if [[ ! -s "$CATALINA_PID" ]] || ! kill -0 "$(cat "$CATALINA_PID")" 2>/dev/null; then
  rm -f "$CATALINA_PID"
  cd /usr/share/tomcat/bin
  echo "Starting Tomcat using startup.sh"
  nohup setsid ./startup.sh </dev/null >> "$LOG" 2>&1
  cd - >/dev/null
fi
for i in $(seq 1 60); do
  code=$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/calendar/ || true)
  if [[ "$code" == 200 ]]; then
    sleep 5
    second=$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' http://127.0.0.1:8080/calendar/ || true)
    [[ "$second" == 200 ]] || continue
    report success "Calendar local HTTP 200 twice"
    echo "READY: https://${CODESPACE_NAME:-localhost}-8080.${GITHUB_CODESPACES_PORT_FORWARDING_DOMAIN:-app.github.dev}/calendar/"
    exit 0
  fi
  sleep 5
done
report failure "Calendar did not return HTTP 200"
tail -n 60 "$T/logs/catalina.out" || true
exit 1
