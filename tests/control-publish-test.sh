#!/usr/bin/env bash
# Control publication and pairing with isolated state and no host services.
set -Eeuo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
export TMPDIR="$TMP"
for var in $(compgen -v ETXR_); do unset "$var"; done
export ETXR_RUNTIME="$TMP/master" ETXR_STATE="$TMP/master/state.json"
export ETXR_SUBSCRIPTIONS="$TMP/www/subscriptions" ETXR_SYSTEMD_UNIT_DIR="$TMP/units"
export ETXR_USAGE_FILE="$TMP/usage.json" ETXR_DOMAIN_FILE="$TMP/domains.json"
export XRAY_BIN=/bin/true EASYTIER_CORE_BIN=/bin/true
source "$ROOT/etxr.sh"

mkdir -p "$SYSTEMD_UNIT_DIR" "$TMP/bin"
ln -s /bin/true "$TMP/bin/chown"
export PATH="$TMP/bin:$PATH"
need_root() { :; }
ensure_pair_join_tools() { :; }
install_data_helper() { :; }
ensure_control_runtime() { :; }
write_systemd_units() { :; }
xray_current_version() { printf '%s\n' "${core_version:-26.12.22}"; }
xray_wait_ready() { [[ "$fault" != listener ]]; }
configure_ufw_from_state() { :; }
cmd_backup() { :; }
nginx_process_running() { return 1; }
nginx_systemd_master_pid() { :; }
ip() { printf '10.100.0.1\n'; }
detect_public_ipv4() { printf '192.0.2.2\n'; }
local_ipv4_for_address() { printf '0.0.0.0\n'; }
systemctl() {
  case "$1" in
    is-active|is-enabled) return 1 ;;
    restart)
      if [[ "$2" == etxr-control.service ]]; then
        if [[ -e "$live" ]]; then
          cmp "$live" "$TMP/previous" || die "published before service restart"
        fi
        case "$fault" in
          restart) return 1 ;;
          publish) mv "$GENERATED_DIR/control/nodes" "$TMP/unavailable" ;;
        esac
      fi ;;
  esac
}

fault=""
live="$CONTROL_DIR/nodes/b1.json"
preview="$GENERATED_DIR/control/nodes/b1.json"
cmd_init --name master --role gateway --domain master.example.com \
  --nginx-mode disabled --xray-config "$TMP/live/xray.json" \
  --sing-box-config "$TMP/live/sing-box.json"
cmd_cluster_master_init --endpoint 192.0.2.1
cmd_pair_create --name b1 --no-xhttp --no-reality --no-hy2 >/dev/null
fingerprint="$(pair_public_fingerprint)"
first="$(<"$RUNTIME_DIR/pairs/b1.id")"
bundle="$(pair_decode "$first" "$fingerprint")"
jq -e '.users == [] and (.control.base_url | startswith("https://master.example.com/"))' \
  <<<"$bundle" >/dev/null
if validate_pair_bundle "$(jq 'del(.users)' <<<"$bundle")"; then
  die "accepted missing users"
fi
for port in 0 65536; do
  if validate_pair_bundle "$(jq --arg port "$port" \
    '.control.base_url = ("https://master.example.com:" + $port + "/control")' <<<"$bundle")"; then
    die "accepted invalid port"
  fi
done

cmd_user_add --name alice --nodes master/xhttp/b1 >/dev/null
cmd_user_add --name wildcard --nodes '*' >/dev/null
jq -e '.users[1].hy2_password != "" and .users[0].hy2_password == ""' "$STATE_FILE" >/dev/null
state_update '.users[1].hy2_password = ""'
state_update '.nginx.tls_port = 8443'
cmd_pair_create --name b2 --private-relay-port 19001 --no-xhttp --no-reality --no-hy2 >/dev/null
jq -e '.users[1].hy2_password != "" and .users[0].hy2_password == ""' "$STATE_FILE" >/dev/null
cmd_pair_renew b1 >/dev/null
for worker in b1 b2; do
  pair_decode "$(<"$RUNTIME_DIR/pairs/$worker.id")" "$fingerprint" |
    jq -e --slurpfile state "$STATE_FILE" '
      .users == $state[0].users and
      .control.base_url == ("https://master.example.com:8443" + $state[0].control.base_path)
    ' >/dev/null
done

(
  renewed="$(<"$RUNTIME_DIR/pairs/b1.id")"
  STATE_FILE="$TMP/worker/custom.json"
  GENERATED_DIR="$TMP/worker/generated"
  cmd_pair_join --prepare-only --fingerprint "$fingerprint" "$renewed" >/dev/null
  jq -e '.users[0].name == "alice" and (.control.agent.base_url | contains(":8443/"))' \
    "$STATE_FILE" >/dev/null
  cp "$STATE_FILE" "$TMP/before-failure"
  if (cmd_apply() { die "worker apply failed"; }; cmd_control_apply <<<"[]") 2>"$TMP/error"; then
    die "unexpected worker success"
  fi
  grep -q 'worker apply failed' "$TMP/error"
  cmp "$STATE_FILE" "$TMP/before-failure"
  (DRY_RUN=1; cmd_control_apply --prepare-only <<<"[]")
  cmp "$STATE_FILE" "$TMP/before-failure"
  cmd_control_apply --prepare-only <<<"[]"
  jq -e '.users == []' "$STATE_FILE" >/dev/null
  printf 'old\n' >"$TMP/worker/control-version"
  printf '123\n' >"$TMP/worker/control-issued-at"
  cmd_pair_join --prepare-only --fingerprint "$fingerprint" "$first" >/dev/null
  jq -e '.users == []' "$STATE_FILE" >/dev/null
  [[ ! -e "$TMP/worker/control-version" && ! -e "$TMP/worker/control-issued-at" ]]
  [[ "$STATE_LOCK_DEPTH" == 0 ]]
)

cmd_control_status >"$TMP/pending"
grep -q $'b1\t-\t-' "$TMP/pending"
cmd_render
jq -e '.users[0].name == "alice"' "$preview" >/dev/null
cmd_validate
[[ ! -e "$live" ]]
if (core_version=26.3.27; cmd_apply) 2>"$TMP/error"; then die "applied with old core"; fi
grep -Fq '要求 Xray 26.12.22' "$TMP/error"
[[ ! -e "$live" ]]
cmd_apply
cmp "$live" "$preview"
cp "$live" "$TMP/previous"
[[ -s "$CONTROL_DIR/nodes/b2.json" ]]

cmd_pair_remove b2
cmd_user disable alice
if (cmd_render --out "$RUNTIME_DIR") 2>"$TMP/error"; then
  die "render accepted the live control directory"
fi
grep -Fq '已发布控制配置重叠' "$TMP/error"
cmd_render
jq -e '.users[0].enabled == false' "$preview" >/dev/null
cmd_validate
cmd_control_status >"$TMP/status"
grep -Fq "$(jq -r '.version[:12]' "$live")" "$TMP/status"
(DRY_RUN=1; cmd_apply)
cmp "$live" "$TMP/previous"
[[ -s "$CONTROL_DIR/nodes/b2.json" ]]

for fault in listener restart publish; do
  if (cmd_apply) 2>"$TMP/error"; then die "unexpected success: $fault"; fi
  case "$fault" in
    listener) grep -Fq "Xray 进程或监听未稳定" "$TMP/error" ;;
    restart) grep -Fq "WSS 控制服务重启失败" "$TMP/error" ;;
    publish) grep -Fq "控制配置发布失败" "$TMP/error" ;;
  esac
  cmp "$live" "$TMP/previous"
  [[ -s "$CONTROL_DIR/nodes/b2.json" ]]
done
fault=""
cmd_apply
cmp "$live" "$preview"
jq -e '.users[0].enabled == false' "$live" >/dev/null
[[ ! -e "$CONTROL_DIR/nodes/b2.json" ]]
cp "$live" "$TMP/previous"
cmd_pair_remove b1
cmd_apply
[[ -d "$CONTROL_DIR/nodes" && ! -e "$live" ]]
[[ "$STATE_LOCK_DEPTH" == 0 ]]

cmd_route_add --name local --path /direct --port 20701
cmd_user_add --name expiring --nodes master/xhttp/local \
  --expires "$(date -u -d '+1 day' +%FT%TZ)" >/dev/null
cmd_apply
[[ -s "$RUNTIME_DIR/next-expiry" ]]
jq -e 'any(.inbounds[].settings.clients[]?; .email == "expiring@local")' \
  "$TMP/live/xray.json" >/dev/null
# Simulate the deadline passing. Never publish changes still pending in state.
state_update '.users[-1].expires_at = "2020-01-01T00:00:00Z"'
sed -i 's/^[0-9]* /1 /' "$RUNTIME_DIR/next-expiry"
if (cmd_user_expire) 2>"$TMP/error"; then die "applied pending changes"; fi
grep -q "尚未应用" "$TMP/error"
printf '1 %s\n' "$(sha256sum "$ETXR_STATE" | cut -d' ' -f1)" >"$RUNTIME_DIR/next-expiry"
cmd_user_expire
[[ ! -f "$RUNTIME_DIR/next-expiry" ]]
jq -e 'all(.inbounds[].settings.clients[]?; .email != "expiring@local")' \
  "$TMP/live/xray.json" >/dev/null
[[ "$STATE_LOCK_DEPTH" == 0 ]]
printf 'control-publish-test: PASS\n'
