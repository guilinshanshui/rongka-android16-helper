#!/system/bin/sh
. /data/local/tmp/safepower/common.sh
run_safe_power '安全重启' 'reboot' '/data/local/tmp/safepower/safe_reboot.sh' "$1"
