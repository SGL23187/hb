#!/bin/bash
# 把本沙箱拉回 tailnet（用户态，无需 /dev/net/tun），并恢复 SSH 出口与 Funnel。
#
#   bash up.sh                 # 默认 hostname=mb-sandbox
#   HOSTNAME_TS=xxx bash up.sh
#
# 幂等：已入网、已起服务就只做状态检查。
# 适用场景：沙箱被回收/重启后 tailscaled 进程没了、SOCKS 端口不通、
#           ssh sgl 报 "Connection closed by UNKNOWN port 65535"、Funnel 公网 404。
set -u

AUTHKEY_FILE=${AUTHKEY_FILE:-/root/.config/tailscale/authkey}
STATE=/var/lib/tailscale/tailscaled.state
SOCK=/var/run/tailscale/tailscaled.sock
SOCKS=127.0.0.1:1055
HOSTNAME_TS=${HOSTNAME_TS:-mb-sandbox}
DIST=${DIST:-/workspace/jetson-net/dist}
SERVE_PORT=${SERVE_PORT:-8080}
TS="tailscale --socket=$SOCK"

# authkey 优先级：环境变量 > AUTHKEY_FILE > 网盘凭据里的明文副本
AUTHKEY=""
if [ -n "${TAILSCALE_AUTHKEY:-}" ]; then
  AUTHKEY="$TAILSCALE_AUTHKEY"
elif [ -s "$AUTHKEY_FILE" ]; then
  AUTHKEY=$(tr -d '\n' < "$AUTHKEY_FILE")
elif [ -s "$HOME/.config/win-bootstrap/credentials.json" ]; then
  AUTHKEY=$(python3 -c "import json,sys;print(json.load(open(sys.argv[1]))['authkey'])" \
            "$HOME/.config/win-bootstrap/credentials.json" 2>/dev/null)
fi

echo "==> [1/5] 检查二进制"
if ! command -v tailscale >/dev/null || ! command -v tailscaled >/dev/null; then
  echo "    缺失，安装 1.104.4 静态包"
  TMP=$(mktemp -d)
  curl -sSL --max-time 180 -o "$TMP/ts.tgz" \
    https://pkgs.tailscale.com/stable/tailscale_1.104.4_amd64.tgz || { echo "!! 下载失败"; exit 1; }
  tar -xzf "$TMP/ts.tgz" -C "$TMP"
  install -m 755 "$TMP"/tailscale_1.104.4_amd64/tailscale  /usr/local/bin/tailscale
  install -m 755 "$TMP"/tailscale_1.104.4_amd64/tailscaled /usr/local/bin/tailscaled
  rm -rf "$TMP"
fi
mkdir -p /var/lib/tailscale /var/run/tailscale

echo "==> [2/5] 启动 tailscaled（用户态 + SOCKS5 $SOCKS）"
if ! $TS status >/dev/null 2>&1; then
  if ! pgrep -x tailscaled >/dev/null; then
    nohup tailscaled --tun=userspace-networking \
      --socks5-server="$SOCKS" \
      --outbound-http-proxy-listen=127.0.0.1:1080 \
      --state="$STATE" --socket="$SOCK" --port=41641 \
      >/tmp/ts.log 2>&1 &
  fi
  for i in $(seq 1 20); do $TS status >/dev/null 2>&1 && break; sleep 1; done
fi

echo "==> [3/5] 确认入网"
if $TS status 2>&1 | grep -q "Logged out"; then
  [ -n "$AUTHKEY" ] || { echo "!! 没有可用 authkey：放一份到 $AUTHKEY_FILE，或 ~/.config/win-bootstrap/credentials.json"; exit 1; }
  $TS up --accept-dns=false --hostname="$HOSTNAME_TS" --authkey="$AUTHKEY" >/dev/null 2>&1
fi
if $TS status 2>&1 | grep -q "Logged out"; then
  echo "!! 登录失败，authkey 可能已过期或已被吊销"
  exit 1
fi
echo "    本机: $($TS ip -4)"

echo "==> [4/5] 节点视图"
# 刚起守护进程时 netmap 还没下发，status 只有本机一行，此时 ssh 会连到 UNKNOWN port
for i in $(seq 1 20); do
  [ "$($TS status 2>/dev/null | grep -c '^100\.')" -gt 1 ] && break
  sleep 1
done
$TS status | sed 's/^/    /'
echo
for h in ${PING_HOSTS:-100.113.237.37 100.67.55.35 100.65.80.63}; do
  printf "    ping %-16s : " "$h"
  timeout 25 $TS ping -c 2 "$h" 2>&1 | grep -q pong && echo OK || echo "不可达"
done

echo "==> [5/5] 托管 + Funnel"
SKILL_DIR=$HOME/.codebuddy/skills/win-remote-bootstrap
if [ -s "$SKILL_DIR/dist/setup.ps1" ] && [ ! -s "$DIST/setup.ps1" ]; then
  mkdir -p "$DIST"
  cp "$SKILL_DIR/dist/setup.ps1" "$DIST/setup.ps1"
  echo "    分发包缺失，已从 skill 目录补回"
fi
if ! ss -ltn 2>/dev/null | grep -q ":$SERVE_PORT "; then
  nohup python3 "$SKILL_DIR/scripts/serve.py" "$DIST" "$SERVE_PORT" setup.ps1 \
    >/tmp/serve.log 2>&1 &
  for i in $(seq 1 10); do ss -ltn 2>/dev/null | grep -q ":$SERVE_PORT " && break; sleep 1; done
fi
$TS funnel --bg "$SERVE_PORT" >/dev/null 2>&1
sleep 2
$TS funnel status 2>&1 | sed 's/^/    /'
SUFFIX=$($TS status --json 2>/dev/null | python3 -c "import json,sys;print(json.load(sys.stdin).get('MagicDNSSuffix','').strip('.'))" 2>/dev/null)
printf "    公网自检: "
curl -sS -m 25 -o /dev/null -w "code=%{http_code} size=%{size_download}\n" \
  "https://$HOSTNAME_TS.$SUFFIX/a" 2>&1 || echo "未通过（Funnel 首次注册要几十秒，稍后重试）"

echo "==> 完成。SSH 走 SOCKS5 $SOCKS；用法: ssh sgl \"命令\""
