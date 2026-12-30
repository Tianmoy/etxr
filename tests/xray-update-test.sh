#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT
# shellcheck source=etxr.sh
source "$ROOT/etxr.sh"

STATE_FILE="$TMP/state.json"
BACKUP_DIR="$TMP/backups"
GENERATED_DIR="$TMP/generated"
XRAY_BIN="$TMP/xray"
export TEST_CONFIG="$TMP/custom-live.json" TEST_LOG="$TMP/actions"
mkdir "$GENERATED_DIR"
jq -n --arg path "$TEST_CONFIG" '{schema_version:1,xray:{config_path:$path}}' >"$STATE_FILE"
printf '%s\n' '{"inbounds":[{"tag":"api-in","listen":"127.0.0.1","port":18182}]}' >"$TEST_CONFIG"
cp "$TEST_CONFIG" "$GENERATED_DIR/xray.json"

make_core() {
  printf '#!/usr/bin/env bash\nversion=%s\n' "$2" >"$1"
  cat >>"$1" <<'EOF'
if [[ "$1" == version ]]; then
  echo "Xray $version"
  exit 0
fi
echo "test $version $*" >>"$TEST_LOG"
[[ "$*" == "run -test -config $TEST_CONFIG" && "$CASE" != invalid ]] || exit 23
EOF
  chmod 755 "$1"
}
make_core "$XRAY_BIN" 26.1.1
need_root() { :; }
sleep() { :; }
cmd_xray_status() { :; }
download_xray_release() {
  echo download >>"$TEST_LOG"
  mkdir "$1/unpacked"
  make_core "$1/unpacked/xray" 26.12.22
  echo v26.12.22 >"$1/VERSION"
  [[ "$CASE" != download-error ]]
}
systemctl() {
  local version
  version="$(xray_current_version)"
  echo "$1 $version" >>"$TEST_LOG"
  case "$1" in
    is-active) [[ "$CASE" != inactive ]] || return 3 ;;
    show)
      if [[ "$CASE" == changed-pid && "$version" == 26.12.22 ]] &&
         (( $(grep -c '^show 26.12.22$' "$TEST_LOG") > 1 )); then
        echo 999
      else
        echo 123
      fi ;;
    restart)
      [[ "$CASE" != recovery-error && ( "$CASE" != restart-error || "$version" != 26.12.22 ) ]] ;;
    *) return 1 ;;
  esac
}
ss() {
  if [[ "$CASE" == no-listener && "$(xray_current_version)" == 26.12.22 ]]; then
    return 0
  fi
  echo 'LISTEN 0 4096 127.0.0.1:18182 0.0.0.0:* users:(("xray",pid=123,fd=7))'
}

expect_failure() {
  : >"$TEST_LOG"
  if menu_exec "$@" >"$TMP/output" 2>&1; then
    echo "unexpected success: $CASE $*" >&2
    exit 1
  fi
  [[ "$(xray_current_version)" == 26.1.1 ]]
}
export CASE=dry-run
YES=1
DRY_RUN=1
menu_exec cmd_xray_update
menu_exec cmd_xray_service_action restart
[[ ! -e "$TEST_LOG" && ! -e "$BACKUP_DIR" && ! -e "$STATE_FILE.lock" ]]
DRY_RUN=0

CASE=missing
mv "$TEST_CONFIG" "$TMP/saved"
expect_failure cmd_xray_update
[[ ! -s "$TEST_LOG" ]]
expect_failure cmd_xray_service_action restart
[[ ! -s "$TEST_LOG" ]]
mv "$TMP/saved" "$TEST_CONFIG"
CASE=download-error
expect_failure cmd_xray_update
[[ "$(cat "$TEST_LOG")" == download ]]
CASE=invalid
for action in start restart; do
  expect_failure cmd_xray_service_action "$action"
  [[ "$(cat "$TEST_LOG")" == "test 26.1.1 run -test -config $TEST_CONFIG" ]]
done
expect_failure cmd_xray_update
grep -q '^test 26.12.22 run -test -config ' "$TEST_LOG"
[[ ! -d "$BACKUP_DIR" ]]

for CASE in restart-error changed-pid no-listener; do
  expect_failure cmd_xray_update
  [[ "$(grep '^restart ' "$TEST_LOG")" == $'restart 26.12.22\nrestart 26.1.1' ]]
  [[ "$(grep -c '^show 26.1.1$' "$TEST_LOG")" == 3 ]]
done

CASE=recovery-error
expect_failure cmd_xray_update
grep -q '旧文件已恢复，但 Xray 服务未恢复' "$TMP/output"

mkdir "$TMP/release" "$TMP/assets" "$TMP/backup"
make_core "$TMP/release/xray" 26.12.22
echo old >"$TMP/assets/geoip.dat"
echo new >"$TMP/release/geoip.dat"
echo new >"$TMP/release/geosite.dat"
CASE=restart-error
expect_failure xray_activate_release "$TMP/release" "$TEST_CONFIG" "$TMP/backup" "$TMP/assets"
[[ "$(cat "$TMP/assets/geoip.dat")" == old && ! -e "$TMP/assets/geosite.dat" ]]
CASE=replace-error
mkdir "$TMP/assets/geosite.dat" "$TMP/partial-backup"
expect_failure xray_activate_release "$TMP/release" "$TEST_CONFIG" "$TMP/partial-backup" "$TMP/assets"
grep -q '替换 .*geosite.dat 失败' "$TMP/output"
[[ "$(cat "$TMP/assets/geoip.dat")" == old && "$(grep -c '^restart ' "$TEST_LOG")" == 0 ]]

for CASE in active inactive; do
  make_core "$XRAY_BIN" 26.1.1
  : >"$TEST_LOG"
  menu_exec cmd_xray_update
  [[ "$(xray_current_version)" == 26.12.22 ]]
  if [[ "$CASE" == active ]]; then
    [[ "$(grep -c '^show 26.12.22$' "$TEST_LOG")" == 3 ]]
  else
    [[ "$(grep -c '^restart ' "$TEST_LOG")" == 0 ]]
  fi
done
echo "xray-update-test: PASS"
