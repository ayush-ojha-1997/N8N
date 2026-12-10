#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
cd "$(dirname "$0")"
exec 9>"$HOME/.n8n-ssl-native.lock"
flock -n 9 || exit 0
ROOT=/usr/share/tomcat-ssl-lab
KEY=$ROOT/conf/server.p12
export ROOT KEY JAVA_HOME=/usr/lib/jvm/java-17-openjdk-amd64 CATALINA_HOME=/usr/share/tomcat10 CATALINA_BASE=$ROOT CATALINA_PID=$ROOT/tomcat.pid
REPO=ayush-ojha-1997/N8N
BRANCH=$(git branch --show-current)
[[ "$BRANCH" == n8n-ssl-native-* ]]
: "${GITHUB_TOKEN:?Codespaces token unavailable}" "${CODESPACE_NAME:?Codespace name unavailable}"
API="https://api.github.com/repos/$REPO/contents/.devcontainer/n8n-ssl-native"
export API BRANCH
api() { curl --silent --show-error --fail --max-time 25 -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" "$@"; }
publish() {
  local phase=$1 data=$2 payload old sha
  old=$(api "$API/$phase.json?ref=$BRANCH" 2>/dev/null || true)
  sha=$(jq -r '.sha // empty' <<<"$old")
  payload=$(jq -n --arg branch "$BRANCH" --arg msg "SSL lab $phase" --arg content "$(printf '%s' "$data" | base64 -w0)" --arg sha "$sha" '{branch:$branch,message:$msg,content:$content} + (if $sha=="" then {} else {sha:$sha} end)')
  api -X PUT -H 'Content-Type: application/json' -d "$payload" "$API/$phase.json" >/dev/null
}
generate() {
  local days=$1
  rm -f "$ROOT/conf/next.p12"
  "$JAVA_HOME/bin/keytool" -genkeypair -alias tomcat -keyalg RSA -keysize 2048 -sigalg SHA256withRSA -validity "$days" -dname 'CN=localhost, OU=Middleware Lab' -ext 'SAN=dns:localhost,ip:127.0.0.1' -storetype PKCS12 -keystore "$ROOT/conf/next.p12" -storepass lab-only-changeit -keypass lab-only-changeit
  mv "$ROOT/conf/next.p12" "$KEY"
}
start_tomcat() { "$CATALINA_HOME/bin/startup.sh"; }
measure() {
  local phase=$1 cert expiry days fp http tls backup checks
  cert=$(mktemp)
  if ! timeout 15 openssl s_client -connect 127.0.0.1:8443 -servername localhost </dev/null 2>/dev/null | openssl x509 -out "$cert"; then rm -f "$cert"; return 1; fi
  expiry=$(openssl x509 -in "$cert" -noout -enddate | cut -d= -f2-)
  days=$(( ( $(date -u -d "$expiry" +%s) - $(date -u +%s) + 86399 ) / 86400 ))
  fp=$(openssl x509 -in "$cert" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f')
  http=$(curl -ksS --max-time 10 -o /dev/null -w '%{http_code}' https://localhost:8443/)
  tls=$(timeout 15 openssl s_client -connect 127.0.0.1:8443 -servername localhost -brief </dev/null 2>&1 | sed -n 's/^Protocol version: //p')
  rm -f "$cert"
  [[ "$http" == 200 && -n "$fp" && -n "$tls" ]] || return 1
  jq -n --arg codespace "$CODESPACE_NAME" --arg phase "$phase" --arg expiry "$expiry" --arg fingerprint "$fp" --arg tls "$tls" --arg path "$KEY" --argjson days "$days" '{codespace:$codespace,phase:$phase,ok:true,days:$days,expiry:$expiry,fingerprint:$fingerprint,tls:$tls,path:$path,http:200}'
}
wait_health() {
  local phase=$1 result
  for i in $(seq 1 60); do
    if result=$(measure "$phase" 2>/dev/null); then printf '%s' "$result"; return 0; fi
    sleep 2
  done
  return 1
}
PHASE=before
failure() { local line=$1; trap - ERR; publish "$PHASE" "$(jq -n --arg codespace "$CODESPACE_NAME" --arg phase "$PHASE" --arg message "Server operation failed at line $line; inspect ~/ssl-native.log" '{codespace:$codespace,phase:$phase,ok:false,message:$message}')" || true; }
# jq is available in the devcontainer base; install before use if absent.
command -v jq >/dev/null || sudo apt-get update -qq && true
command -v jq >/dev/null || sudo apt-get install -y jq
trap 'failure $LINENO' ERR
# Never reset an already completed lab on subsequent Codespace starts.
if api "$API/after.json?ref=$BRANCH" >/dev/null 2>&1; then exit 0; fi
sudo apt-get update -qq
sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y openjdk-17-jre-headless tomcat10 openssl curl jq
sudo mkdir -p "$ROOT"
sudo chown "$(id -u):$(id -g)" "$ROOT"
mkdir -p "$ROOT"/{conf,logs,temp,work,webapps/ROOT,backups}
for f in web.xml context.xml catalina.properties logging.properties; do sudo install -m 644 -o "$(id -u)" "/etc/tomcat10/$f" "$ROOT/conf/$f"; done
cat >"$ROOT/conf/server.xml" <<'XML'
<Server port="8006" address="127.0.0.1" shutdown="SSL_LAB_STOP">
<Service name="Catalina">
<Connector port="8443" protocol="org.apache.coyote.http11.Http11NioProtocol" SSLEnabled="true" scheme="https" secure="true">
<SSLHostConfig protocols="TLSv1.2,TLSv1.3">
<Certificate certificateKeystoreFile="/usr/share/tomcat-ssl-lab/conf/server.p12" certificateKeystorePassword="lab-only-changeit" certificateKeystoreType="PKCS12" type="RSA"/>
</SSLHostConfig>
</Connector>
<Engine name="Catalina" defaultHost="localhost"><Host name="localhost" appBase="webapps" unpackWARs="true" autoDeploy="false"/></Engine>
</Service>
</Server>
XML
printf '%s\n' '<h1>Tomcat HTTPS renewal lab</h1>' >"$ROOT/webapps/ROOT/index.html"
if [[ -f "$CATALINA_PID" ]] && kill -0 "$(cat "$CATALINA_PID")" 2>/dev/null; then "$CATALINA_HOME/bin/shutdown.sh" 20 -force; fi
generate 2
start_tomcat
BEFORE=$(wait_health before)
[[ $(jq -r '.days' <<<"$BEFORE") == 2 ]]
publish before "$BEFORE"
PHASE=after
for i in $(seq 1 180); do
  APPROVAL=$(curl --silent --show-error --fail --max-time 25 -H "Authorization: Bearer $GITHUB_TOKEN" -H 'Accept: application/vnd.github.raw+json' "$API/approve.json?ref=$BRANCH" 2>/dev/null || true)
  if jq -e --arg space "$CODESPACE_NAME" '.codespace==$space and .approval=="renew"' <<<"$APPROVAL" >/dev/null 2>&1; then
    # renewal script uses functions and evidence from this installation session.
    source ./renew.sh
    exit 0
  fi
  sleep 10
done
exit 0
