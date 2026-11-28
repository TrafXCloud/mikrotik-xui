#!/bin/sh
# xui first-start setup for the 3x-ui container (https://github.com/TrafXCloud/mikrotik-xui).
# "$xui install apply" puts this file, xray-template.json and xui-init.env in the data folder
# (/etc/x-ui) and starts the container with: entrypoint=/bin/sh cmd=/etc/x-ui/xui-init.sh
# Only when xui-init.env is there (a fresh install): set the panel login and the xray template.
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

exec /app/DockerEntrypoint.sh
