#!/system/bin/sh
. /data/local/tmp/safepower/common.sh
run_safe_power '安全关机' 'shutdown' '/data/local/tmp/safepower/safe_shutdown.sh' "$1"
