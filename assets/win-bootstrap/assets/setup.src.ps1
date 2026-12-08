#Requires -Version 5.1
<#
.SYNOPSIS
    Tailscale + OpenSSH Server 一键配置（带口令 / 全自动 / 进度条）
.EXAMPLE
    irm <你的分发地址> | iex
.NOTES
    需要管理员 PowerShell。全程无交互，唯一需要输入的是开头的口令。
#>

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

# ================== 配置区 ==================
$SshPubKey  = '{{SSH_PUBKEY}}'
$TsHostname = $env:COMPUTERNAME.ToLower()
# 节点名由分发端决定（hb enroll --name）：serve 时会在本文件前面加一行
# $env:HB_HOSTNAME = '<名字>'。有它就用它 —— 新机器在 tailnet 里叫什么，
# 应该是"加它进来的人"说了算，而不是让它按自己的 COMPUTERNAME 撞名
# （撞了就变成 xxx-1，分发的链接、文档里的名字全都对不上）。
if ($env:HB_HOSTNAME) { $TsHostname = $env:HB_HOSTNAME.ToLower() }
$MSI_URL    = 'https://pkgs.tailscale.com/stable/tailscale-setup-latest-amd64.msi'

# 安装包来源是一**串**，不是一条。单一上游 = 单点故障。
# 2026-11-13 的教训：新机器在 GetResponse 阶段超时（30 秒取不到响应头），
# 但同一台机器的浏览器能下到 1.3 MB 的 .exe —— 出网是通的，是「37 MB + 30 秒」
# 等不起。当时唯一的出路是人肉改包，用完就废。现在改成：
#   ① $env:TS_MSI_URL  分发端可以为这台机器指定一个镜像（hb enroll --extra 会自动给）
#   ② $env:TS_MSI_PATH 直接用本地已下好的 msi（彻底不联网）
#   ③ 官方地址（兜底）
$MSI_SOURCES = @()
# 官方源排前面，我们的 Funnel 排最后 —— 同样的理由：Funnel 是 40 KB/s 的
# 境外 DERP 中转，只配当"官方源也拿不到"时的兜底。顺序排反过一次，实测就卡在源[1]。
$MSI_SOURCES += $MSI_URL
if ($env:TS_MSI_URL) { $MSI_SOURCES += $env:TS_MSI_URL }

# PowerShell 7：这台机器上 5.1 的 .NET Framework 连 Tailscale Funnel 会
# 「基础连接已经关闭: 发送时发生错误」，而同一个地址用 irm 反而取得到。
# 所以流程改成：发现是 5.1 → 先装 7 → 用 7 重跑自己（口令参数带过去）。
# ssh 的默认 shell 也一并指到 pwsh，否则「装完了但远程还是 5.1」。
$PWSH_MSI_NAME = 'pwsh-7.4.6-win-x64.msi'
# 7.4.6 win-x64 的字节数，只用来判断"上次那份下完了没"（下完就不再重下）
$PWSH_MSI_SIZE = 109203456
# 来源顺序按"在国内通常能跑满"排：GitHub 加速镜像 → 本机镜像（Funnel）→ 官方。
# 2026-11-13 实测（同一台机器、同一时刻，取前 10 MB）：
#   gh-proxy.com 4.1 MB/s · ghfast.top 2.3 MB/s · ghproxy.net 39 KB/s · 我们的 Funnel 40 KB/s
# 104 MB 在 4 MB/s 下是 26 秒，在 40 KB/s 下是 43 分钟 —— 差别不在体积，在通道。
# 顺序只是"先试哪个"，真正决定去留的是 Save-MsiFromSources 里的测速换源。
$PWSH_SOURCES = @()
$PWSH_SOURCES += 'https://gh-proxy.com/https://github.com/PowerShell/PowerShell/releases/download/v7.4.6/PowerShell-7.4.6-win-x64.msi'
$PWSH_SOURCES += 'https://ghfast.top/https://github.com/PowerShell/PowerShell/releases/download/v7.4.6/PowerShell-7.4.6-win-x64.msi'
$PWSH_SOURCES += 'https://github.com/PowerShell/PowerShell/releases/download/v7.4.6/PowerShell-7.4.6-win-x64.msi'
# 我们自己的 Funnel 放最后：它是境外 DERP 中转，实测 40 KB/s 甚至更低（9.2 MB 走了几分钟，
# 还被 curl 判成"60 秒低于 2 KB/s"）。它只在"GitHub 全被墙"时才有价值，不该排第一。
if ($env:TS_PWSH_MSI_URL) { $PWSH_SOURCES += $env:TS_PWSH_MSI_URL }

# authkey 存的是 AES-256-CBC 密文，不是明文。口令经 PBKDF2 派生密钥后解密。
# 口令错则 padding 失败，解不出 tskey- 开头的明文即退出。
# 脚本里既没有明文口令，也没有明文 authkey。
$K_ITER  = {{K_ITER}}
$K_SHIFT = {{K_SHIFT}}
$K_SALT = '{{K_SALT}}'
$K_IV   = '{{K_IV}}'
$K_CT   = '{{K_CT}}'
# ============================================

# ---------- 输出工具 ----------
$script:LogPath = "$env:TEMP\setup-tailscale.log"
try { Start-Transcript -Path $script:LogPath -Force | Out-Null } catch {}

$script:StepNo = 0
$script:StepTotal = 8
$script:T0 = Get-Date

# 口令 -> 固定偏移 -> PBKDF2 -> AES-256-CBC 解密 authkey。解不出合法格式即视为口令错误
function Open-Key {
    param([string]$Pass)
    if ([string]::IsNullOrWhiteSpace($Pass)) { return $null }
    # 输入口令后先做固定偏移再派生。改口令时只改这里和密文。
    if ($Pass -match '^\d{1,9}$') { $Pass = [string]([long]$Pass + $K_SHIFT) }
    $salt = [Convert]::FromBase64String($K_SALT)
    $iv   = [Convert]::FromBase64String($K_IV)
    $ct   = [Convert]::FromBase64String($K_CT)
    $kdf  = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($Pass, $salt, $K_ITER)
    $aes  = [System.Security.Cryptography.Aes]::Create()
    $aes.Mode    = [System.Security.Cryptography.CipherMode]::CBC
    $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
    $aes.Key     = $kdf.GetBytes(32)
    $aes.IV      = $iv
    $dec  = $aes.CreateDecryptor()
    try {
        $pt = $dec.TransformFinalBlock($ct, 0, $ct.Length)
        $s  = [Text.Encoding]::UTF8.GetString($pt)
        # 明文格式：tskey-auth-xxxxx|YYYYMMDD
        if ($s -match '^(tskey-[A-Za-z0-9-]{20,})\|(\d{8})$') {
            $script:KeyExp = $matches[2]
            return $matches[1]
        }
        # 兼容只有 key、没有到期日的旧格式
        if ($s -match '^tskey-[A-Za-z0-9-]{20,}$') {
            $script:KeyExp = $null
            return $s
        }
    } catch {} finally { $dec.Dispose(); $aes.Dispose(); $kdf.Dispose() }
    return $null
}

function Write-Head {
    param([string]$Text)
    Write-Host ""
    Write-Host ("=" * 62) -ForegroundColor DarkCyan
    Write-Host ("  " + $Text) -ForegroundColor White
    Write-Host ("=" * 62) -ForegroundColor DarkCyan
}

function Write-Step {
    param([string]$Text)
    $script:StepNo++
    $pct = [int](($script:StepNo - 1) * 100 / $script:StepTotal)
    $bar = '[{0}{1}]' -f ('#' * [int]($pct / 4)).PadRight(25), ''
    Write-Host ""
    Write-Host ("  $bar {0,3}%  " -f $pct) -NoNewline -ForegroundColor DarkGray
    Write-Host ("[$($script:StepNo)/$($script:StepTotal)] $Text") -ForegroundColor Cyan
}

function Write-Ok   { param([string]$m) Write-Host "        [OK]   $m" -ForegroundColor Green }
function Write-Warn2{ param([string]$m) Write-Host "        [..]   $m" -ForegroundColor Yellow }
function Write-Err  { param([string]$m) Write-Host "        [XX]   $m" -ForegroundColor Red }
function Write-Dim  { param([string]$m) Write-Host "               $m" -ForegroundColor DarkGray }

# 单行进度条（原地刷新，不刷屏）
function Write-Bar {
    param(
        [int]$Percent,
        [string]$Label = '',
        [int]$Width = 34
    )
    if ($Percent -lt 0)   { $Percent = 0 }
    if ($Percent -gt 100) { $Percent = 100 }
    $n   = [int]($Percent * $Width / 100)
    $bar = ('#' * $n) + ('.' * ($Width - $n))
    $line = "        [{0}] {1,3}% {2}" -f $bar, $Percent, $Label
    Write-Host ("`r" + $line.PadRight(95)) -NoNewline -ForegroundColor Gray
}

function Complete-Bar {
    param([string]$Label = '完成')
    Write-Host ("`r" + ("        [{0}] 100% {1}" -f ('#' * 34), $Label).PadRight(95)) -ForegroundColor Green
}

# 带进度条下载：可续传、单次读「长时间没数据」才判死。
# 为什么不再一条 HttpWebRequest 硬撑到底（2026-11-13 踩的）：
#   · 原来的 $req.Timeout = 30000 是**取响应头**的时限，慢链路 / CDN 冷启动一律超时，
#     而报错文案是「GetResponse 时发生异常：操作超时」—— 看着像「连不上」，
#     其实是「等不起」。误判方向会把排查引到防火墙上去。
#   · 37 MB 单发没有续传，掉一次从 0 开始，重来还是同一个 30 秒。
#   · 判据改成「连续 ReadTimeoutSec 秒收不到数据才算失败」，总时长不设上限。
function Get-FileWithBar {
    param(
        [string]$Url,
        [string]$OutFile,
        [string]$Label = '下载中',
        [int]$HeaderTimeoutSec = 120,
        [int]$ReadTimeoutSec = 60
    )
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    } catch {}

    $have = 0
    if (Test-Path $OutFile) { $have = (Get-Item $OutFile).Length }

    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.UserAgent        = 'Mozilla/5.0 PowerShell'
    $req.Timeout          = $HeaderTimeoutSec * 1000
    $req.ReadWriteTimeout = $ReadTimeoutSec * 1000
    $req.AllowAutoRedirect = $true
    $req.KeepAlive         = $false
    if ($have -gt 0) { $req.AddRange($have) }

    $resp  = $req.GetResponse()
    # 续传的前提是服务器真的回了 206。有的服务器（含 Python 的 http.server）
    # 直接忽略 Range 回 200 全量 —— 这时若还按"追加"写，文件会变成"半截 + 全量"，
    # 大小看着像对的，装的时候才炸。所以判据是状态码，不是"我发过 Range"。
    if ($have -gt 0 -and [int]$resp.StatusCode -ne 206) { $have = 0 }
    $total = $resp.ContentLength
    if ($total -gt 0 -and $have -gt 0) { $total += $have }

    $mode = [System.IO.FileMode]::Create
    if ($have -gt 0) { $mode = [System.IO.FileMode]::Append }
    $out = New-Object System.IO.FileStream($OutFile, $mode, [System.IO.FileAccess]::Write)
    $in  = $resp.GetResponseStream()
    $buf = New-Object byte[] 65536
    $got = $have
    $lastPct = -1
    try {
        while ($true) {
            $read = $in.Read($buf, 0, $buf.Length)
            if ($read -le 0) { break }
            $out.Write($buf, 0, $read)
            $got += $read
            if ($total -gt 0) {
                $pct = [int]($got * 100 / $total)
                if ($pct -ne $lastPct) {
                    $lastPct = $pct
                    Write-Bar -Percent $pct -Label ("$Label {0:N1}/{1:N1} MB" -f ($got/1MB), ($total/1MB))
                }
            } else {
                Write-Bar -Percent 50 -Label ("$Label {0:N1} MB" -f ($got/1MB))
            }
        }
    } finally {
        $out.Close(); $in.Close(); $resp.Close()
    }

    $final = (Get-Item $OutFile).Length
    # ContentLength 对分块传输会是 -1，那时只能信「读到了 EOF」
    if ($total -gt 0 -and $final -lt $total) {
        throw ("只下到 {0:N1} MB / {1:N1} MB（下次同一地址会从断点续）" -f ($final/1MB), ($total/1MB))
    }
    if ($total -gt 0) { Complete-Bar -Label ("$Label {0:N1} MB" -f ($final/1MB)) }
    else { Complete-Bar -Label ("$Label 完成") }
    return $final
}

# 多源 × 多次尝试。两层是故意的：
#   同一源重试 2 次 —— 吃抖动（断点续传，不会从 0 开始）；
#   换源            —— 绕这个源本身不通 / 太慢。
# 每个失败都留着原因，最后一次性打出来，别让下一个人再去猜是防火墙还是超时。
function Save-MsiFromSources {
    param(
        [string[]]$Sources,
        [string]$OutFile,
        [string]$Label = '下载安装包',
        [int]$DeadlineSec = 0,      # 0 = 不限；给了预算就按时收手（无人值守必须能收手）
        [int]$MinKBps = 60          # 低于这个速度就换源，别在一根慢管子上耗死
    )
    $t0   = Get-Date
    $list = @($Sources | Where-Object { $_ -and $_.Trim() })
    if ($list.Count -eq 0) { throw '没有可用来源' }
    $errs   = @()
    $idx    = 0
    $stalls = 0
    $switches = 0
    $tries  = 0
    while ($true) {
        $tries++
        if ($tries -gt 60) {
            throw ("尝试了 {0} 次仍未完成（已 {1:N1} MB）`n  {2}" -f $tries, ((Get-Item $OutFile -ErrorAction SilentlyContinue).Length / 1MB), ($errs -join "`n  "))
        }
        if ($DeadlineSec -gt 0) {
            $spent = ((Get-Date) - $t0).TotalSeconds
            if ($spent -gt $DeadlineSec) {
                throw ("超过预算 {0}s 还没下完（已 {1:N1} MB）" -f $DeadlineSec, ((Get-Item $OutFile -ErrorAction SilentlyContinue).Length / 1MB))
            }
        }
        $src = $list[$idx % $list.Count]
        $have0 = 0
        if (Test-Path $OutFile) { $have0 = (Get-Item $OutFile).Length }
        if ($have0 -gt 0) { Write-Dim ("  已有 {0:N1} MB，从断点续" -f ($have0 / 1MB)) }
        Write-Dim ("  源[{0}/{1}]  {2}" -f (($idx % $list.Count) + 1), $list.Count, $src)

        $ta = Get-Date
        $ok = $false
        try {
            # 两条下载腿：curl.exe（Win10 1803+ 自带，走系统 TLS 栈）优先，
            # 失败再退回 .NET 的 HttpWebRequest。5.1 上后者在这条链路上不靠谱
            # （报「基础连接已经关闭」），但它在 7 里是好的。
            $n = $null
            if (Test-Path (Join-Path $env:SystemRoot 'System32\curl.exe')) {
                try { $n = Get-FileWithCurl -Url $src -OutFile $OutFile -Label $Label }
                catch { Write-Warn2 ("  curl：{0}" -f $_.Exception.Message) }
            }
            if (-not $n) { $n = Get-FileWithBar -Url $src -OutFile $OutFile -Label $Label }
            return $n
        } catch {
            $errs += ("{0} :: {1}" -f $src, $_.Exception.Message)
            Write-Warn2 ("  这轮没成：{0}" -f $_.Exception.Message)
        }

        $sec  = [Math]::Max(((Get-Date) - $ta).TotalSeconds, 0.1)
        $now  = 0
        if (Test-Path $OutFile) { $now = (Get-Item $OutFile).Length }
        $gotK = ($now - $have0) / 1KB
        $kbps = $gotK / $sec

        if ($now -le $have0) {
            # 一个字节都没拿到：算停滞，攒够 3 次换源
            $stalls++
            Write-Warn2 ("  零推进（{0}/3）" -f $stalls)
            if ($stalls -ge 3) { $stalls = 0; $idx++ }
            Start-Sleep -Seconds 2
        } elseif ($kbps -lt $MinKBps) {
            # 拿到了但太慢：换源试试，已下的部分留着续传（同一份文件，按偏移接得上）
            if ($switches -lt $list.Count) {
                $switches++
                Write-Warn2 ("  这个源只有 {0:N0} KB/s（阈值 {1}），换一个（已试 {2}/{3}）" -f $kbps, $MinKBps, $switches, $list.Count)
                $stalls = 0
                $idx++
            } else {
                # 每个源都试过了，全都慢 —— 那就认了，慢也是推进，别再空转换源
                Write-Dim ("  {0:N0} KB/s（各源都试过了，就按这个速度慢慢下）" -f $kbps)
                $stalls = 0
            }
        } else {
            # 速度可以，只是被对端关了：同一个源继续续传
            Write-Dim ("  {0:N0} KB/s，续传继续（已 {1:N1} MB）" -f $kbps, ($now / 1MB))
            $stalls = 0
        }
    }
}

# 用 curl.exe 下载（Win10 1803+ 自带）。为什么要这条腿：.NET Framework 4.x 的
# HttpWebRequest 在某些链路上对 Tailscale Funnel 直接「发送时发生错误」，
# 而 curl 走的是系统 Schannel，同一台机器、同一个地址反而是通的。
# -C - 断点续传；--retry 吃抖动；--fail 让 4xx/5xx 变成非 0，别把错误页当包存下来。
function Get-FileWithCurl {
    param([string]$Url, [string]$OutFile, [string]$Label = '下载中')
    $curl = Join-Path $env:SystemRoot 'System32\curl.exe'
    if (-not (Test-Path $curl)) { throw '没有 curl.exe' }
    $have = 0
    if (Test-Path $OutFile) { $have = (Get-Item $OutFile).Length }
    if ($have -gt 0) { Write-Dim ("  续传：本地已有 {0:N1} MB，从断点接着下" -f ($have / 1MB)) }
    # 进度条必须**露出来**：104 MB 在慢链路上要几分钟，屏幕上没动静就会被当成卡死。
    # 上一版把 curl 的输出整个 out-null 了，用户看到的是一片空白。
    Write-Dim "  curl 已在跑（下面的进度条就是它）"
    $t0 = Get-Date
    # --speed-limit/--speed-time：20 秒内平均低于 20 KB/s 就判死退出。
    # 没有这条时，"连接还在、字节不动"会一路挂到 --max-time（1 小时）——
    # 2026-11-13 那次就是这样卡在 7.6 MB 一动不动，屏幕上什么也没有。
    # 判死后 Save-MsiFromSources 会换源或续传，且 -C - 从断点接着下。
    # 故意**不要** curl 自己的 --retry：它会在同一个慢地址上连试两轮
    # （每轮 20 秒），把我们"换源"的逻辑挡在后面 —— 实测就是这样卡在源[1]。
    & $curl -L --fail -C - --connect-timeout 20 `
            --speed-limit 20480 --speed-time 20 --max-time 3600 `
            --progress-bar -o "$OutFile" "$Url"
    $rc = $LASTEXITCODE
    if ($rc -ne 0) {
        # 33/416：续传点在文件末尾了，也就是"已经下完"。这是成功，不是失败 ——
        # 当成失败会让外层换源再来一遍，而每个源都回 416，直接转成死循环。
        if (($rc -eq 33) -and (Test-Path $OutFile) -and ((Get-Item $OutFile).Length -gt 0)) {
            Write-Dim "  服务器说没有可续的部分（文件已完整）"
            return (Get-Item $OutFile).Length
        }
        throw ("curl 退出码 {0}（22=拿到 4xx/5xx，28=超时，56=连接被重置，33=服务器拒绝续传）" -f $rc)
    }
    if (-not (Test-Path $OutFile)) { throw 'curl 没有产出文件' }
    $len = (Get-Item $OutFile).Length
    if ($len -le 0) { throw 'curl 产出空文件' }
    $sec = [int]((Get-Date) - $t0).TotalSeconds
    if ($sec -lt 1) { $sec = 1 }
    Complete-Bar -Label ("$Label {0:N1} MB" -f ($len / 1MB))
    Write-Dim ("  用时 {0}s，平均 {1:N2} MB/s" -f $sec, ($len / 1MB / $sec))
    return $len
}

# 找现成的 pwsh 7
function Get-PwshPath {
    $cands = @(
        (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pwsh.exe')
    )
    if (${env:ProgramFiles(x86)}) { $cands += (Join-Path ${env:ProgramFiles(x86)} 'PowerShell\7\pwsh.exe') }
    foreach ($p in $cands) {
        if ($p -and (Test-Path $p)) { return $p }
    }
    $cmd = Get-Command pwsh.exe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

# 装 pwsh 7，返回路径或 $null
function Install-Pwsh7 {
    $msi = $env:TS_PWSH_MSI
    if ($msi -and (Test-Path $msi)) {
        Write-Dim "  用本地安装包：$msi"
    } else {
        $msi = Join-Path $env:TEMP $PWSH_MSI_NAME
        if ((Test-Path $msi) -and ((Get-Item $msi).Length -eq $PWSH_MSI_SIZE)) {
            Write-Ok ("  已有完整安装包，跳过下载（{0:N1} MB）" -f ($PWSH_MSI_SIZE / 1MB))
        } else {
            Write-Dim ("  目标大小 {0:N1} MB —— 这条链路慢的话可能只有几十 KB/s" -f ($PWSH_MSI_SIZE / 1MB))
            Write-Dim "  给 4 分钟预算：超了就跳过 7 先去装 tailscale，别把整件事卡在这儿"
            try {
                # 无人值守必须有预算：装 7 是"更好"，不是"必须"。
                # 超时后返回 $null，调用方会落回 5.1 继续（下载走 curl 腿，5.1 下也是好的）。
                $n = Save-MsiFromSources -Sources $PWSH_SOURCES -OutFile $msi -Label '下载 PowerShell 7' -DeadlineSec 240
                Write-Ok ("下载完成，{0:N1} MB" -f ($n / 1MB))
            } catch {
                Write-Warn2 "  PowerShell 7 没下下来（可能只是慢）"
                Write-Dim ($_.Exception.Message)
                Write-Dim "  跳过它继续；事后可 winget install Microsoft.PowerShell --silent 再重跑"
                return $null
            }
        }
    }
    Write-Warn2 "  静默安装中（1-2 分钟）"
    $p = Start-Process msiexec.exe `
            -ArgumentList "/i `"$msi`" /qn /norestart ADD_PATH=1" `
            -PassThru -WindowStyle Hidden -Wait
    if ($p.ExitCode -ne 0 -and $p.ExitCode -ne 3010) {
        Write-Warn2 "  msiexec 退出码 $($p.ExitCode)（3010 = 需要重启，属正常）"
    }
    return (Get-PwshPath)
}


# 便携版 Win32-OpenSSH：zip 解开、跑 Install-sshd.ps1 就注册服务，全程不碰
# Windows Update / 组件源。存在的理由：2026-11-13 一台 ASUS 的 dism 卡在 90%
# 不动（组件源拉不到），而 tailscale 已经入网 —— 结果是一台"看得见、连不上"的半成品。
function Install-OpenSSHPortable {
    $ver = 'v9.5.0.0p1-Beta'
    $zip = Join-Path $env:TEMP 'OpenSSH-Win64.zip'
    $dst = Join-Path $env:ProgramFiles 'OpenSSH'
    $srcs = @(
        ("https://gh-proxy.com/https://github.com/PowerShell/Win32-OpenSSH/releases/download/{0}/OpenSSH-Win64.zip" -f $ver),
        ("https://ghfast.top/https://github.com/PowerShell/Win32-OpenSSH/releases/download/{0}/OpenSSH-Win64.zip" -f $ver),
        ("https://github.com/PowerShell/Win32-OpenSSH/releases/download/{0}/OpenSSH-Win64.zip" -f $ver)
    )
    try {
        $n = Save-MsiFromSources -Sources $srcs -OutFile $zip -Label '下载 OpenSSH 便携版' -DeadlineSec 300
        Write-Ok ("下载完成，{0:N1} MB" -f ($n / 1MB))
    } catch {
        Write-Warn2 "  便携版下载失败"
        Write-Dim ($_.Exception.Message)
        return $false
    }
    try {
        if (Test-Path $dst) { Remove-Item $dst -Recurse -Force -ErrorAction SilentlyContinue }
        New-Item -ItemType Directory -Path $dst -Force | Out-Null
        Expand-Archive -LiteralPath $zip -DestinationPath $dst -Force
    } catch {
        Write-Warn2 ("  解压失败：{0}" -f $_.Exception.Message)
        return $false
    }
    $root = Join-Path $dst 'OpenSSH-Win64'
    if (-not (Test-Path (Join-Path $root 'Install-sshd.ps1'))) { $root = $dst }
    if (-not (Test-Path (Join-Path $root 'Install-sshd.ps1'))) {
        Write-Warn2 "  解压结果里没有 Install-sshd.ps1"
        return $false
    }
    Write-Warn2 "  注册 sshd 服务（会顺带注册 ssh-agent）"
    & "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile `
        -ExecutionPolicy Bypass -File (Join-Path $root 'Install-sshd.ps1') 2>&1 | Out-Null
    # 放进系统 PATH：后面 ssh/scp/ssh-keygen 直接可用（sshd 自己也要用它起会话）
    try {
        $m = [Environment]::GetEnvironmentVariable('Path', 'Machine')
        if ($m -notlike "*$root*") {
            [Environment]::SetEnvironmentVariable('Path', "$m;$root", 'Machine')
        }
        $env:Path = "$root;" + $env:Path
    } catch { Write-Dim "  改 PATH 失败（不影响启动 sshd）" }
    $svc = Get-Service sshd -ErrorAction SilentlyContinue
    if ($svc) { Write-Ok "sshd 服务已注册（$($svc.Status)）"; return $true }
    Write-Warn2 "  sshd 服务没注册上"
    return $false
}


# ================== 前奏：先把自己迁到 PowerShell 7 ==================
# 2026-11-13 现场：5.1 里 .NET Framework 的 HttpWebRequest 连 Tailscale Funnel
# 直接「基础连接已经关闭: 发送时发生错误」，而同一个地址用 irm 取得到 ——
# 不是网络，是运行时。与其在每个网络调用上打补丁，不如换运行时重跑一遍。
# 顺带把 ssh 的默认 shell 也从 5.1 改成 7（这本来就是 §3② 那条老债）。
if ($PSVersionTable.PSVersion.Major -lt 7 -and $env:HB_SETUP_REEXEC -ne '1') {
    Write-Host ""
    Write-Host "  ── 运行时检查 ──" -ForegroundColor Cyan
    Write-Dim ("  当前 PowerShell {0}（Desktop / .NET Framework）" -f $PSVersionTable.PSVersion)
    if ($env:TS_PWSH_SKIP -eq '1') {
        # 104 MB 走 Funnel 不稳，允许"先别管 7，先把网通上"。
        # 下载改走 curl 腿（5.1 下它是好的），ssh 默认 shell 留在 5.1，
        # 事后 winget 装 7 再重跑本脚本即可（会检测到 7 已在，跳过这一段）。
        Write-Warn2 "  按要求跳过 PowerShell 7（TS_PWSH_SKIP=1）"
        Write-Dim "  之后想补：winget install Microsoft.PowerShell --silent，再重跑本脚本"
    } else {
        $pwsh = Get-PwshPath
        if ($pwsh) {
            Write-Ok "  已有 PowerShell 7: $pwsh"
        } else {
            Write-Warn2 "  没有 PowerShell 7，先装它（这一步之后所有网络/ssh 都走 7）"
            $pwsh = Install-Pwsh7
        }
        if ($pwsh -and $env:HB_SETUP_SRC -and (Test-Path $env:HB_SETUP_SRC)) {
            Write-Ok "  改用 PowerShell 7 重跑本脚本，参数原样带过去"
            $env:HB_SETUP_REEXEC = '1'
            $argv = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $env:HB_SETUP_SRC)
            if ($args) { foreach ($a in $args) { $argv += [string]$a } }
            & $pwsh @argv
            exit $LASTEXITCODE
        }
        Write-Warn2 "  换不到 7（没有 pwsh，或拿不到自己的源码文件）→ 留在 5.1 继续"
        Write-Dim "  下载会优先走 curl.exe；ssh 默认 shell 仍是 5.1，事后要手工改（见 AGENTS §3②）"
    }
}

# ================== 入口 ==================
Clear-Host
Write-Head "Tailscale + OpenSSH 一键配置"

Write-Host "  主机名 : $env:COMPUTERNAME" -ForegroundColor Gray
Write-Host "  用户   : $env:USERDOMAIN\$env:USERNAME" -ForegroundColor Gray
Write-Host "  日志   : $script:LogPath" -ForegroundColor DarkGray
Write-Host ""

# ---- 口令（唯一需要人输入的地方；也可以从命令行参数传）----
$pass = ''
if ($args -and $args.Count -ge 1 -and -not [string]::IsNullOrWhiteSpace([string]$args[0])) {
    $pass = ([string]$args[0]).Trim()
    Write-Dim "  口令来自命令行参数。"
} else {
    Write-Host "  请输入口令后回车：" -ForegroundColor White
    $pass = (Read-Host "  口令").Trim()
}
$TsAuthKey = Open-Key $pass
if (-not $TsAuthKey) {
    Write-Host ""
    Write-Err "口令错误，已退出。"
    Write-Host ""
    try { Stop-Transcript | Out-Null } catch {}
    return
}
Write-Host "  口令校验通过。" -ForegroundColor Green

# ---- 0. 管理员权限 ----
Write-Step "检查管理员权限"
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
           ).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Err "不是管理员会话，无法继续。"
    Write-Host @"

  请这样重开：
    开始菜单 -> 输入 powershell -> 右键「以管理员身份运行」
    再执行本命令。

"@ -ForegroundColor Yellow
    try { Stop-Transcript | Out-Null } catch {}
    return
}
Write-Ok "已具备管理员权限"

# ---- 1. Tailscale 安装 ----
Write-Step "检查 / 安装 Tailscale"
$tsCandidates = @(
    "$env:ProgramFiles\Tailscale\tailscale.exe",
    "${env:ProgramFiles(x86)}\Tailscale\tailscale.exe"
)
$tsExe = $tsCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1

if ($tsExe) {
    Write-Ok "已安装: $tsExe"
} else {
    $msi = Join-Path $env:TEMP 'tailscale-setup.msi'
    $pre = $env:TS_MSI_PATH
    if ($pre -and (Test-Path $pre)) {
        # 离线路径：包已经在手上了，就不要再赌一次网络
        Write-Warn2 "使用本地安装包: $pre"
        Copy-Item $pre $msi -Force
    } else {
        Write-Warn2 "未安装，开始下载安装包"
        Write-Dim ("  来源 {0} 个（先镜像后官方）" -f $MSI_SOURCES.Count)
        # 故意不先删半截文件：curl -C - 能接着下，删了就得从 0 开始 ——
        # 慢链路上"重试一次等于重下一遍"是最伤的。
        try {
            $size = Save-MsiFromSources -Sources $MSI_SOURCES -OutFile $msi
            Write-Ok ("下载完成，{0:N1} MB" -f ($size/1MB))
        } catch {
            Write-Err "下载失败"
            Write-Dim ($_.Exception.Message)
            Write-Host ""
            Write-Dim "三条出路，任选一条重跑本脚本（不用重装系统、不用换网络）："
            Write-Dim "  ① 设环境变量 TS_MSI_PATH 指向已下好的 msi（离线，最稳）"
            Write-Dim "  ② 设环境变量 TS_MSI_URL 指向一个更快的镜像地址"
            Write-Dim "  ③ 先手动装 Tailscale，装好本步会自动跳过：$MSI_URL"
            try { Stop-Transcript | Out-Null } catch {}
            return
        }
    }

    # msiexec /qn 是静默的，但会写详细日志，从日志里读百分比做进度
    $msiLog = Join-Path $env:TEMP 'tailscale-msi.log'
    if (Test-Path $msiLog) { Remove-Item $msiLog -Force -ErrorAction SilentlyContinue }

    Write-Warn2 "静默安装中（从安装日志读取进度）"
    $p = Start-Process msiexec.exe `
            -ArgumentList "/i `"$msi`" /qn /norestart /l*v `"$msiLog`"" `
            -PassThru -WindowStyle Hidden

    # msiexec /qn 静默无输出，从 /l*v 日志里抠进度；抠不到就按时间平滑推进
    $bar      = 0
    $lineSeen = 0
    $tStart   = Get-Date
    while (-not $p.HasExited) {
        Start-Sleep -Milliseconds 500
        $moved = $false
        if (Test-Path $msiLog) {
            try {
                $fs = [System.IO.File]::Open($msiLog, 'Open', 'Read', 'ReadWrite')
                $sr = New-Object System.IO.StreamReader($fs)
                $all = $sr.ReadToEnd(); $sr.Close(); $fs.Close()
                $lines = $all -split "`r?`n"
                if ($lines.Count -gt $lineSeen) {
                    $newLines = $lines[$lineSeen..($lines.Count - 1)]
                    $lineSeen = $lines.Count
                    foreach ($ln in $newLines) {
                        # 更具体的「a : b」格式必须先判，否则永远匹配不到
                        if ($ln -match 'Progress\s+(\d+)\s*:\s*(\d+)') {
                            $a = [int]$matches[1]; $b = [int]$matches[2]
                            if ($b -gt 0) { $bar = [Math]::Min(99, [int](100 * $a / $b)); $moved = $true }
                        } elseif ($ln -match 'ProgressReport\s*\([^)]*Increment=(\d+)') {
                            $bar = [Math]::Min(99, $bar + [int]$matches[1] / 10); $moved = $true
                        } elseif ($ln -match 'Progress\s+(\d+)') {
                            $v = [int]$matches[1]
                            if ($v -le 100) { $bar = [Math]::Min(99, $v); $moved = $true }
                        }
                    }
                }
            } catch {}
        }
        if (-not $moved) {
            # 时间驱动兜底：按 45 秒估，最多爬到 90%，末尾再跳 100
            $sec = ((Get-Date) - $tStart).TotalSeconds
            $est = [int]($sec / 45 * 90)
            if ($est -gt $bar) { $bar = [Math]::Min(90, $est) }
        }
        Write-Bar -Percent ([int]$bar) -Label '安装中'
    }
    $p.WaitForExit()

    # 有的环境 msiexec 会转交服务进程后立即退出，这里再宽限等待文件落地
    for ($w = 0; $w -lt 60; $w++) {
        $tsExe = $tsCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
        if ($tsExe) { break }
        Start-Sleep -Seconds 1
    }
    Write-Bar -Percent 100 -Label '安装中'
    Write-Host ""

    if ($tsExe) {
        Write-Ok "安装完成: $tsExe"
    } else {
        Write-Err "安装未成功（msiexec 退出码 $($p.ExitCode)）"
        Write-Dim "安装日志：$msiLog"
        Write-Dim "可手动安装后重跑：$MSI_URL"
        try { Stop-Transcript | Out-Null } catch {}
        return
    }
}

# ---- 2. 入网 ----
Write-Step "加入 tailnet"
$ipRe = '(\d{1,3}\.){3}\d{1,3}'

function Test-TsUp {
    param($exe)
    $ipRe = '^\d{1,3}(\.\d{1,3}){3}$'
    # 首选 JSON：注意不能用 Out-String，它会按控制台宽度折行把长 JSON 截断
    try {
        $raw = (& $exe status --json 2>$null) -join "`n"
        if ($raw) {
            $j = $raw | ConvertFrom-Json
            if ($j.BackendState -eq 'Running' -and $j.Self -and $j.Self.TailscaleIPs) {
                $v4 = @($j.Self.TailscaleIPs) | Where-Object { $_ -notmatch ':' } | Select-Object -First 1
                if ($v4) { return $v4 }
            }
        }
    } catch {}
    # 后备：直接问 IP，不依赖 JSON 结构
    try {
        $ip = ((& $exe ip -4 2>$null) -join "`n").Trim()
        if ($ip -match $ipRe) { return $ip }
    } catch {}
    return $null
}

$myIp = Test-TsUp $tsExe
if ($myIp) {
    Write-Ok "已在 tailnet 中，IP: $myIp"
} else {
    # 确保服务在跑
    Set-Service -Name Tailscale -StartupType Automatic -ErrorAction SilentlyContinue
    Start-Service -Name Tailscale -ErrorAction SilentlyContinue

    $host_ = $TsHostname
    $ok = $false
    for ($i = 1; $i -le 4; $i++) {
        if ($i -gt 1) { $host_ = "$TsHostname-$i" }
        Write-Warn2 "尝试以 hostname=$host_ 入网"

        # 用 Start-Process 起进程，避免 tailscale 的交互提示把管道堵死
        $tsOut = Join-Path $env:TEMP 'ts-up.out'
        $tsErr = Join-Path $env:TEMP 'ts-up.err'
        $args_ = @('up', '--accept-dns=false', "--hostname=$host_", "--authkey=$TsAuthKey", '--timeout=90s')
        $p = Start-Process -FilePath $tsExe -ArgumentList $args_ -PassThru -WindowStyle Hidden `
             -RedirectStandardOutput $tsOut -RedirectStandardError $tsErr
        $spin = 5
        while (-not $p.HasExited) {
            Write-Bar -Percent ([Math]::Min(90, $spin)) -Label '连接控制面'
            Start-Sleep -Milliseconds 500
            $spin += 2
        }
        $p.WaitForExit()
        Write-Bar -Percent 100 -Label '连接控制面'
        Write-Host ""

        $errText = ''
        if (Test-Path $tsErr) { $errText = (Get-Content $tsErr -Raw -ErrorAction SilentlyContinue) }
        if ($errText) { Write-Dim ("tailscale: " + ($errText.Trim() -split "`n" | Select-Object -Last 1)) }

        Start-Sleep -Seconds 2
        $myIp = Test-TsUp $tsExe
        if ($myIp) { $ok = $true; break }

        if ($p.ExitCode -eq 0) {
            # 命令成功但 IP 还没落盘，再等一会儿
            for ($k = 0; $k -lt 10; $k++) {
                Start-Sleep -Seconds 1
                $myIp = Test-TsUp $tsExe
                if ($myIp) { break }
            }
            if ($myIp) { $ok = $true; break }
        }

        # 只有「节点名已被占用」才值得换名重试，其它错误重试也是白费
        if ($errText -match 'name already exists|already in use|duplicate') {
            Write-Warn2 "节点名冲突，换名重试"
            continue
        }
        if ($errText -match 'invalid|expired|revoked|404|401') {
            Write-Err "authkey 无效或已过期，换名也没有意义，已中止"
            Write-Dim ($errText.Trim() -split "`n" | Select-Object -First 1)
            try { Stop-Transcript | Out-Null } catch {}
            return
        }
        Write-Warn2 "入网未成功（退出码 $($p.ExitCode)），换名重试"
    }

    if (-not $ok) {
        Write-Err "入网失败。常见原因："
        Write-Dim "authkey 过期或被撤销 / tailnet 策略限制 / 网络无法访问控制面"
        Write-Dim "手动排查：& `"$tsExe`" status"
        try { Stop-Transcript | Out-Null } catch {}
        return
    }
    Write-Ok "入网成功，IP: $myIp"
}

# ---- 3. OpenSSH Server ----
Write-Step "安装 OpenSSH Server"
$cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
if ($cap -and $cap.State -eq 'Installed') {
    Write-Ok "已安装"
} else {
    $capName = if ($cap) { $cap.Name } else { 'OpenSSH.Server~~~~0.0.1.0' }
    Write-Warn2 "正在安装 $capName（1-3 分钟，请稍候）"

    $dismOut = Join-Path $env:TEMP 'openssh-dism.log'
    $proc = Start-Process -FilePath 'dism.exe' `
        -ArgumentList "/online /add-capability /capabilityname:$capName /quiet /norestart" `
        -PassThru -WindowStyle Hidden -RedirectStandardOutput $dismOut
    # dism 必须有硬超时：组件源拉不动时它会**一直挂着**（2026-11-13 实测卡在 90%），
    # 而 HasExited 永远等不到。停机比装不上更糟 —— 用户以为还在装，实际已经死了。
    $pc = 0
    $dl = (Get-Date).AddSeconds(150)
    while (-not $proc.HasExited) {
        Start-Sleep -Milliseconds 700
        if ((Get-Date) -gt $dl) {
            Write-Warn2 ""
            Write-Warn2 "  dism 超过 150 秒没动静（连不上 Windows Update），判死"
            try { Stop-Process -Id $proc.Id -Force -ErrorAction SilentlyContinue } catch {}
            break
        }
        if ($pc -lt 90) { $pc += 2 }
        Write-Bar -Percent $pc -Label '安装中（组件源，最多等 150 秒）'
    }
    Write-Host ""

    $cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
    if ($cap -and $cap.State -eq 'Installed') {
        Complete-Bar -Label '安装中'
        Write-Ok "安装完成"
    } else {
        # 不再就此放弃：换成便携版 Win32-OpenSSH（GitHub 直出 zip，4.6 MB，
        # 不碰 Windows Update，也不碰组件源）。这条是"没有外网更新通道"的机器的
        # 唯一出路 —— 之前这里直接 return，结果 tailscale 入网了、sshd 没有，
        # 留下一个看得见连不上的半成品。
        Write-Warn2 "  组件源不可用，改走便携版 OpenSSH（不依赖 Windows Update）"
        if (-not (Install-OpenSSHPortable)) {
            Write-Err "便携版也没装成"
            Write-Dim "  手工两条：下载 https://github.com/PowerShell/Win32-OpenSSH/releases"
            Write-Dim "  解压后在目录里跑 powershell -ExecutionPolicy Bypass -File Install-sshd.ps1"
            try { Stop-Transcript | Out-Null } catch {}
            return
        }
    }
}

# ---- 4. 启动 sshd ----
Write-Step "配置并启动 sshd"
Set-Service -Name sshd -StartupType Automatic -ErrorAction SilentlyContinue
Start-Service sshd -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2
$svc = Get-Service sshd -ErrorAction SilentlyContinue
if ($svc.Status -eq 'Running') {
    Write-Ok "sshd 运行中，启动类型 Automatic"
} else {
    Write-Err "sshd 未能启动，状态: $($svc.Status)"
    try { Stop-Transcript | Out-Null } catch {}
    return
}

# ---- 5. 公钥 ----
Write-Step "写入登录公钥"
$blob = ($SshPubKey -split ' ')[1]
$adminKeys = "$env:ProgramData\ssh\administrators_authorized_keys"
$userKeys  = "$env:USERPROFILE\.ssh\authorized_keys"

foreach ($f in @($adminKeys, $userKeys)) {
    $dir = Split-Path $f -Parent
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    if (-not (Test-Path $f))   { New-Item -ItemType File -Path $f -Force | Out-Null }
    $hit = Select-String -Path $f -SimpleMatch $blob -Quiet -ErrorAction SilentlyContinue
    if (-not $hit) {
        # 必须 ascii：PS5.1 的 utf8 会写 BOM，sshd 见 BOM 会拒绝整行
        Add-Content -Path $f -Value $SshPubKey -Encoding ascii
        Write-Ok "写入 $f"
    } else {
        Write-Ok "已存在 $f"
    }
}
icacls $adminKeys /inheritance:r /grant 'Administrators:F' /grant 'SYSTEM:F' 2>&1 | Out-Null
$u = "$env:USERDOMAIN\$env:USERNAME"
icacls $userKeys /inheritance:r /grant "${u}:F" /grant 'SYSTEM:F' /grant 'Administrators:F' 2>&1 | Out-Null
Write-Ok "权限已收紧"

# 把登录账号回报给分发端。为什么要说：Windows 上的账号是**本地用户名**
# （DESKTOP-DEMO\demo），分发端没有任何办法猜到 —— 它试的是 root/ubuntu 这类
# Linux 名字。猜错的表现是 "Permission denied"，看着像密钥没授权，实际只是
# 账号不对；然后人得跑去那台机器 whoami，白跑一趟（2026-12-01 实测）。
# 地址由 serve 在脚本正文前注入（$env:HB_HUB_URL），失败不影响安装。
if ($env:HB_HUB_URL) {
    try {
        Invoke-RestMethod ("{0}/u?n={1}" -f $env:HB_HUB_URL, [uri]::EscapeDataString($env:USERNAME)) -TimeoutSec 5 | Out-Null
        Write-Ok "已把账号 $env:USERNAME 回报给分发端"
    } catch {
        Write-Dim "  账号回报失败（不影响安装；分发端只会少一个提示）"
    }
}

if (-not (Test-Path 'HKLM:\SOFTWARE\OpenSSH')) { New-Item -Path 'HKLM:\SOFTWARE\OpenSSH' -Force | Out-Null }
# sshd 登录后跑什么 shell **只由这个注册表值决定**，与 PATH 无关（AGENTS §3②）。
# 优先给 7 —— 否则「机器上装了 7，远程连进去还是 5.1」，而 5.1 在这类链路上
# 连 TLS 都不稳（上面那个前奏就是为它写的）。只有确实没有 pwsh 才退回 5.1。
$sshShell = Get-PwshPath
if (-not $sshShell) {
    $sshShell = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    Write-Warn2 "  没找到 pwsh 7，默认 shell 只能设成 5.1（远程仍是 Desktop 版）"
}
New-ItemProperty -Path 'HKLM:\SOFTWARE\OpenSSH' -Name DefaultShell `
    -Value $sshShell -PropertyType String -Force | Out-Null
Write-Ok "默认 Shell 已设为 $sshShell"

# ---- 6. 防火墙 ----
Write-Step "放行防火墙 22 端口"
if (-not (Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue)) {
    New-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -DisplayName 'OpenSSH Server (sshd)' `
        -Enabled True -Direction Inbound -Protocol TCP -Action Allow -LocalPort 22 -Profile Any | Out-Null
    Write-Ok "已创建规则 OpenSSH-Server-In-TCP"
} else {
    Set-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -Enabled True -Profile Any
    Write-Ok "规则已确保启用"
}

Restart-Service sshd -ErrorAction SilentlyContinue
Start-Sleep -Seconds 2

# ---- 7. 自检 ----
Write-Step "自检"
$listen = Get-NetTCPConnection -LocalPort 22 -State Listen -ErrorAction SilentlyContinue
if ($listen) { Write-Ok ("22 端口监听于 " + ($listen.LocalAddress -join ', ')) }
else         { Write-Err "22 端口未监听" }

$svcNow = Get-Service sshd
Write-Ok ("sshd 状态: " + $svcNow.Status)

$t = $false
try { $t = Test-NetConnection -ComputerName $myIp -Port 22 -WarningAction SilentlyContinue -InformationLevel Quiet } catch {}
if ($t) { Write-Ok "本地回连 $myIp`:22 通过" } else { Write-Warn2 "本地回连失败，可能被防火墙拦截" }

# 汇总
$elapsed = (Get-Date) - $script:T0
Write-Host ""
Write-Host ("=" * 62) -ForegroundColor DarkCyan
Write-Host "  配置完成" -ForegroundColor Green
Write-Host ("=" * 62) -ForegroundColor DarkCyan
Write-Host ""
Write-Host "  Tailscale IP : " -NoNewline; Write-Host $myIp -ForegroundColor White
Write-Host "  主机名       : " -NoNewline; Write-Host $TsHostname -ForegroundColor White
Write-Host "  sshd         : " -NoNewline; Write-Host "$($svcNow.Status)" -ForegroundColor White
Write-Host "  耗时         : " -NoNewline; Write-Host ("{0:N0} 秒" -f $elapsed.TotalSeconds) -ForegroundColor White
Write-Host ""
Write-Host "  从任意已入网设备登录：" -ForegroundColor Gray
Write-Host "    ssh $env:USERNAME@$myIp" -ForegroundColor White
Write-Host ""
Write-Host "  排查日志：" -ForegroundColor Gray
Write-Host "    $script:LogPath" -ForegroundColor DarkGray
Write-Host "    $env:ProgramData\ssh\logs\sshd.log" -ForegroundColor DarkGray
Write-Host ""

try { Stop-Transcript | Out-Null } catch {}
