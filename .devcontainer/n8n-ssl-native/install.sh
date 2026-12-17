#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
MODE=${1:-start}
SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
cd "$SCRIPT_DIR"
ROOT=/usr/share/tomcat-ssl-lab
KEY=$ROOT/conf/server.p12
REPO=ayush-ojha-1997/N8N
# The exact branch is provided by n8n as a nonsecret file; do not rely on a checked-out branch name.
BRANCH=$(tr -d '\r\n' < "$SCRIPT_DIR/lab-branch.txt")
[[ "$BRANCH" == n8n-ssl-native-* ]] || { echo "Invalid lab branch"; exit 1; }
STATE=$HOME/.n8n-ssl-native/"$BRANCH"
mkdir -p "$STATE"
export ROOT KEY CATALINA_HOME=/usr/share/tomcat10 CATALINA_BASE=$ROOT CATALINA_PID=$ROOT/tomcat.pid
: "${CODESPACE_NAME:?Codespace name unavailable}"
API="https://api.github.com/repos/$REPO/contents/.devcontainer/n8n-ssl-native"
export API BRANCH
# Obtain the scoped Codespaces token, never the submitted PAT. Do not print credentials.
for i in $(seq 1 12); do
  if [[ -z "${GITHUB_TOKEN:-}" ]] && command -v gh >/dev/null; then
    GITHUB_TOKEN=$(gh auth token --hostname github.com 2>/dev/null || true)
  fi
  if [[ -z "${GITHUB_TOKEN:-}" ]]; then
    GITHUB_TOKEN=$(printf 'protocol=https\nhost=github.com\npath=%s.git\n\n' "$REPO" | GIT_TERMINAL_PROMPT=0 git credential fill 2>/dev/null | sed -n 's/^password=//p' | head -1 || true)
  fi
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then break; fi
  sleep 5
done
: "${GITHUB_TOKEN:?Codespaces token unavailable; inspect creation log}"
export GITHUB_TOKEN
echo "[$(date -u +%FT%TZ)] SSL lab mode=$MODE, branch=$BRANCH, Codespace=$CODESPACE_NAME"
api() { curl --silent --show-error --fail-with-body --max-time 25 -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" -H 'X-GitHub-Api-Version: 2022-11-28' "$@"; }
publish() {
  local phase=$1 data=$2 payload old sha code f attempt
  f=$(mktemp "$STATE/.response.XXXXXX")
  for attempt in 1 2 3 4; do
    code=$(curl -sS --max-time 25 -o "$f" -w '%{http_code}' -H "Authorization: Bearer $GITHUB_TOKEN" -H 'Accept: application/vnd.github+json' "$API/$phase.json?ref=$BRANCH") || code=000
    case "$code" in
      200) sha=$(jq -r '.sha // empty' "$f");;
      404) sha="";;
      *) echo "Read $phase report failed (GitHub HTTP $code)"; sleep 3; continue;;
    esac
    payload=$(jq -n --arg branch "$BRANCH" --arg msg "SSL lab $phase" --arg content "$(printf '%s' "$data" | base64 -w0)" --arg sha "$sha" '{branch:$branch,message:$msg,content:$content} + (if $sha=="" then {} else {sha:$sha} end)')
    code=$(curl -sS --max-time 25 -o "$f" -w '%{http_code}' -X PUT -H "Authorization: Bearer $GITHUB_TOKEN" -H 'Accept: application/vnd.github+json' -H 'Content-Type: application/json' -d "$payload" "$API/$phase.json") || code=000
    if [[ "$code" == 200 || "$code" == 201 ]]; then
      echo "Published $phase.json (HTTP $code)" >&2; rm -f "$f"; return 0
    fi
    echo "Publish $phase report failed (GitHub HTTP $code): $(jq -r '.message // "request failed"' "$f" 2>/dev/null || true)" >&2
    sleep 3
  done
  rm -f "$f"
  return 1
}
generate() {
  local days=$1
  rm -f "$ROOT/conf/next.p12"
  "$JAVA_HOME/bin/keytool" -genkeypair -alias tomcat -keyalg RSA -keysize 2048 -sigalg SHA256withRSA -validity "$days" -dname 'CN=localhost, OU=Middleware Lab' -ext 'SAN=dns:localhost,ip:127.0.0.1' -storetype PKCS12 -keystore "$ROOT/conf/next.p12" -storepass lab-only-changeit -keypass lab-only-changeit
  mv "$ROOT/conf/next.p12" "$KEY"
}
start_tomcat() { "$CATALINA_HOME/bin/startup.sh"; }
measure() {
  local phase=$1 cert handshake issued expiry days fp http tls
  cert=$(mktemp); handshake=$(mktemp)
  # Do not reject a usable certificate because s_client exits nonzero on an EOF or self-signed warning.
  timeout 12 openssl s_client -connect 127.0.0.1:8443 -servername localhost -showcerts </dev/null >"$handshake" 2>/dev/null || true
  if ! openssl x509 -in "$handshake" -out "$cert" 2>/dev/null; then rm -f "$cert" "$handshake"; return 1; fi
  issued=$(openssl x509 -in "$cert" -noout -startdate | cut -d= -f2-)
  expiry=$(openssl x509 -in "$cert" -noout -enddate | cut -d= -f2-)
  days=$(( ( $(date -u -d "$expiry" +%s) - $(date -u +%s) + 86399 ) / 86400 ))
  fp=$(openssl x509 -in "$cert" -noout -fingerprint -sha256 | cut -d= -f2 | tr -d ':' | tr 'A-F' 'a-f')
  # Verify the serving endpoint itself, not just the keystore file.
  http=$(curl -ksS --max-time 10 -o /dev/null -w '%{http_code}' https://127.0.0.1:8443/) || http=000
  tls=$(sed -nE 's/^New, (TLSv[0-9.]+),.*/\1/p; s/^ *Protocol *: *(TLSv[0-9.]+).*/\1/p; s/^Protocol version: *(TLSv[0-9.]+).*/\1/p' "$handshake" | head -n1)
  rm -f "$cert" "$handshake"
  [[ "$http" == 200 && ${#fp} == 64 && -n "$tls" ]] || return 1
  jq -n --arg codespace "$CODESPACE_NAME" --arg phase "$phase" --arg issued "$issued" --arg expiry "$expiry" --arg fingerprint "$fp" --arg tls "$tls" --arg path "$KEY" --argjson days "$days" '{codespace:$codespace,phase:$phase,ok:true,days:$days,issued:$issued,expiry:$expiry,fingerprint:$fingerprint,tls:$tls,path:$path,http:200}'
}
wait_health() {
  local phase=$1 result
  for i in $(seq 1 35); do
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
    "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\"><meta name=\"viewport\" content=\"width=device-width,initial-scale=1\"><meta http-equiv=\"refresh\" content=\"10\"><title>Tomcat SSL Certificate Status</title><style>body{font:16px system-ui,sans-serif;background:#edf2f8;color:#142238;margin:0;padding:32px}main{max-width:1000px;margin:auto}h1{font-size:32px}h2{margin-top:0;font-size:20px}.status{display:inline-block;background:#173c61;color:white;padding:10px 16px;border-radius:8px}.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(260px,1fr));gap:16px;margin:24px 0}section{background:white;padding:24px;border-radius:14px;border:1px solid #d4deeb}.days{font-size:40px;font-weight:bold;color:#173c61}dt{font-weight:600;color:#52647a;margin-top:12px}dd{margin:4px 0}.fingerprint{overflow-wrap:anywhere;font-family:monospace;font-size:13px}footer{font-size:14px;color:#52647a}</style></head><body><main><h1>Tomcat SSL Certificate Status</h1><p class=\"status\">" + ($state|h) + "</p><p>Actual TLS certificate measured on localhost:8443 in Codespace " + ($current.codespace|h) + ".</p><div class=\"cards\">" + (if $original == null then panel("Current certificate — before renewal";$current) else panel("Before renewal";$original) + panel("After renewal";$current) end) + "</div><footer>Self-signed lab certificate. The dashboard is forwarded through port 8080. This is the actual Tomcat certificate on port 8443; the browser HTTPS certificate belongs to the GitHub proxy. Values are snapshots at measurement time. Page refreshes every 10 seconds.</footer></main></body></html>"
  ' >"$page" || { rm -f "$page"; return 1; }
  chmod 644 "$page"
  mv -f "$page" "$ROOT/webapps/ROOT/index.html"
}
PHASE=before
STEP=initialization
failure() {
  local line=$1
  trap - ERR
  echo "SSL lab failed: phase=$PHASE step=$STEP line=$line. Inspect ~/ssl-native.log and $ROOT/logs/catalina.out." >&2
  if command -v jq >/dev/null; then
    publish "$PHASE" "$(jq -n --arg codespace "$CODESPACE_NAME" --arg phase "$PHASE" --arg message "Failure during $STEP (line $line). Inspect ~/ssl-native.log and Tomcat logs." '{codespace:$codespace,phase:$phase,ok:false,message:$message}')" || true
  fi
}
trap 'failure $LINENO' ERR
if [[ "$MODE" == watch ]]; then
  exec 8>"$STATE/watch.lock"
  flock -n 8 || exit 0
  [[ -s "$STATE/after.json" ]] && exit 0
  PHASE=after
  STEP=approval-watcher
  BEFORE=$(cat "$STATE/before.json")
  export JAVA_HOME=$(dirname "$(dirname "$(readlink -f "$(command -v keytool)")")")
  echo "Waiting for matching administrator approval" >&2
  for i in $(seq 1 120); do
    APPROVAL=$(curl -sS --fail --max-time 15 -H "Authorization: Bearer $GITHUB_TOKEN" -H 'Accept: application/vnd.github.raw+json' "$API/approve.json?ref=$BRANCH" 2>/dev/null || true)
    if jq -e --arg space "$CODESPACE_NAME" '.codespace==$space and .approval=="renew"' <<<"$APPROVAL" >/dev/null 2>&1; then
      STEP=renewal
      source "$SCRIPT_DIR/renew.sh"
      exit 0
    fi
    sleep 5
  done
  echo "Approval watcher reached its limit without an approval" >&2
  exit 0
fi
[[ "$MODE" == start ]]
exec 9>"$STATE/start.lock"
flock -n 9 || exit 0
# postCreateCommand and postStartCommand may both execute. Do not re-measure
# or reset a ready instance while its approval watcher may be renewing it.
if [[ -s "$STATE/ready" && -s "$STATE/before.json" && -s "$CATALINA_PID" ]] && kill -0 "$(cat "$CATALINA_PID")" 2>/dev/null; then
  if [[ ! -s "$STATE/after.json" ]]; then
    setsid -f bash "$SCRIPT_DIR/install.sh" watch </dev/null >>"$HOME/ssl-native.log" 2>&1 9>&-
  fi
  echo "Lab already initialized; leaving its certificate unchanged." >&2
  exit 0
fi
STEP=dependency-installation
if [[ ! -x /usr/share/tomcat10/bin/startup.sh || ! -f /usr/share/tomcat10/skel/conf/web.xml ]] || ! command -v keytool >/dev/null || ! command -v jq >/dev/null ; then
  sudo apt-get update -qq
  # Use the distro's standalone Tomcat package and its matching configuration skeleton.
  # Avoid installing a system service whose postinst can fail inside a devcontainer.
  sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openjdk-17-jre-headless tomcat10-user openssl curl jq
fi
export JAVA_HOME=$(dirname "$(dirname "$(readlink -f "$(command -v keytool)")")")
STEP=tomcat-configuration
sudo mkdir -p "$ROOT"
sudo chown "$(id -u):$(id -g)" "$ROOT"
mkdir -p "$ROOT"/{conf,logs,temp,work,webapps/ROOT,backups}
if [[ ! -f "$ROOT/conf/server.xml" ]]; then
  for f in /usr/share/tomcat10/skel/conf/*; do [[ ! -f "$f" ]] || install -m 644 "$f" "$ROOT/conf/$(basename "$f")"; done
  cat >"$ROOT/conf/server.xml" <<'XML'
<Server port="8006" address="127.0.0.1" shutdown="SSL_LAB_STOP">
<Service name="Catalina">
<Connector port="8080" protocol="org.apache.coyote.http11.Http11NioProtocol"/>
<Connector port="8443" protocol="org.apache.coyote.http11.Http11NioProtocol" SSLEnabled="true" scheme="https" secure="true">
<SSLHostConfig protocols="TLSv1.2,TLSv1.3">
<Certificate certificateKeystoreFile="/usr/share/tomcat-ssl-lab/conf/server.p12" certificateKeystorePassword="lab-only-changeit" certificateKeystoreType="PKCS12" type="RSA"/>
</SSLHostConfig>
</Connector>
<Engine name="Catalina" defaultHost="localhost"><Host name="localhost" appBase="webapps" unpackWARs="true" autoDeploy="false" deployOnStartup="true"/></Engine>
</Service>
</Server>
XML
fi
[[ -f "$ROOT/webapps/ROOT/index.html" ]] || printf '%s\n' '<h1>Tomcat certificate check in progress</h1>' >"$ROOT/webapps/ROOT/index.html"
chmod 644 "$ROOT/webapps/ROOT/index.html"
STEP=initial-certificate
if [[ ! -s "$KEY" ]]; then generate 2; fi
STEP=tomcat-start
if ! ( [[ -s "$CATALINA_PID" ]] && kill -0 "$(cat "$CATALINA_PID")" 2>/dev/null ); then
  rm -f "$CATALINA_PID"
  start_tomcat
fi
if [[ -s "$STATE/after.json" ]]; then
  # A restart must never replace a certificate already renewed by this lab.
  STEP=restore-completed-dashboard
  AFTER=$(wait_health after)
  BEFORE=$(cat "$STATE/before.json")
  [[ "$(jq -r .fingerprint <<<"$AFTER")" == "$(jq -r .fingerprint "$STATE/after.json")" ]]
  render_dashboard "$AFTER" "$BEFORE" "Renewed — certificate verified twice"
  exit 0
fi
STEP=live-certificate-measurement
BEFORE=$(wait_health before)
[[ $(jq -r '.days' <<<"$BEFORE") == 2 ]]
STEP=dashboard
render_dashboard "$BEFORE" null "Awaiting manual renewal approval"
printf '%s\n' "$BEFORE" >"$STATE/before.json"
STEP=before-report
publish before "$BEFORE"
printf 'ready\n' >"$STATE/ready"
echo "Ready: actual TLS on 8443; dashboard on 8080; before.json published." >&2
STEP=launch-approval-watcher
# Only the approval watcher is detached. Provisioning and verification stay in lifecycle logs.
setsid -f bash "$SCRIPT_DIR/install.sh" watch </dev/null >>"$HOME/ssl-native.log" 2>&1 9>&-
