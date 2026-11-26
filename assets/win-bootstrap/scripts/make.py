#!/usr/bin/env python3
"""一步生成可分发的引导脚本。

读凭据 -> 加密 authkey -> 填模板 -> 混淆 -> 写出 setup.ps1

用法：
    python3 make.py                  # 输出到当前目录
    python3 make.py -o /path/dir     # 输出到指定目录

只依赖 openssl 命令行做 AES，避免引入加密库。
同样的凭据 + 同样的模板 = 同样的输出，可以拿来做回归比对。
"""
import argparse
import base64
import hashlib
import os
import subprocess
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import build          # noqa: E402
import config         # noqa: E402

ASSETS = os.path.join(os.path.dirname(HERE), "assets")
TEMPLATE = os.path.join(ASSETS, "setup.src.ps1")


def aes_cbc(key, iv, data, decrypt=False):
    cmd = ["openssl", "enc", "-aes-256-cbc", "-nosalt", "-K", key.hex(), "-iv", iv.hex()]
    if decrypt:
        cmd.insert(2, "-d")
    p = subprocess.run(cmd, input=data, capture_output=True)
    if p.returncode != 0:
        raise RuntimeError(p.stderr.decode("utf-8", "replace"))
    return p.stdout


def render(cfg):
    """把凭据渲染进模板，返回可读源码（bytes）。"""
    cfg = config.ensure_material(cfg)

    salt = base64.b64decode(cfg["salt"])
    iv = base64.b64decode(cfg["iv"])
    # 用户输入 passcode，脚本内部加 shift 才是真正的派生口令
    pwd = str(int(cfg["passcode"]) + int(cfg["shift"])).encode()

    plain = cfg["authkey"].encode()
    if cfg.get("expires"):
        plain += b"|" + str(cfg["expires"]).encode()

    key = hashlib.pbkdf2_hmac("sha1", pwd, salt, int(cfg["iterations"]), 32)
    ct = aes_cbc(key, iv, plain)

    # 自检：立刻解回来，确认 PowerShell 侧参数能对上
    if aes_cbc(key, iv, ct, decrypt=True) != plain:
        sys.exit("自检失败：authkey 解密结果与原文不一致")

    mapping = {
        "{{SSH_PUBKEY}}": cfg["ssh_pubkey"],
        "{{K_ITER}}": str(cfg["iterations"]),
        "{{K_SHIFT}}": str(cfg["shift"]),
        "{{K_SALT}}": cfg["salt"],
        "{{K_IV}}": cfg["iv"],
        "{{K_CT}}": base64.b64encode(ct).decode(),
    }
    s = open(TEMPLATE, encoding="utf-8").read()
    for k, v in mapping.items():
        s = s.replace(k, v)

    left = [k for k in mapping if k in s]
    if left:
        sys.exit("模板占位符未替换干净：%s" % left)

    return s.encode("utf-8"), len(plain), len(ct)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-o", "--out", default=".", help="输出目录")
    ap.add_argument("--name", default="setup.ps1", help="输出文件名")
    a = ap.parse_args()

    cfg = config.load()
    for f in ("authkey", "passcode", "ssh_pubkey"):
        if not cfg.get(f):
            sys.exit("凭据缺少字段 %s，先跑 init.py 补齐" % f)

    src, plen, clen = render(cfg)
    text = build.pack(src)

    os.makedirs(a.out, exist_ok=True)
    out = os.path.join(a.out, a.name)
    open(out, "w", encoding="utf-8", newline="\n").write(text)

    print("凭据     : %s" % config.path())
    print("口令     : %s  (+%d -> %d)"
          % (cfg["passcode"], int(cfg["shift"]), int(cfg["passcode"]) + int(cfg["shift"])))
    print("authkey  : %s  (%d 字节明文 -> %d 字节密文)"
          % (config.mask(cfg["authkey"]), plen, clen))
    print("公钥     : %s" % cfg["ssh_pubkey"].split()[-1])
    print("源码     : %d 字节" % len(src))
    print("发布版   : %d 字节 -> %s" % (len(text), out))
    print("自检通过 : authkey 加解密往返一致，占位符全部替换")


if __name__ == "__main__":
    main()
