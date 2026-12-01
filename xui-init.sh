#!/bin/sh
# xui first-start setup for the 3x-ui container (https://github.com/TrafXCloud/mikrotik-xui).
# "$xui install apply" puts this file, xray-template.json and xui-init.env in the data folder
# (/etc/x-ui) and starts the container with: entrypoint=/bin/sh cmd=/etc/x-ui/xui-init.sh
# Only when xui-init.env is there (a fresh install): set the panel login and the xray template.
# When xui-tls.env is there ("$xui tls ..."): set the panel's tls mode (proxy / self / off).
# and the subscription links with the public sub port; xui-sub.txt records the link base it set.
# Then it always runs the image's normal entrypoint.
D=/etc/x-ui
cd /app || exit 1

if [ -f "$D/xui-init.env" ]; then
  . "$D/xui-init.env"
  echo "xui-init: setting panel login for $XUI_USER"
  /app/x-ui setting -username "$XUI_USER" -password "$XUI_PASS" >/dev/null 2>&1 || echo "xui-init: could not set the login"
  if [ -f "$D/xray-template.json" ]; then
    # the template lives in the panel database: set it through the panel API, on a short private run
    T=$(/app/x-ui setting -getApiToken 2>/dev/null | sed -n 's/^apiToken: //p')
    P=$(/app/x-ui setting -show 2>/dev/null | sed -n 's/^port: //p')
    /app/x-ui >/dev/null 2>&1 &
    PID=$!
    OK=""
    i=0
    while [ $i -lt 30 ]; do
      sleep 1
      i=$((i + 1))
      R=$(curl -s -m 5 -H "Authorization: Bearer $T" -X POST --data-urlencode "xraySetting@$D/xray-template.json" "http://127.0.0.1:${P:-2053}/panel/api/xray/update" 2>/dev/null)
      case "$R" in *'"success":true'*) OK=1; break ;; esac
    done
    kill $PID 2>/dev/null
    wait $PID 2>/dev/null
    if [ -n "$OK" ]; then echo "xui-init: xray template set"; else echo "xui-init: could not set the xray template: $R"; fi
  fi
  # the password must not stay on disk
  rm -f "$D/xui-init.env"
fi

# "$xui tls ..." puts xui-tls.env here and restarts the container. XUI_TLS is one of:
#   proxy  Caddy in front (Let's Encrypt): the panel serves plain http to Caddy only, and the
#          subscription links it hands out are https://<host>:<sub port> (XUI_TLS_SUBPORT)
#   self   self-signed certificate made here (the key never leaves the data folder); the
#          subscription stays http, since v2ray apps refuse self-signed certificates
#   off    plain http
# XUI_TLS_IP is the router's public ip, XUI_TLS_HOST what Caddy's certificate is for (that ip, or
# a domain: "$xui tls apply <domain>"), XUI_TLS_PROXY the ip Caddy talks to the panel from.
# The public sub port (XUI_TLS_SUBPORT) is not the one inside (2096), and the panel builds its
# links from the inside one when subURI is empty: so the links are set in every mode.
xui_tls_db() {
  python3 - "$@" <<'EOF'
import re, sqlite3, sys
mode, ip, subport, proxy, crt, key = sys.argv[1:7]
c = sqlite3.connect("/etc/x-ui/x-ui.db")
def get(k, d=""):
    r = c.execute("select value from settings where key=?", (k,)).fetchone()
    return r[0] if r and r[0] else d
def put(k, v):
    if c.execute("update settings set value=? where key=?", (v, k)).rowcount == 0:
        c.execute("insert into settings(key, value) values(?, ?)", (k, v))
base = ""
if ip and subport:
    base = "%s://%s:%s" % ("https" if mode == "proxy" else "http", ip, subport)
mine = re.compile(r"^https?://[0-9]{1,3}(\.[0-9]{1,3}){3}:[0-9]+")
# the base set last time (it can hold a domain, which the ip pattern above does not catch)
old = ""
try:
    old = open("/etc/x-ui/xui-sub.txt").read().strip()
except OSError:
    pass
uris = {"subURI": "subPath", "subJsonURI": "subJsonPath", "subClashURI": "subClashPath"}
defaults = {"subPath": "/sub/", "subJsonPath": "/json/", "subClashPath": "/clash/"}
put("webCertFile", crt if mode == "self" else "")
put("webKeyFile", key if mode == "self" else "")
put("subCertFile", "")
put("subKeyFile", "")
for u, pth in uris.items():
    p = get(pth, defaults[pth])
    cur = get(u)
    m = mine.match(cur)
    # proxy: always (Caddy has the sub port); otherwise only an empty link or one xui set
    # (<ip>:<port> or the base set last time, + the panel's own path); a link the admin typed stays
    if mode == "proxy" or not cur or (m and cur[m.end():] == p) or (old and cur == old + p):
        put(u, base + p if base else "")
if mode == "proxy":
    put("trustedProxyCIDRs", proxy + "/32")
elif get("trustedProxyCIDRs") == proxy + "/32":
    put("trustedProxyCIDRs", "")
c.commit()
with open("/etc/x-ui/xui-sub.txt", "w") as f:
    f.write(base + "\n")
EOF
}
if [ -f "$D/xui-tls.env" ]; then
  XUI_TLS=""
  XUI_TLS_IP=""
  XUI_TLS_HOST=""
  XUI_TLS_SUBPORT="2096"
  XUI_TLS_PROXY=""
  . "$D/xui-tls.env"
  rm -f "$D/xui-tls.env"
  [ "$XUI_TLS" = "on" ] && XUI_TLS="self"
  [ -n "$XUI_TLS_HOST" ] || XUI_TLS_HOST="$XUI_TLS_IP"
  OK=""
  if [ "$XUI_TLS" = "self" ] && [ -n "$XUI_TLS_IP" ]; then
    mkdir -p "$D/tls"
    # a new certificate only when there is none yet or the router ip changed
    if [ ! -s "$D/tls/panel.crt" ] || [ "$(cat "$D/tls/panel.ip" 2>/dev/null)" != "$XUI_TLS_IP" ]; then
      openssl req -x509 -newkey rsa:2048 -nodes -days 825 -subj "/CN=$XUI_TLS_IP" \
        -addext "subjectAltName=IP:$XUI_TLS_IP" -addext "extendedKeyUsage=serverAuth" \
        -keyout "$D/tls/panel.key.new" -out "$D/tls/panel.crt.new" >/dev/null 2>&1 \
        && mv "$D/tls/panel.key.new" "$D/tls/panel.key" && mv "$D/tls/panel.crt.new" "$D/tls/panel.crt" \
        && chmod 600 "$D/tls/panel.key" && echo "$XUI_TLS_IP" > "$D/tls/panel.ip"
    fi
    [ -s "$D/tls/panel.crt" ] && [ "$(cat "$D/tls/panel.ip" 2>/dev/null)" = "$XUI_TLS_IP" ] \
      && xui_tls_db self "$XUI_TLS_IP" "$XUI_TLS_SUBPORT" "$XUI_TLS_PROXY" "$D/tls/panel.crt" "$D/tls/panel.key" \
      && OK="xui-tls: panel https on (self-signed) for $XUI_TLS_IP, subscription links http://$XUI_TLS_IP:$XUI_TLS_SUBPORT"
  elif [ "$XUI_TLS" = "proxy" ] && [ -n "$XUI_TLS_IP" ] && [ -n "$XUI_TLS_PROXY" ]; then
    xui_tls_db proxy "$XUI_TLS_HOST" "$XUI_TLS_SUBPORT" "$XUI_TLS_PROXY" "" "" \
      && rm -rf "$D/tls" \
      && OK="xui-tls: panel behind caddy, subscription links https://$XUI_TLS_HOST:$XUI_TLS_SUBPORT"
  elif [ "$XUI_TLS" = "off" ]; then
    { [ ! -f "$D/x-ui.db" ] || xui_tls_db off "$XUI_TLS_IP" "$XUI_TLS_SUBPORT" "$XUI_TLS_PROXY" "" ""; } \
      && rm -rf "$D/tls" \
      && OK="xui-tls: panel https off, subscription links http://$XUI_TLS_IP:$XUI_TLS_SUBPORT"
  fi
  if [ -n "$OK" ]; then echo "$OK"; else echo "xui-tls: could not set tls mode $XUI_TLS"; fi
fi

exec /app/DockerEntrypoint.sh
