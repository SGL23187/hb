---
name: win-remote-bootstrap
display_name_zh: Windows 远程引导
display_name_en: Windows Remote Bootstrap
description: 用一行 PowerShell 把一台全新 Windows 机器接入 Tailscale 并开启 OpenSSH，之后可直接 SSH 管理。当用户说要「远程接管一台 Windows」「给新机器开 SSH」「把 Windows 加进 tailnet」「生成一行 irm|iex 安装命令」，或者 SMB/RDP 走不通、只有一张截图可以对着操作时使用。含脚本生成、口令加密、Funnel 托管、短链分发，以及全部已知坑的处置办法。
author: workbuddy
version: "1.0.0"
created: "2026-11-01"
updated: "2026-11-01"
user-invocable: true
---

# Windows 远程引导

**目标**：把「一台只有图形界面、没有任何远程入口的 Windows」变成「能在 tailnet 里 SSH 的机器」，而操作者只需要在目标机上粘贴一行命令、输一个数字口令。

## 何时使用

- 用户要把某台 Windows 纳入自己的管理范围，但那台机器现在只能人手操作
- 用户的 Windows 上 SMB 拒绝访问（`C$` 无权限、guest 被禁）、RDP 没开或没密码
- 需要可重复使用的一条命令，以后再来一台新机器也是同一套流程
- 需要把「谁都能下载的安装脚本」做得不那么容易被中间人掉包

## 何时不用

- 目标机已经能 SSH 且已在 tailnet 里 —— 直接用，别重装
- 只是临时传个文件 —— 走 SMB 的 `\\host\C$\Users\Public`
- 目标机是 Linux/macOS —— 这套脚本只处理 Windows 的 MSI、dism、注册表

## 前置条件

| 侧 | 需要什么 |
|---|---|
| 控制端 | Linux/macOS，`python3`、`openssl`、`tailscale` 已就位 |
| 账号 | 一个 Tailscale tailnet，且开了 Funnel（意味着域名能签 ACME 证书） |
| 目标机 | Windows 10 / 11 / Server 2016+，**管理员** PowerShell |
| 公网 | 目标机能访出 443（企业代理环境要提前放行） |

## 快速开始

```bash
S=~/.codebuddy/skills/win-remote-bootstrap/scripts

# 1. 初始化凭据，只做一次。口令不传就自动生成 6 位随机数
python3 $S/init.py --authkey tskey-auth-xxxxxxxx --pubkey ~/.ssh/id_ed25519.pub

# 2. 生成发布版脚本
python3 $S/make.py -o dist

# 3. 控制端入网（已入网则只检查状态）
bash $S/up.sh

# 4. 托管 + 开 Funnel
python3 $S/serve.py dist 8080 setup.ps1 &
tailscale funnel --bg 8080

# 5. 目标机上（管理员 PowerShell）
#    irm https://<节点名>.<tailnet>.ts.net/a|iex
```

第 5 步的域名从 `tailscale status --json` 的 `Self.DNSName` 取，去掉结尾的点。

## 目标机上会发生什么

共 8 步，全程无交互，带进度条。唯一的人工输入是开头的口令。

| 步骤 | 动作 | 失败时的表现 |
|---|---|---|
| 口令 | 解 authkey；格式不对立刻退出，**什么都不改** | 提示口令错误，脚本结束 |
| 1 | 检查管理员权限 | 提示「请用管理员 PowerShell 重开」 |
| 2 | 下载官方 MSI 静默安装（带进度条） | 下载失败会重试并提示检查代理 |
| 3 | 未登录则用内置 authkey 入网；重名自动加 `-2`、`-3` | key 失效则停在这里 |
| 4 | dism 安装 OpenSSH Server | 已装则跳过 |
| 5 | sshd 设为 Automatic 并启动 | 服务起不来会打印事件日志片段 |
| 6 | 写公钥到 `administrators_authorized_keys` + 用户目录 | 权限没收紧会导致 sshd 拒绝读取 |
| 7 | 防火墙放行 22 | — |
| 8 | 自检：监听地址、服务状态、回连 | 任何一项失败都会明确指出来 |

## 分发命令的三种形态

| 命令 | 长度 | 经过的第三方 | 残余攻击面 |
|---|---|---|---|
| `irm https://<node>.<tailnet>.ts.net/a\|iex` | ~45 | 无 | 伪造 `*.ts.net` 证书 |
| `irm https://<短链>\|iex` | ~30 | 短链服务商 | 服务商把 302 改到自己那儿 |
| `irm <短链>\|iex` | ~22 | 短链服务商 | 上述 + 明文首跳被劫持 |

**永远写全 `https://`**。PS 5.1 对不带协议的字符串按 `http://` 处理，先发一次明文请求；任何一个能改写这次响应的中间人都可以把 302 指向自己的地址，后面所有 TLS 保护全部作废。多打 8 个字符就能堵上。

如果分发渠道本身不可信（公开文档、第三方转发、陌生机器），改用密文方案：

```bash
python3 $S/pack.py -o dist-sealed --url u.tn/xx
```

托管 `payload.txt`，让用户执行 `command.txt` 里那 296 个字符。短链厂商替换内容也解不开。

## 凭据与安全边界

```
用户输入 23187
  → 脚本内部 +shift(2) → 23189
  → PBKDF2-HMAC-SHA1(salt, 300 万轮) → 32 字节密钥
  → AES-256-CBC 解密 → tskey-auth-xxx
  → 结果必须以 tskey- 开头，否则判为口令错误
```

- 脚本里既没有明文口令，也没有明文 authkey，只有一段密文
- 混淆（gzip + base64 + 三段切分）只防「一眼看懂」，**不是加密**，谁都能解包看源码
- 5 位数字的口令空间只有 10^5，单张消费级显卡约一分钟能扫完
- 明文 authkey 存在两处：同目录 `credentials.json`（网盘，跨环境交接用）和 `~/.config/win-bootstrap/credentials.json`（运行期，权限 600）。**谁拿到这份 JSON，谁就能把任意设备拉进 tailnet**

> **所以真正的边界在 Tailscale 侧**：机器入网成功后，去控制台把这个 authkey 删掉重签一把。已入网的设备不受影响。这一条比任何混淆、任何迭代次数都管用。

## 排障

见 `references/pitfalls.md`。里面按症状索引了 PS 5.1 编码、`Out-String` 截断、短链 UA 差异、Funnel 注册延迟、sshd 权限、SMB 空密码等全部踩过的坑，每条都带实测结论。

## 文件清单

```
win-remote-bootstrap/
├── SKILL.md                     # 本文件：触发条件、流程、取舍
├── README.md                    # 运维手册：完整可复现步骤、常用操作
├── credentials.json             # 本项目凭据（明文 authkey，勿外传）
├── dist/                        # 实际分发包
│   ├── setup.ps1                # 托管出去的混淆版
│   └── 部署说明.md              # 给目标机操作者看的一页纸
├── assets/
│   ├── setup.src.ps1            # 可读模板，占位符 {{SSH_PUBKEY}} / {{K_*}}
│   └── credentials.template.json# 只含 salt/iv，跨环境沿用同一套密钥参数
├── scripts/
│   ├── init.py                  # 初始化凭据
│   ├── make.py                  # 凭据 → 填模板 → 混淆，主入口
│   ├── build.py                 # 单独的混淆器（可被复用）
│   ├── serve.py                 # 白名单托管，强制 UTF-8
│   ├── pack.py                  # 密文分发方案（备用）
│   ├── config.py                # 凭据读写
│   └── up.sh                    # 控制端 Tailscale 用户态入网
└── references/pitfalls.md       # 按症状索引的踩坑记录
```

改造脚本逻辑请直接改 `assets/setup.src.ps1`（可读、带中文注释），然后重跑 `make.py`。不要改生成的 `setup.ps1`，那是压缩过的单行串。
