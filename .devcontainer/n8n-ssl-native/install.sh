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
  local phase=$1 cert issued expiry days fp http tls backup checks
  cert=$(mktemp)
  if ! timeout 15 openssl s_client -connect 127.0.0.1:8443 -servername localhost </dev/null 2>/dev/null | openssl x509 -out "$cert"; then rm -f "$cert"; return 1; fi
  issued=$(openssl x509 -in "$cert" -noout -startdate | cut -d= -f2-)
  expiry=$(openssl x509 -in "$cert" -noout -enddate | cut -d= -f2-)
  days=$(( ( $(date -u -d "$expiry" +%s) - $(date -u +%s) + 86399 ) / 86400 ))
  fp=$(openssl x509 -in "$cert" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f')
  http=$(curl -ksS --max-time 10 -o /dev/null -w '%{http_code}' https://localhost:8443/)
  tls=$(timeout 15 openssl s_client -connect 127.0.0.1:8443 -servername localhost -brief </dev/null 2>&1 | sed -n 's/^Protocol version: //p')
  rm -f "$cert"
  [[ "$http" == 200 && -n "$fp" && -n "$tls" ]] || return 1
  jq -n --arg codespace "$CODESPACE_NAME" --arg phase "$phase" --arg issued "$issued" --arg expiry "$expiry" --arg fingerprint "$fp" --arg tls "$tls" --arg path "$KEY" --argjson days "$days" '{codespace:$codespace,phase:$phase,ok:true,days:$days,issued:$issued,expiry:$expiry,fingerprint:$fingerprint,tls:$tls,path:$path,http:200}'
}
wait_health() {
  local phase=$1 result
  for i in $(seq 1 60); do
    if result=$(measure "$phase" 2>/dev/null); then printf '%s' "$result"; return 0; fi
    sleep 2
  done
  return 1
}
render_dashboard() {
  local current=$1 original=${2:-null} state=$3 page
  page=$(mktemp "$ROOT/webapps/ROOT/.status.XXXXXX")
  jq -nr --argjson current "$current" --argjson original "$original" --arg state "$state" '
    def h: tostring | @html;
    def panel($label; $r):
      "<section><h2>" + ($label|h) + "</h2><div class=\"days\">" + ($r.days|h) + " days</div><p>Validity remaining at measurement</p><dl><dt>Issued on</dt><dd>" + ($r.issued|h) + "</dd><dt>Expires on</dt><dd>" + ($r.expiry|h) + "</dd><dt>HTTPS server response</dt><dd>" + ($r.http|h) + "</dd><dt>TLS protocol</dt><dd>" + ($r.tls|h) + "</dd><dt>SHA-256 fingerprint</dt><dd class=\"fingerprint\">" + ($r.fingerprint|h) + "</dd></dl></section>";
    "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><meta http-equiv=\"refresh\" content=\"10\"><title>Tomcat SSL Certificate Status</title><style>body{font:16px system-ui,sans-serif;background:#edf2f8;color:#142238;margin:0;padding:32px}main{max-width:1000px;margin:auto}h1{font-size:32px}h2{margin-top:0;font-size:20px}.status{display:inline-block;background:#173c61;color:white;padding:10px 16px;border-radius:8px}.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:16px;margin:24px 0}section{background:white;padding:24px;border-radius:14px;border:1px solid #d4deeb}.days{font-size:40px;font-weight:bold;color:#173c61}dt{font-weight:600;color:#52647a;margin-top:12px}dd{margin:4px 0}.fingerprint{overflow-wrap:anywhere;font-family:monospace;font-size:13px}footer{font-size:14px;color:#52647a}</style></head><body><main><h1>Tomcat SSL Certificate Status</h1><p class=\"status\">" + ($state|h) + "</p><p>Actual certificate measured on localhost:8443 in Codespace " + ($current.codespace|h) + ".</p><div class=\"cards\">" + (if $original == null then panel("Current certificate — before renewal";$current) else panel("Before renewal";$original) + panel("After renewal";$current) end) + "</div><footer>Self-signed lab certificate. This page reports the Tomcat TLS endpoint, not the GitHub HTTPS proxy certificate shown in the browser viewer. Values are snapshots at measurement time. Page refreshes every 10 seconds.</footer></main></body></html>"
  ' >"$page" || { rm -f "$page"; return 1; }
  chmod 644 "$page"
  mv -f "$page" "$ROOT/webapps/ROOT/index.html"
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
render_dashboard "$BEFORE" null "Awaiting manual renewal approval"
publish before "$BEFORE"
PHASE=after
for i in $(seq 1 120); do
  APPROVAL=$(curl --silent --show-error --fail --max-time 25 -H "Authorization: Bearer $GITHUB_TOKEN" -H 'Accept: application/vnd.github.raw+json' "$API/approve.json?ref=$BRANCH" 2>/dev/null || true)
  if jq -e --arg space "$CODESPACE_NAME" '.codespace==$space and .approval=="renew"' <<<"$APPROVAL" >/dev/null 2>&1; then
    # renewal script uses functions and evidence from this installation session.
    source ./renew.sh
    exit 0
  fi
  sleep 5
done
exit 0
