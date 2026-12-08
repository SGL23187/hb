#!/usr/bin/env bash
# hb 的行为护栏。原则：**默认全离线**，不连 NAS、不碰 home1，能跑在任何一台机器上。
#   bash tests/run.sh          离线用例（秒级）
#   bash tests/run.sh --online 加跑需要网络的（ssh / tailscale）
#
# 为什么要有它：hb 以前是"改完手跑一遍"就算验收。自从拆成 src/*.sh 之后，
# 单条命令的回归就应该是可重放的，而不是靠记忆。
set -u
cd "$(dirname "$0")/.."

PASS=0; FAIL=0; FAILED=()
ok()   { PASS=$((PASS+1)); printf '  ok  %s\n' "$1"; }
bad()  { FAIL=$((FAIL+1)); FAILED+=("$1"); printf '  FAIL %s\n' "$1" >&2; }
section() { printf '\n▸ %s\n' "$1"; }

# assert_contains <名字> <输出> <子串>
assert_contains() {
  if [[ $2 == *"$3"* ]]; then ok "$1"; else bad "$1（缺 '$3'）"; printf '     实际: %s\n' "$(printf '%s' "$2" | head -3)"; fi
}
assert_rc() {   # <名字> <实际退出码> <期望>
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1（退出码 $2，期望 $3）"; fi
}

ONLINE=0
[ "${1:-}" = "--online" ] && ONLINE=1

section '构建与语法'
out=$(bash build.sh 2>&1); rc=$?
assert_rc 'build.sh 能拼出 hb' "$rc" 0
bash -n hb 2>&1; assert_rc 'hb 语法' "$?" 0

section '分发器必须在文件末尾'
# 少拼一个模块的症状是「命令表里有、敲了没反应」——比报错更难查。
tail -3 hb | grep -q '^cmd_run "\$@"$'
assert_rc '分发器在最后 3 行' "$?" 0
grep -q '^exit \$?$' hb && ok '末尾有显式 exit（退出码会被透传）' || bad '末尾缺 exit' 

section 'help 与命令表一致性'
CMDS=$(grep -cE '^  "[a-z0-9|_-]+\|cmd_' hb)
HELP_OUT=$(./hb --help 2>&1)
MISSING=()
while IFS= read -r line; do
  name=$(printf '%s' "$line" | cut -d'|' -f1 | sed 's/^ *//')
  printf '%s' "$HELP_OUT" | grep -q "hb $name " || MISSING+=("$name")
done < <(grep -E '^  "[a-z0-9|_-]+\|cmd_' hb | sed 's/^ *"//; s/"$//')
if [ ${#MISSING[@]} -eq 0 ]; then ok "help 覆盖全部 $CMDS 个命令"; else bad "help 漏了: ${MISSING[*]}"; fi

section '别名（hosts）'
# 用临时 hosts 文件，测试不依赖任何本机数据 —— 公开仓库里没有真实别名
TMPH=$(mktemp); printf 'box 127.0.0.1 user=test
lab 10.0.0.9
' > "$TMPH"
export HB_HOSTS_FILE="$TMPH"
HOSTS_OUT=$(./hb hosts 2>&1)
assert_contains 'hosts 能列出第一条' "$HOSTS_OUT" 'box'
assert_contains 'hosts 能列出第二条' "$HOSTS_OUT" 'lab'
./hb hosts add __hbtest 127.0.0.2 user=test >/dev/null 2>&1
assert_rc 'hosts add 退出码' "$?" 0
grep -q '__hbtest' "$TMPH" && ok '别名已落盘' || bad '别名没写入'
./hb hosts rm __hbtest >/dev/null 2>&1
grep -q '__hbtest' "$TMPH" && bad 'rm 没删掉' || ok 'hosts rm 能删'
# 别名与子命令同名必须被拒（否则 hb <词> 的语义靠 case 顺序决定）
./hb hosts add list 1.2.3.4 >/dev/null 2>&1 && bad '允许了与子命令同名的别名' || ok '拒绝与子命令同名的别名'
unset HB_HOSTS_FILE; rm -f "$TMPH"

section '错误契约（报错必须含"怎么修"）'
ERR=$(./hb definitely-not-a-command 2>&1); RC=$?
[ $RC -ne 0 ] && ok '未知命令返回非零' || bad '未知命令返回 0'
assert_contains '未知命令给了有用提示' "$ERR" 'hb hosts add'

section '静态检查（函数定义顺序）'
if command -v python3 >/dev/null; then
  python3 check_fn_order.py hb >/dev/null 2>&1
  assert_rc 'check_fn_order.py' "$?" 0
else
  echo '  skip  无 python3'
fi

section '平台层（src/05-platform.sh）'
# 这一步针对真 bug：MSYS 会把参数里的 "/" 改写成 Windows 路径
if [[ "$(uname -s 2>/dev/null)" == MINGW* || "$(uname -s 2>/dev/null)" == MSYS* ]]; then
  grep -q 'MSYS_NO_PATHCONV=1' hb
  assert_rc '产物里带 MSYS 路径改写防护' "$?" 0
  # 运行 hb 时环境变量必须已导出（否则子进程仍会拿到被改写的路径）
  ./hb hosts >/dev/null 2>&1
  assert_rc '加防护后 hosts 仍正常' "$?" 0
else
  echo '  skip  非 MSYS 平台（此坑只在 Windows 上出现）'
fi

section '跨平台端口探针（别再退回 nc -z）'
# 真 bug：MSYS 没有 nc，`nc -z ... 2>/dev/null` 静默失败 → "端口在监听"报成"未监听"
grep -q '^port_open()' hb
assert_rc 'port_open 存在于产物' "$?" 0
BAD_NC=$(grep -n 'nc -z' hb | grep -v 'port_open' | grep -v '^[0-9]*: *#' | grep -vc 'timeout "$tmo" nc -z' || true)
[ "$BAD_NC" = "0" ] && ok '没有绕过 port_open 的裸 nc -z' || bad "还有 $BAD_NC 处裸 nc -z"
# 行为：关着的端口必须判"不通"（端口 1 不会有服务）
eval "$(sed -n '/^port_open()/,/^}/p' hb)" 2>/dev/null || true
port_open 127.0.0.1 1 1; assert_rc 'port_open 对关闭端口返回非零' "$?" 1

section 'hb put / get'
HELP2=$(./hb --help 2>&1)
assert_contains 'help 有 put' "$HELP2" 'hb put'
assert_contains 'help 有 get' "$HELP2" 'hb get'
ERR2=$(./hb put 2>&1); RC2=$?
[ $RC2 -ne 0 ] && ok 'put 缺参数时非零退出' || bad 'put 缺参数返回 0'
assert_contains 'put 用法提示' "$ERR2" 'hb put <机器>'
# host_ssh_target 的关键契约：config 里没有的别名不能原样当 ssh Host 用
grep -q '^_ssh_conf_has_host()' hb
assert_rc '_ssh_conf_has_host 存在（避免拿 hosts 别名当 ssh 别名）' "$?" 0

section '加设备的分层方向（2026-11-16）'
# 事故①：没有上下文的 AI 从命令表里挑了字面最像「加设备」的 enroll，
#        拿到一条随本机名走的链接（<本机名>…），本机一改名就失效。
# 事故②：第一版修反了方向 —— 把 lend 说成"首选入口"，而代码里仍是 lend 调 enroll，
#        于是「能力层」里塞着整条业务流。正确方向：业务(enroll) 调 能力(lend) 调 原语。
_body() { sed -n "/^$1() {/,/^}/p" hb | sed 's/#.*//'; }
HELP3=$(./hb --help 2>&1)
ENROLL_LINE=$(printf '%s\n' "$HELP3" | grep -nE '^ +hb enroll( |$)' | head -1 | cut -d: -f1)
LEND_LINE=$(printf '%s\n' "$HELP3" | grep -nE '^ +hb lend( |$)' | head -1 | cut -d: -f1)
[ -n "$LEND_LINE" ] && [ -n "$ENROLL_LINE" ] && [ "$ENROLL_LINE" -lt "$LEND_LINE" ] \
  && ok 'help 里 enroll 在前（任务词优先）' \
  || bad "help 顺序不对（enroll=$ENROLL_LINE lend=$LEND_LINE）"
assert_contains 'enroll 说明写明了默认走 lend' "$HELP3" '默认经 hb lend 戴帽子'
assert_contains 'lend 说明自称能力层' "$HELP3" '能力层'
# 方向：业务 → 能力 → 原语，**不能反向**
_body cmd_enroll | grep -q 'cmd_lend' && ok 'enroll（业务）调用 lend（能力）' || bad 'enroll 没调 lend'
if _body cmd_lend | grep -q 'cmd_enroll'; then bad 'lend 还在调用 enroll（方向反了）'; else ok 'lend 不再调用 enroll（不再是能力调业务）'; fi
_body cmd_lend | grep -q '_dist_serve' && ok 'lend 调原语 _dist_serve' || bad 'lend 没调到原语'
_body cmd_enroll | grep -q '_dist_serve' && ok 'enroll --no-hub 才裸调原语' || bad 'enroll 缺 --no-hub 退路'
grep -q '\-\-no-hub' hb && ok '有 --no-hub 开关' || bad '没有 --no-hub'

section '给新机器起名（enroll --name / up --hostname，2026-12-01）'
# 背景：以前 enroll 没法指定新机器叫什么。它按自己的 COMPUTERNAME 注册，
# 重名时协调面再加 -1 —— 链接里印的名字、hb list 里的名字、文档里的名字
# 三处对不上；改一次还得去控制台。名字必须在**分发端**就定下来。
ENROLL_HELP=$(./hb enroll --help 2>&1)
assert_contains 'enroll help 有 --name' "$ENROLL_HELP" '--name'
UP_HELP=$(./hb up --help 2>&1); UP_RC=$?
assert_rc 'hb up --help 返回 0' "$UP_RC" 0
assert_contains 'up 支持 --hostname' "$UP_HELP" '--hostname'
# 归一化：大写转小写；非法字符 / 首尾连字符 / 超长必须当场拒绝
eval "$(sed -n '/^hb_name_norm()/,/^}/p' hb)"
[ "$(hb_name_norm 'WIN-DESK-1')" = 'win-desk-1' ] && ok '大写归一成小写' || bad 'hb_name_norm 没转小写'
hb_name_norm 'demo_desktop' >/dev/null && bad '放过了下划线' || ok '拒绝下划线'
hb_name_norm '-demo'        >/dev/null && bad '放过了前导连字符' || ok '拒绝前导连字符'
hb_name_norm 'demo-'        >/dev/null && bad '放过了尾部连字符' || ok '拒绝尾部连字符'
hb_name_norm 'demo-桌面'    >/dev/null && bad '放过了非 ASCII' || ok '拒绝非 ASCII'
LONGNAME=$(printf 'a%.0s' $(seq 1 64))
hb_name_norm "$LONGNAME"   >/dev/null && bad '放过了 64 字符' || ok '拒绝超过 63 字符'
# 非法名字必须在动手之前就死，不能先去连网
./hb up --hostname 'bad_name' >/dev/null 2>&1; assert_rc 'up 拒绝非法名字' "$?" 1
# 两条分发路径都要真的带上名字（Windows 靠环境变量，Linux 靠 up 参数）
grep -q 'HB_HOSTNAME' assets/win-bootstrap/assets/setup.src.ps1 \
  && ok 'Windows 模板读 $env:HB_HOSTNAME' || bad 'Windows 模板没读 HB_HOSTNAME'
grep -qF "\$env:HB_HOSTNAME = '%s'" hb \
  && ok 'serve 在 setup.ps1 前注入名字' || bad 'serve 没注入名字'
# 行为：把 serve.py 抽出来真跑一遍，/w 和 /l 都必须带名字
if command -v python3 >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
  T=$(mktemp -d); mkdir -p "$T/root"
  # MSYS：bash 的 /tmp 和 Windows python 的 /tmp 是两个目录（见 60-dist.sh 的注释），
  # 交给 python 的路径必须先转成 C:/… 驱动形式。
  TP="$T"
  if [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ]] && command -v cygpath >/dev/null 2>&1; then
    TP=$(cygpath -m "$T")
  fi
  python3 - hb "$TP/serve.py" <<'PY' >/dev/null 2>&1
import re, sys
s = open(sys.argv[1], encoding='utf-8').read()
m = re.search(r"cat > \"\$tmpd/serve\.py\" <<'PY'\n(.*?)\nPY\n", s, re.S)
open(sys.argv[2], 'w', encoding='utf-8').write(m.group(1))
PY
  if [ ! -s "$T/serve.py" ]; then
    bad '抽不出 serve.py'
  else
    printf '%s' 'win-desk-1' > "$T/root/hostname"
    printf 'Write-Host hi\n' > "$T/root/setup.ps1"
    printf 'hb' > "$T/root/hb"; printf 'nonce' > "$T/root/id"
    ROOTDIR="$TP/root"
    PORT=18991; SRV=""
    for _p in 18991 18992 18993; do
      PORT=$_p
      printf 'http://127.0.0.1:%s' "$PORT" > "$T/root/base_url"
      python3 "$TP/serve.py" "$ROOTDIR" "$PORT" 127.0.0.1 >/dev/null 2>&1 &
      SRV=$!
      _ready=0
      for _i in 1 2 3 4 5 6 7 8 9 10; do
        [ "$(curl -sS --max-time 1 "http://127.0.0.1:$PORT/id" 2>/dev/null)" = 'nonce' ] && { _ready=1; break; }
        sleep 0.3
      done
      [ "$_ready" = "1" ] && break
      kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null; SRV=""
    done
    if [ -z "$SRV" ]; then
      bad 'serve.py 没起来（跳过行为测试）'
    else
      W_BODY=$(curl -sS --max-time 3 "http://127.0.0.1:$PORT/w" 2>/dev/null)
      assert_contains 'Windows 引导带上了节点名' "$W_BODY" "\$env:HB_HOSTNAME = 'win-desk-1'"
      assert_contains 'Windows 引导带上了分发端地址' "$W_BODY" "\$env:HB_HUB_URL = 'http://127.0.0.1:$PORT'"
      L_BODY=$(curl -sS --max-time 3 "http://127.0.0.1:$PORT/l" 2>/dev/null)
      assert_contains 'Linux 引导带上了 --hostname' "$L_BODY" '--hostname=win-desk-1'
      # 账号回报：Windows 的账号只有它自己知道，分发端必须能收下
      assert_contains '回报接口收下账号' \
        "$(curl -sS --max-time 3 "http://127.0.0.1:$PORT/u?n=demo" 2>/dev/null)" 'ok'
      [ "$(cat "$T/root/account" 2>/dev/null)" = 'demo' ] \
        && ok '账号已落盘给 _dist_serve 读' || bad '账号没落盘'
      # 收敛边界：这文件会被当成 ssh 目标用户名，不能塞进任意字符
      curl -sS -o /dev/null --max-time 3 "http://127.0.0.1:$PORT/u?n=bad%20name" 2>/dev/null
      [ "$(cat "$T/root/account" 2>/dev/null)" = 'demo' ] \
        && ok '非法账号被拒绝（没覆盖已记下的）' || bad '非法账号被写进去了'
      kill "$SRV" 2>/dev/null; wait "$SRV" 2>/dev/null
    fi
    rm -rf "$T"
  fi
else
  echo '  skip  无 python3 或 curl'
fi

# 2026-12-01 实测：新节点是 Windows（win-desk-1），sshd 在跑、`ssh demo@ip hostname`
# 通的，但 enroll 报「sshd 未开」—— 它拿 root/ubuntu/nvidia/jetson/本机账号去猜，
# 而真正的账号是那台的本地用户名；推送还要求 `bash -ls`，那台的 bash 是 WSL。
# 判据必须改成"登不登得进去"，失败时先量 22 端口再说原因。
section '判"通不通"要看登不登得进去，不是看推没推成（2026-12-01）'
grep -q '^_ssh_can_login()' hb \
  && ok '有"能不能登录"的探针' || bad '还是只看推公钥成功与否'
CAND=$(sed -n '/^_remote_candidates()/,/^}/p' hb)
[ -n "$CAND" ] && ok '账号候选有独立来源' || bad '账号还是硬编码猜'
assert_contains '候选优先读 hosts 表的 user=' "$CAND" 'user='
assert_contains '候选里有本机账号兜底' "$CAND" 'id -un'
W_BRANCH=$(sed -n '/^_push_keys_to_new()/,/^}/p' hb)
assert_contains 'Windows 只判能登录，不推密钥' "$W_BRANCH" '公钥由安装脚本预埋'
printf '%s' "$W_BRANCH" | grep -q 'Add-WindowsCapability' \
  && bad '还在教 Windows 去装 sshd（安装脚本本来就装）' \
  || ok '不再让人装 sshd（脚本本来就装）'
FAIL_PATH=$(sed -n '/_push_keys_to_new "\$ip"/,/reported="/p' hb)
assert_contains '失败路径量了 22 端口' "$FAIL_PATH" 'port_open "$ip" 22'
assert_contains '账号不对时说清了怎么修' "$FAIL_PATH" 'user=<名字>'
# 节点在第 3 步入网、第 4~6 步才写公钥/放行 22 —— 检测那一刻必然还登不进去。
# 没有重试就等于把"正在安装"报成"登不进去"，这正是那次误报的另一半。
assert_contains '检测后给安装留了收尾时间（会重试）' "$FAIL_PATH" 't_end'

section '分发期间不许摘帽（2026-11-23）'
# 事故：_dist_serve 打印完安装命令后顺手调 cmd_sync_keys 同步名单，而它末尾那段
# 「名单分完就摘帽」在分发中也触发了 —— funnel 关掉、hostname 还原，而它的输出
# 被 >/dev/null 吞掉，屏幕上只剩下「✓ 公网可达 200」。链接一秒后就是死的，
# 进程还等满 30 分钟。判据：分发要打标记，sync-keys 见到标记必须让路。
grep -q '^  _DIST_ACTIVE=1$' hb && ok '分发中打上 _DIST_ACTIVE 标记' || bad '分发没标记 _DIST_ACTIVE'
_body cmd_sync_keys | grep -q '_DIST_ACTIVE' && ok 'sync-keys 在分发中让路（不摘帽）' || bad 'sync-keys 会摘掉分发中的帽子'

section '自诊的判据不能自相矛盾（2026-11-16）'
# 事故：22 端口在听（sshd 明明在跑）却报「SSH 服务没在听」，
# 把「账号不对」指成「服务没起」，下一步该查什么屏幕上没说。
grep -q '22 端口在听 → 问题在认证' hb && ok '端口在听时指向认证问题' || bad '仍把认证失败说成服务没起'
grep -q '通，但 SSH 服务没在听' hb && bad '旧的自相矛盾文案还在' || ok '矛盾文案已移除（只剩解释性注释）'

section 'enroll 自测要能分辨"本机被劫持"（2026-11-16）'
# 事故：本机 DNS 把短链域名解析成 198.18.x（代理 fake-ip），自测必然 000，
# 却要白等 45 轮、最后报「取不到」，让人以为服务坏了。
grep -q '198.18\.\*|198.19\.\*' hb && ok '有 fake-ip 段的短路判据' || bad '没有 fake-ip 判据'
grep -q '_enroll_peer_code' hb && ok '能借别的节点代验' || bad '没有节点代验'

section '加载期变量必须已定义（冷启动实测踩过）'
# 事故（2026-11-16，陌生人冷启动）：SSH_DIR / SSH_KEY_NAME 在重构中丢了赋值，
# 于是 -o IdentityFile=$SSH_DIR/$SSH_KEY_NAME 变成 -o IdentityFile=/，
# ssh 报 Load key "/": Is a directory + Permission denied，而 hb 的诊断
# 把原因说成"账号不对/公钥没埋"—— 方向指到了远端。空变量不报错，最难查。
grep -qE '^SSH_DIR=' hb && ok 'SSH_DIR 在加载时就赋值' || bad 'SSH_DIR 未赋值'
grep -qE '^SSH_KEY_NAME=' hb && ok 'SSH_KEY_NAME 在加载时就赋值' || bad 'SSH_KEY_NAME 未赋值'
# 只看代码行：头注释里写着这个反例（解释为什么要改），不该被算作违规
grep -v '^[[:space:]]*#' hb | grep -q 'IdentityFile=\$SSH_DIR'   && bad '执行路径仍在拼空变量（会变成 IdentityFile=/）'   || ok '执行路径不再直接拼 $SSH_DIR/$SSH_KEY_NAME'
grep -q '_hb_key=\$(hb_key_path' hb && ok '执行路径先解析出真实私钥' || bad '执行路径没走 hb_key_path'

section '自证身份（同名 hb 满天飞时唯一可靠的判据）'
VER_OUT=$(./hb --version 2>&1); VER_RC=$?
assert_rc '--version 返回 0' "$VER_RC" 0
assert_contains 'version 打出脚本绝对路径' "$VER_OUT" "$(pwd)/hb"
assert_contains 'version 打出指纹' "$VER_OUT" '指纹'
assert_contains 'version 打出行数' "$VER_OUT" '行数'

section '自助入口不该被报成失败'
./hb --help >/dev/null 2>&1; assert_rc '--help 返回 0' "$?" 0
./hb help   >/dev/null 2>&1; assert_rc 'hb help 返回 0' "$?" 0
grep -q '等同于' hb && bad '别名提示里还有"X 等同于 X"这种废话' || ok '别名提示文案正常'

if [ $ONLINE -eq 1 ]; then
  section '联网用例（可选）'
  OUT=$(./hb minas 'id -u' 2>/dev/null); RC=$?
  assert_rc 'hb minas id -u 退出码' "$RC" 0
  assert_contains 'hb minas 返回 root' "$OUT" '0'
fi

printf '\n==== %d 通过 / %d 失败 ====\n' "$PASS" "$FAIL"
if [ $FAIL -gt 0 ]; then printf '失败项：%s\n' "${FAILED[*]}"; exit 1; fi
exit 0
