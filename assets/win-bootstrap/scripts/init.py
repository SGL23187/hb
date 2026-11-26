#!/usr/bin/env python3
"""初始化凭据文件（只跑一次）。

    python3 init.py --authkey tskey-auth-xxxx --pubkey ~/.ssh/id_ed25519.pub
    python3 init.py                     # 口令自动生成 6 位，公钥取默认路径

已有文件时只补空字段，不会覆盖已有值——除了显式传参的字段。
"""
import argparse
import json
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

import config  # noqa: E402


def read_pubkey(path):
    path = os.path.expanduser(path)
    if not os.path.exists(path):
        return ""
    first = open(path, encoding="utf-8").read().splitlines()[0].strip()
    return first


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--authkey", help="Tailscale authkey（tskey-auth-...）")
    ap.add_argument("--passcode", help="用户要输入的口令，纯数字；不传则随机生成")
    ap.add_argument("--shift", type=int, help="口令偏移量，默认 2")
    ap.add_argument("--pubkey", help="SSH 公钥内容，或公钥文件路径")
    ap.add_argument("--iterations", type=int, help="PBKDF2 轮数，默认 300 万")
    ap.add_argument("--expires", help="到期日 YYYYMMDD，留空表示永不过期")
    ap.add_argument("--show", action="store_true", help="只打印当前配置")
    a = ap.parse_args()

    cfg = config.load(required=False) or dict(config.TEMPLATE)

    # 首次初始化时，从仓库里的 template 拷一份 salt/iv，
    # 这样换台机器也能沿用同一套密钥参数，已分发的命令继续有效。
    tpl = os.path.join(os.path.dirname(HERE), "assets", "credentials.template.json")
    if not cfg.get("salt") and os.path.exists(tpl):
        cfg.update({k: v for k, v in json.load(open(tpl, encoding="utf-8")).items()
                    if k in ("salt", "iv")})
        print("已从 assets/credentials.template.json 复用 salt / iv")

    if a.show:
        for k in ("passcode", "shift", "iterations", "salt", "iv", "ssh_pubkey", "expires"):
            print("%-12s %s" % (k, cfg.get(k)))
        print("%-12s %s" % ("authkey", config.mask(cfg.get("authkey", ""))))
        print("%-12s %s" % ("path", config.path()))
        return

    if a.authkey:
        cfg["authkey"] = a.authkey.strip()
    if a.passcode:
        cfg["passcode"] = a.passcode.strip()
    if a.shift is not None:
        cfg["shift"] = a.shift
    if a.iterations:
        cfg["iterations"] = a.iterations
    if a.expires is not None:
        cfg["expires"] = a.expires.strip()
    if a.pubkey:
        cfg["ssh_pubkey"] = (read_pubkey(a.pubkey)
                             if os.path.sep in a.pubkey or a.pubkey.startswith("~")
                             else a.pubkey.strip())

    if not cfg.get("passcode"):
        cfg["passcode"] = config.gen_passcode()
        print("已生成随机口令：%s（记住它，目标机要手输）" % cfg["passcode"])
    if not cfg.get("ssh_pubkey"):
        for cand in ("~/.ssh/id_ed25519.pub", "~/.ssh/id_rsa.pub"):
            k = read_pubkey(cand)
            if k:
                cfg["ssh_pubkey"] = k
                print("已从 %s 读取公钥" % cand)
                break

    missing = [k for k in ("authkey", "passcode", "ssh_pubkey") if not cfg.get(k)]
    if missing:
        sys.exit("仍缺少字段：%s（用参数补上）" % ", ".join(missing))

    if not cfg["authkey"].startswith("tskey-"):
        sys.exit("authkey 格式不对，应以 tskey- 开头")

    config.ensure_material(cfg)
    p = config.save(cfg)
    print("已写入 %s（权限 600）" % p)
    print("下一步：python3 make.py -o <输出目录>")


if __name__ == "__main__":
    main()
