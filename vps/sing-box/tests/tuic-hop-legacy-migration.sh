#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$(mktemp -d)
trap 'rm -rf "$root"' EXIT
is_core_dir=$root/etc/sing-box
TUIC_HOP_BASE_DIR=$root/etc/tuic-port-hopping
TUIC_HOP_INSTANCE_DIR=$TUIC_HOP_BASE_DIR/instances
TUIC_HOP_NFT_RULE_DIR=$root/etc/nftables.d
TUIC_HOP_APPLY_SCRIPT=$root/usr/local/sbin/apply-tuic-port-hopping.sh
TUIC_HOP_SYSTEMD_TEMPLATE=$root/etc/systemd/system/tuic-port-hopping@.service
TUIC_HOP_SKIP_NFT=1
TUIC_HOP_SKIP_SYSTEMD=1
IS_BACKUP_ROLLBACK_SKIP_SERVICES=true
. src/backup.sh
. src/tuic.sh
. src/tuic_port_hopping.sh
mkdir -p "$TUIC_HOP_INSTANCE_DIR" "$(dirname "$TUIC_HOP_APPLY_SCRIPT")" "$(dirname "$TUIC_HOP_SYSTEMD_TEMPLATE")"
echo old-script >"$TUIC_HOP_APPLY_SCRIPT"
echo old-template >"$TUIC_HOP_SYSTEMD_TEMPLATE"
cfg=$TUIC_HOP_INSTANCE_DIR/10443.env
cat >"$cfg" <<'LEGACY'
# TUIC Port-Hopping 实例配置
REAL_PORT="10443"
RANGE_START="52100"
RANGE_END="52500"
NFT_TABLE_NAME="tuic_hopping_10443"
NFT_RULE_FILE="/etc/nftables.d/tuic-port-hopping-10443.nft"
UPDATED_AT="2026-05-04"
LEGACY
cp "$cfg" "$root/before"
systemctl() { echo "$*" >>"$root/actions"; }
ufw() { echo ufw >>"$root/actions"; }
tuic_hop_command_exists() { [[ $1 == ufw ]]; }
tuic_hop_is_udp_port_listening() { [[ $1 == 10443 ]]; }

tuic_main hop refresh-runtime
[[ $(cat "$root/actions") == daemon-reload ]]
cmp "$cfg" "$root/before"
[[ -x $TUIC_HOP_APPLY_SCRIPT && ! -e $TUIC_HOP_NFT_RULE_DIR ]]
manifest=$IS_LAST_BACKUP_TXN_DIR/manifest.json
rollback_validate_manifest "$manifest"
jq -e --arg a "$TUIC_HOP_APPLY_SCRIPT" --arg b "$TUIC_HOP_SYSTEMD_TEMPLATE" \
    '[.files[].path] == [$a,$b]' "$manifest" >/dev/null
rollback_latest_backup --yes >/dev/null
[[ $(cat "$TUIC_HOP_APPLY_SCRIPT") == old-script && $(cat "$TUIC_HOP_SYSTEMD_TEMPLATE") == old-template ]]
cmp "$cfg" "$root/before"

TUIC_HOP_SKIP_UFW=1
tuic_main hop update 10443 >"$root/log" 2>&1
manifest=$IS_LAST_BACKUP_TXN_DIR/manifest.json
rollback_validate_manifest "$manifest"
jq -e --arg env "$cfg" --arg nft "$(tuic_hop_get_nft_rule_file 10443)" \
    --arg a "$TUIC_HOP_APPLY_SCRIPT" --arg b "$TUIC_HOP_SYSTEMD_TEMPLATE" \
    '[.files[].path] == [$a,$b,$env,$nft]' "$manifest" >/dev/null
[[ $(tuic_hop_read_env_value "$cfg" RANGE_START) == 52100 ]]
[[ $(tuic_hop_read_env_value "$cfg" RANGE_END) == 52500 ]]
[[ $(tuic_hop_read_env_value "$cfg" HOP_INTERVAL) == 30 ]]
rollback_latest_backup --yes >/dev/null
cmp "$cfg" "$root/before"
[[ ! -e $(tuic_hop_get_nft_rule_file 10443) ]]
echo 'HOP_INTERVAL="45"' >>"$cfg"
tuic_main hop update 10443 >"$root/log" 2>&1
[[ $(tuic_hop_read_env_value "$cfg" HOP_INTERVAL) == 45 ]]
tuic_hop_parse_enable_update_args update 10443 --range auto --interval 60
[[ $TUIC_HOP_RANGE_ARG == auto && $TUIC_HOP_INTERVAL == 60 ]]
echo '[PASS] legacy TUIC hopping migration'
