#!/bin/sh
# xui first-start setup for the 3x-ui container (https://github.com/TrafXCloud/mikrotik-xui).
# "$xui install apply" puts this file, xray-template.json and xui-init.env in the data folder
# (/etc/x-ui) and starts the container with: entrypoint=/bin/sh cmd=/etc/x-ui/xui-init.sh
# Only when xui-init.env is there (a fresh install): set the panel login and the xray template.
# When xui-tls.env is there ("$xui tls apply|off"): turn self-signed https for the panel on or off.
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

# "$xui tls apply|off" puts xui-tls.env here (XUI_TLS=on|off, XUI_TLS_IP=<router public ip>)
# and restarts the container. The key is made here and never leaves the data folder.
# Only the panel gets the certificate: subscription stays http (v2ray apps refuse self-signed).
xui_db() {
  python3 - "$@" <<'EOF'
import sqlite3, sys
c = sqlite3.connect("/etc/x-ui/x-ui.db")
for kv in sys.argv[1:]:
    k, v = kv.split("=", 1)
    if c.execute("update settings set value=? where key=?", (v, k)).rowcount == 0:
        c.execute("insert into settings(key, value) values(?, ?)", (k, v))
c.commit()
EOF
}
if [ -f "$D/xui-tls.env" ]; then
  XUI_TLS=""
  XUI_TLS_IP=""
  . "$D/xui-tls.env"
  rm -f "$D/xui-tls.env"
  if [ "$XUI_TLS" = "on" ] && [ -n "$XUI_TLS_IP" ]; then
    mkdir -p "$D/tls"
    # a new certificate only when there is none yet or the router ip changed
    if [ ! -s "$D/tls/panel.crt" ] || [ "$(cat "$D/tls/panel.ip" 2>/dev/null)" != "$XUI_TLS_IP" ]; then
      openssl req -x509 -newkey rsa:2048 -nodes -days 825 -subj "/CN=$XUI_TLS_IP" \
        -addext "subjectAltName=IP:$XUI_TLS_IP" -addext "extendedKeyUsage=serverAuth" \
        -keyout "$D/tls/panel.key.new" -out "$D/tls/panel.crt.new" >/dev/null 2>&1 \
        && mv "$D/tls/panel.key.new" "$D/tls/panel.key" && mv "$D/tls/panel.crt.new" "$D/tls/panel.crt" \
        && chmod 600 "$D/tls/panel.key" && echo "$XUI_TLS_IP" > "$D/tls/panel.ip"
    fi
    if [ -s "$D/tls/panel.crt" ] && [ "$(cat "$D/tls/panel.ip" 2>/dev/null)" = "$XUI_TLS_IP" ] \
      && xui_db "webCertFile=$D/tls/panel.crt" "webKeyFile=$D/tls/panel.key" "subCertFile=" "subKeyFile="; then
      echo "xui-tls: panel https on for $XUI_TLS_IP"
    else
      echo "xui-tls: could not turn panel https on"
    fi
  elif [ "$XUI_TLS" = "off" ]; then
    if [ ! -f "$D/x-ui.db" ] || xui_db "webCertFile=" "webKeyFile=" "subCertFile=" "subKeyFile="; then
      rm -rf "$D/tls"
      echo "xui-tls: panel https off"
    else
      echo "xui-tls: could not turn panel https off"
    fi
  fi
fi

exec /app/DockerEntrypoint.sh
