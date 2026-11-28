#!/bin/bash
# ===== MANUAL FILL AREA (start) =====
require_filled() {
  local name=$1 val=$2
  if [[ -z $val || $val == *'<FILL IN'* ]]; then
    echo "[ERROR] ${name} is not filled in, script exited." >&2
    exit 1
  fi
}
hostIP1=""        #  IP 
LOCAL_DOMAIN=""   # Initial domain written at install (usually localhost)
URL_SCHEME=""     # Protocol (usually http)
hostIP2=""   #  WAF IP
require_filled hostIP1       "$hostIP1"       "Server public IP / domain"
require_filled LOCAL_DOMAIN  "$LOCAL_DOMAIN"  "Initial domain at install"
require_filled URL_SCHEME    "$URL_SCHEME"    "Protocol"
# ===== MANUAL FILL AREA (end) =====
NC_CONFIG_PHP="/nextcloud/nextcloud_app/config/config.php"  # Absolute path to config.php (fixed)

if [[ $UID -ne 0 ]]; then
  echo "[ERROR] Must be root."
  exit 1
fi

sed -i "s/$LOCAL_DOMAIN/$hostIP1/" "$NC_CONFIG_PHP"
sed -i "s#${URL_SCHEME}://$hostIP1#${URL_SCHEME}://${LOCAL_DOMAIN}#" "$NC_CONFIG_PHP"

if [[ -n $hostIP2 ]]; then
  sed -i "/$hostIP1/a\    1 => '$hostIP2'," "$NC_CONFIG_PHP"
fi
echo "[SUCCESS] Trust domain config completed."
