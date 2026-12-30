#!/usr/bin/env bash
set -Eeuo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# shellcheck source=etxr.sh
source "$ROOT/etxr.sh"

failures=0
warnings=0
health_result 0 "failure-counter" >/dev/null
health_result 2 "warning-counter" >/dev/null
[[ "$failures" == 1 ]]
[[ "$warnings" == 1 ]]

ss() {
  printf '%s\n' \
    'LISTEN 0 4096 127.0.0.1:18000 0.0.0.0:* users:(("xray",pid=123,fd=7))' \
    'UNCONN 0 0 64.83.27.18:443 0.0.0.0:* users:(("sing-box",pid=124,fd=11))'
}
listener_address_owned tcp 127.0.0.1 18000 xray
listener_address_owned udp 64.83.27.18 443 sing-box
if listener_address_owned udp 64.83.27.19 443 sing-box; then
  echo 'listener address matching is too loose' >&2
  exit 1
fi
if listener_address_owned tcp 27.0.0.1 18000 xray ||
   listener_address_owned tcp 127.0.0.1 18000 xray 12; then
  echo 'listener matched an address suffix or PID prefix' >&2
  exit 1
fi
unset -f ss

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
  -nodes -days 30 -subj '/CN=health.example' \
  -addext 'subjectAltName=DNS:health.example' \
  -keyout "$TMP/good.key" -out "$TMP/good.crt" >/dev/null 2>&1
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 \
  -nodes -days 30 -subj '/CN=other.example' \
  -addext 'subjectAltName=DNS:other.example' \
  -keyout "$TMP/other.key" -out "$TMP/other.crt" >/dev/null 2>&1

health_certificate "$TMP/good.crt" "$TMP/good.key" health.example >"$TMP/cert.out"
grep -q 'TLS 证书' "$TMP/cert.out"
grep -Eq '匹配|剩余' "$TMP/cert.out"
if health_certificate "$TMP/good.crt" "$TMP/other.key" health.example >"$TMP/bad.out" 2>&1; then
  :
else
  grep -q '不匹配' "$TMP/bad.out"
fi

STATE_FILE="$TMP/state.json"
RUNTIME_DIR="$TMP/runtime"
GENERATED_DIR="$TMP/custom-generated"
XRAY_BIN=xray
SING_BOX_BIN=sing-box
mkdir "$GENERATED_DIR"
live="$TMP/live.json"
printf '%s\n' '{"inbounds":[
  {"tag":"api-in","listen":"127.0.0.1","port":18182},
  {"tag":"hy2-bridge-in","listen":"127.0.0.1","port":18183}
]}' >"$live"
cp "$live" "$GENERATED_DIR/xray.json"
scenario=ready
systemctl() {
  if [[ "$1" == show ]]; then echo 123; fi
}
ss() {
  echo 'LISTEN 0 4096 127.0.0.1:18182 0.0.0.0:* users:(("xray",pid=123,fd=7))'
  if [[ "$scenario" != missing-bridge ]]; then
    echo 'LISTEN 0 4096 127.0.0.1:18183 0.0.0.0:* users:(("xray",pid=123,fd=8))'
  fi
  if [[ -s "$TMP/probe-pid" ]]; then
    printf 'LISTEN 0 4096 127.0.0.1:23456 0.0.0.0:* users:(("%s",pid=%s,fd=9))\n' \
      "$(<"$TMP/probe-owner")" "$(<"$TMP/probe-pid")"
  fi
}
fake_probe() {
  local owner="$1"
  shift
  if [[ "$1" == check || "$2" == -test ]]; then
    [[ "$scenario" == menu || ( "$scenario" != invalid && "$*" == "run -test -config $live" ) ]]
    return
  fi
  [[ "$scenario" != startup && "$1 $2" == "run -c" ]] || return 1
  echo "$owner" >"$TMP/probe-owner"
  echo "$BASHPID" >"$TMP/probe-pid"
  exec sleep 15
}
xray() { fake_probe xray "$@"; }
sing-box() { fake_probe sing-box "$@"; }
curl() {
  case "$scenario" in
    runtime) kill "$(<"$TMP/probe-pid")"; sleep 0.1; echo 204 ;;
    http) echo 503 ;;
    transfer) echo 200; return 28 ;;
    *) echo 204 ;;
  esac
}
failures=0
health_xray_config "$live" >"$TMP/config"
[[ "$failures" == 0 ]]
grep -q 'live/generated 一致' "$TMP/config"
scenario=missing-bridge
health_xray_config "$live" >"$TMP/config"
[[ "$failures" == 1 ]]
grep -q 'hy2-bridge-in' "$TMP/config"

for scenario in invalid startup runtime http transfer ready; do
  rc=0
  health_run_proxy_probe "$XRAY_BIN" "$live" 23456 http://test.invalid || rc=$?
  case "$scenario" in
    invalid) [[ "$rc" == 2 && "$HEALTH_PROXY_RESULT" == *配置检查失败* ]] ;;
    startup) [[ "$rc" == 2 && "$HEALTH_PROXY_RESULT" == *启动失败* ]] ;;
    runtime) [[ "$rc" == 2 && "$HEALTH_PROXY_RESULT" == *运行中退出* ]] ;;
    http) [[ "$rc" == 1 && "$HEALTH_PROXY_RESULT" == *503* ]] ;;
    transfer) [[ "$rc" == 1 && "$HEALTH_PROXY_RESULT" == *'curl 28'* ]] ;;
    ready) [[ "$rc" == 0 && "$HEALTH_PROXY_RESULT" == *204* ]] ;;
  esac
done

jq -n --arg live "$live" '{
  schema_version:1, node:{name:"local",role:"gateway",domain:"test.invalid"},
  xray:{config_path:$live,routes:[range(1;7) | {name:("route"+tostring)}]},
  users:[{name:"test",enabled:true,hy2_password:"test"}]
}' >"$STATE_FILE"
clear_screen() { :; }
menu_pause() { :; }
menu_confirm() { return 1; }
address_is_local() { return 0; }
first_local_address_for_host() { echo 127.0.0.1; }
health_system() { :; }
validate_state_semantics() { return 0; }
health_free_local_port() { echo 23456; }
subscription_entry_from_state() {
  jq -nc 'range(1;7) | {node:{name:("node"+tostring)}, hysteria2:{enabled:true}}'
}
subscription_worker_entries() { :; }
cmd_client() {
  [[ "$3" != route1 ]] || die "fixture: failed to generate client"
}
scenario=menu
menu_health_check >"$TMP/menu"
grep -q 'route1：探针配置生成失败' "$TMP/menu"
grep -q 'route6：代理访问 204 正常' "$TMP/menu"
grep -q '1/6 条线路失败' "$TMP/menu"
grep -q 'node6 HY2：代理访问 204 正常' "$TMP/menu"
grep -q '6 个入口全部可用' "$TMP/menu"

printf 'health-check-test: PASS\n'
