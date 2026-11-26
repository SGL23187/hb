#!/usr/bin/env python3
"""备用方案：把整个引导脚本加密成载荷，解密逻辑写在用户手敲的那行命令里。

与默认方案的区别：
  默认：托管混淆后的明文脚本，口令只在脚本内部解 authkey。
        短链服务商可以把整段替换成任意 PowerShell，照样以管理员权限执行。
  本方案：托管 AES-256-CBC 密文，解密所需的盐/口令都在命令行里。
        短链改内容也解不开 → iex 收到乱码 → 抛解析错 → 不执行。

代价：命令从 30 字符变成 280 字符。只有当「分发渠道不可信」是真实威胁
（面向陌生机器、公开文档、第三方转发）时才值得。

    python3 pack.py -o <输出目录> [--url u.tn/xx]

产出：
    <输出目录>/payload.txt   托管给公网的内容（base64 密文）
    <输出目录>/command.txt   用户要粘贴的那一行

盐和 IV 固定（来自凭据文件），所以内容怎么改都不用换命令。
"""
import argparse
import base64
import hashlib
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import config  # noqa: E402
import make    # noqa: E402

URL_PLACEHOLDER = "u.tn/xx"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-o", "--out", default=".")
    ap.add_argument("--url", default=URL_PLACEHOLDER, help="载荷的公网地址（不含协议）")
    a = ap.parse_args()

    cfg = config.ensure_material(config.load())
    src, _, _ = make.render(cfg)

    salt = base64.b64decode(cfg["salt"])
    iv = base64.b64decode(cfg["iv"])
    pwd = str(int(cfg["passcode"]) + int(cfg["shift"])).encode()
    key = hashlib.pbkdf2_hmac("sha1", pwd, salt, int(cfg["iterations"]), 32)

    enc = make.aes_cbc(key, iv, src)
    if make.aes_cbc(key, iv, enc, decrypt=True) != src:
        sys.exit("自检失败：解密结果与源码不一致")

    os.makedirs(a.out, exist_ok=True)
    b64 = base64.b64encode(enc).decode()
    open(os.path.join(a.out, "payload.txt"), "w", newline="\n").write(b64 + "\n")

    cmd = (
        "$x=irm -useb %s;"
        "$r=[Security.Cryptography.Rfc2898DeriveBytes]::new('%d','%s',%d);"
        "$e=[Security.Cryptography.Aes]::Create();"
        "$e.Key=$r.GetBytes(32);$e.IV=$r.GetBytes(16);"
        "iex([Text.Encoding]::UTF8.GetString("
        "$e.CreateDecryptor().TransformFinalBlock($x,0,$x.Length)))"
    ) % (a.url, int(cfg["passcode"]) + int(cfg["shift"]), cfg["salt"], int(cfg["iterations"]))
    open(os.path.join(a.out, "command.txt"), "w", newline="\n").write(cmd + "\n")

    print("源码     : %d 字节" % len(src))
    print("密文     : %d 字节（base64 后 %d）" % (len(enc), len(b64)))
    print("载荷     : %s/payload.txt" % a.out)
    print("命令     : %d 字符 -> %s/command.txt" % (len(cmd), a.out))
    print("自检通过 : 逐字节往返一致")
    print()
    print("注意：托管时必须返回 application/octet-stream，否则 irm 给的是 string")
    print("      而不是 byte[]，TransformFinalBlock 会因类型不匹配报错。")


if __name__ == "__main__":
    main()
