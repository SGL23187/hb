# 踩坑记录

按「症状 → 原因 → 处置」索引。所有结论都是真机实测，不是推测。

---

## 一、PowerShell 5.1 的编码

### 中文注释导致语法错误

**症状**：脚本本地看着没问题，`powershell -File xxx.ps1` 一跑就报一堆 `Unexpected token`，而且行号对不上。

**原因**：PS 5.1 的 `-File` 在没有 BOM 时按系统 ANSI 代码页（中文 Windows 是 GBK）解码。UTF-8 的中文字节被拆成两三个 GBK 字符，其中一个可能是引号或括号，整个语法树就散了。

**处置**：只走 `irm | iex`。`Invoke-RestMethod` 读 `Content-Type` 里的 `charset=utf-8`，解码是正确的。托管端必须显式声明 charset，`python -m http.server` 不声明，别用它。

### `-Encoding utf8` 写出 BOM

**症状**：用 `Out-File -Encoding utf8` 生成的文件，再被别的工具读时头部多出 `\ufeff`。

**原因**：PS 5.1 的 `utf8` 是「UTF-8 with BOM」，PS 7 才改成无 BOM。

**处置**：生成侧一律用 Python 写 `encoding="utf-8"`，别用 PowerShell 落盘。

---

## 二、PS 5.1 的语法与对象行为

### `Out-String` 把长 JSON 折断

**症状**：`tailscale status --json | Out-String` 解析报「应为 : 或 }」，行号在 37800 字符附近。

**原因**：`Out-String` 按**控制台宽度**折行，38 KB 的 JSON 被硬生生插入了换行。

**处置**：用 `(& $exe status --json) -join "\`n"` 拿原始字符串，再用 `ConvertFrom-Json`。另外必须用 `tailscale ip -4` 做后备判断——折行会把已登录的机器误判成未登录，然后重复入网，节点名被加成 `-2`、`-3`、`-4`。

### `&&` 不存在

**症状**：`cmd1 && cmd2` 报 `标记“&&”不是此版本中的有效语句分隔符`。

**原因**：PS 5.1 没有 `&&`/`||`（PS 7 才有）。

**处置**：用 `;` 或 `if ($?) { }`。

### `::new()` 是有的

`[type]::new(...)` 在 PS 5.1 可用。真正不能用的是 `??`、`?.`、三元 `?:`、`-Parallel`。

### `iex` 的错误行号指向解压器

**症状**：混淆版报错说第 3 行有问题，但源码第 3 行是注释。

**原因**：`iex` 执行的是 `scriptblock`，报错位置按**解压后重新创建**的行号算，而不是源码行号。

**处置**：排查时直接跑 `assets/setup.src.ps1`，别对着混淆版看行号。

---

## 三、短链服务商

### 短链返回 HTML 而不是脚本

**症状**：`irm <短链> | iex` 报大量语法错误，内容像是网页。

**原因**：`v.gd` 这类服务对浏览器类 UA 返回「Shortening URL」预览页（约 2.3 KB HTML），只有不带 UA 的客户端才给裸 302。而 `irm` 恰好带着 `WindowsPowerShell/5.1` 的 UA。

**处置**：实测可用的：`spoo.me`、`clck.ru`、`tinyurl.com`。不可用或超时：`v.gd`、`is.gd`、`rb.gy`、`u.nu`、`1pt.co`、`shrtco.de`。

### 省略协议等于先发一次明文请求

**症状**：`irm spoo.me/xxx` 看着能用。

**原因**：PS 5.1 对不带 scheme 的字符串按 `http://` 处理。服务端 80 端口返回 `302 → https://...`，这一跳在明文里。

**处置**：命令里永远写全 `https://`。实测 `curl -I http://mb-sandbox.tailc12ece.ts.net/a` 返回 `302 Found`，中间人可以把这条 302 改到任何地方。

---

## 四、Tailscale Funnel

### 刚开 Funnel 公网 8 次只有 1 次成功

**原因**：ingress 节点注册有延迟，DNS 已经解析但边缘还没挂上。等 45 秒左右会稳定到 8/8。

**处置**：起完 Funnel 后循环重试，别一次失败就换方案。

### TLS 握手直接报 `SSL_ERROR_SYSCALL`

**原因**：ACME 证书还在签发。Funnel 走 DNS-01，从 `tailscale cert` 到真正可用有一段空窗。

**处置**：等日志里出现 `got cert`；必要时 `tailscale cert <域名>` 手动触发一次。

### 沙箱休眠后公网地址全挂

**症状**：昨天还好的 URL，今天 `connection refused`。

**原因**：Funnel 依附于 tailscaled 进程。沙箱休眠/重建时进程被杀，serve 配置一起没了。

**处置**：重跑 `up.sh`，再 `tailscale funnel --bg 8080`。**域名本身是稳定的**（`<节点名>.<tailnet>.ts.net`），前提是新节点仍用同一个 hostname，否则会被改名成 `-1` 导致域名变化。

### 节点名被自动加后缀

**症状**：域名从 `mb-sandbox` 变成了 `mb-sandbox-1`。

**原因**：tailnet 里已存在同名节点（旧节点没删），`tailscale up` 会自动改名。

**处置**：去控制台删掉旧节点，或显式指定 `--hostname`。

---

## 五、userspace networking

### 没有 `/dev/net/tun`

**原因**：容器/沙箱环境通常没有 TUN 设备。

**处置**：`tailscaled --tun=userspace-networking --socks5-server=127.0.0.1:1055 --outbound-http-proxy-listen=127.0.0.1:1080`。所有对外连接走 SOCKS5 或 HTTP 代理。

### 内网 IP 无法直连

**症状**：`curl http://100.x.x.x:8080` 超时。

**原因**：userspace 模式下 tailscaled 不接管本机路由表，自己访问自己的 tailnet IP 走不通。

**处置**：本地调试用 `127.0.0.1`，跨机访问用 Funnel 域名。

### `socat` 报 unknown option

**处置**：`socat --experimental TCP-LISTEN:1445,fork SOCKS5-CONNECT:...`，`--experimental` 必须在最前面。

### `pkill` 杀掉了自己的 shell

**症状**：执行 `pkill -f serve.py` 之后命令直接断开，服务也没停。

**原因**：`-f` 匹配整条命令行，而当前 shell 的命令行里就含这个字符串。

**处置**：用 `pkill -x`，或先 `ps -eo pid,cmd | grep` 拿到 PID 再 `kill`。

---

## 六、Windows sshd

### 公钥写进去了还是 Permission denied

**原因**：Windows 的 OpenSSH 对管理员账户读的是 `C:\ProgramData\ssh\administrators_authorized_keys`，不是 `~/.ssh/authorized_keys`。而且这个文件必须只有 `Administrators` 和 `SYSTEM` 可写，否则 sshd 直接忽略。

**处置**：

```powershell
icacls $f /inheritance:r
icacls $f /grant "Administrators:F" "SYSTEM:F"
```

### 用户名错了报的是 Permission denied 而不是 No such user

**症状**：`ssh saber@host` 报 `Permission denied (publickey)`。

**原因**：Windows OpenSSH 对不存在的用户和密码错误返回同一个错误，避免枚举。

**处置**：先 `whoami` 确认，别瞎猜。

### UAC 和远程登录是两件事

开了 UAC 不影响 sshd 的公钥认证；但 `administrators_authorized_keys` 的权限检查是硬性的。

---

## 七、SMB / impacket

### `putFile` 参数不兼容

**原因**：新版 impacket 的 `SMBConnection.putFile` 第二个参数改成了「读取回调」而不是本地路径。

**处置**：传一个 `lambda: open(path,'rb')`。

### 空密码能进，但看不到 `C$`

**原因**：空密码/guest 会话会被映射成 Guest 令牌，共享级权限只放开 `C:\Users\Public` 这类目录。

**处置**：用 `\\host\C$\Users\Public` 中转文件，然后用目标机上的 PowerShell 自己搬。或者干脆改用本 skill 的 SSH 方案。

### 判断某个账号到底有没有密码

空密码连接成功后，`conn.isGuestSession()` 为真说明当前是 guest 映射。拿这个账号名再试一次密钥登录，如果走的是 guest 而别人的账号不是，就能反推密码状态。

---

## 八、winget

### `winget install ... | Out-Null` 卡死

**症状**：进度停在「未安装，开始安装...」，不再输出，也不结束。

**原因**：winget 把进度动画写进管道，PS 捕获输出时缓冲区对话死锁。

**处置**：别用 winget 装系统级组件。改走官方 MSI + `msiexec /i ... /qn /l*v log.txt`，然后解析日志做进度。

---

## 九、加密与混淆

### Python 和 .NET 派生出的密钥对不上

**原因**：`Rfc2898DeriveBytes(string, byte[], int)` 默认用 **HMAC-SHA1**（.NET Framework）。如果 Python 侧用了 SHA256，两边必然不同。

**处置**：`hashlib.pbkdf2_hmac("sha1", pwd, salt, iter, 32)`，与 .NET 一一对应。密码传字符串，PS 会按 UTF-8 转字节。

### AES 解出来是乱码，但密钥一样

**症状**：`TransformFinalBlock` 抛 `Padding is invalid`，或解出的文本首尾有垃圾。

**原因**：`irm` 对 `text/plain` 返回的是 **string**，而 `TransformFinalBlock` 要 **byte[]**。字符串被隐式转成 UTF-16 字节流，长度翻倍。

**处置**：托管端返回 `application/octet-stream`，让 `irm` 直接给 `byte[]`；或者先 `[Convert]::FromBase64String(...)`。

### 固定盐和 IV 是不是不安全

对同一个密钥加密同一个明文，密文确实固定。但本场景只有一个明文（authkey），泄露的是「明文没变」这个事实，不构成额外风险。换来的是**命令可以固定不变**，改脚本内容不用重新发命令——这个收益更大。

---

## 十、进度与中断

`irm | iex` 是流式执行，Ctrl+C 会在**当前步骤**停下，后续步骤不跑。但已经落地的动作不会回滚：

| 已完成的步骤 | 残留 |
|---|---|
| 装 Tailscale | MSI 已安装，服务已注册并开机自启 |
| 入网 | 机器已经是 tailnet 成员 |
| 装 OpenSSH | sshd 已装，可能未启动 |

干净重来：

```powershell
Stop-Service Tailscale -Force
& "$env:ProgramFiles\Tailscale\tailscale.exe" logout
Get-Package '*OpenSSH*' | Uninstall-Package
Get-Service sshd -ErrorAction SilentlyContinue | Stop-Service
```
