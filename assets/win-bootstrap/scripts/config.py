#!/usr/bin/env python3
"""配置与凭据的加载 / 初始化。

设计原则：**skill 目录里不存任何凭据**。
凭据放在 ~/.config/win-bootstrap/credentials.json（chmod 600），
这样一个 skill 可以被多个项目复用，凭据只有本机一份。

环境变量 WIN_BOOTSTRAP_CONFIG 可覆盖路径。
"""
import base64
import json
import os
import secrets
import sys

DEFAULT_PATH = os.path.expanduser("~/.config/win-bootstrap/credentials.json")

TEMPLATE = {
    "authkey": "",
    "passcode": "",
    "shift": 2,
    "iterations": 3000000,
    "salt": "",
    "iv": "",
    "ssh_pubkey": "",
    "expires": "",
}


def path():
    return os.environ.get("WIN_BOOTSTRAP_CONFIG") or DEFAULT_PATH


def load(required=True):
    p = path()
    if not os.path.exists(p):
        if not required:
            return None
        sys.exit(
            "未找到凭据文件：%s\n"
            "先运行：python3 %s/init.py\n"
            % (p, os.path.dirname(os.path.abspath(__file__)))
        )
    cfg = dict(TEMPLATE)
    cfg.update(json.load(open(p, encoding="utf-8")))
    return cfg


def save(cfg):
    p = path()
    os.makedirs(os.path.dirname(p), exist_ok=True)
    with open(p, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, ensure_ascii=False)
        f.write("\n")
    os.chmod(p, 0o600)      # 唯一的明文 authkey 副本，只有本用户可读
    return p


def ensure_material(cfg):
    """salt / iv 缺失时补上并落盘。固定下来才能做到「改内容不改命令」。"""
    changed = False
    if not cfg.get("salt"):
        cfg["salt"] = base64.b64encode(os.urandom(16)).decode()
        changed = True
    if not cfg.get("iv"):
        cfg["iv"] = base64.b64encode(os.urandom(16)).decode()
        changed = True
    if changed:
        save(cfg)
    return cfg


def mask(s, keep=6):
    if not s:
        return "(空)"
    if len(s) <= keep * 2:
        return "*" * len(s)
    return s[:keep] + "*" * (len(s) - keep * 2) + s[-keep:]


def gen_passcode():
    """6 位随机数字：足够好记，也把纯暴力空间从 10^5 抬到 10^6。"""
    return str(secrets.randbelow(900000) + 100000)
