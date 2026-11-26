#!/usr/bin/env python3
"""极简脚本托管服务：白名单、不列目录、强制 UTF-8。

    python3 serve.py <目录> [端口] [文件名]

为什么不用 `python -m http.server`：
  1. 它不声明 charset，PS 5.1 的 irm 按 Latin-1 解码，中文注释立刻变乱码；
  2. 它会列目录，等于把托管目录暴露成索引页；
  3. 它没有白名单，目录里的凭据文件、源码都能被直接取走。

只要还能收到 `200` + `text/plain; charset=utf-8`，行为就是对的。
"""
import http.server
import os
import sys

ROOT = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else "."
FILE = sys.argv[3] if len(sys.argv) > 3 else "setup.ps1"
# 别名表：短路径方便手打，也顺手去掉 .ps1 这种显眼后缀
ALIAS = {"a": FILE, "s": FILE, "": ""}


class Handler(http.server.BaseHTTPRequestHandler):
    server_version = "wb-bootstrap/2.0"

    def do_GET(self):
        name = self.path.lstrip("/").split("?")[0]
        if not name or name == "index.html":
            self.send_response(404)
            self.end_headers()
            return
        name = ALIAS.get(name, name)
        if name != FILE:
            self.send_response(404)
            self.end_headers()
            return

        path = os.path.join(ROOT, name)
        if not os.path.isfile(path):
            self.send_response(404)
            self.end_headers()
            return

        with open(path, "rb") as f:
            data = f.read()

        self.send_response(200)
        # charset 必须显式声明，否则 PS 5.1 的 irm 按 Latin-1 解码导致中文乱码
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, fmt, *args):
        sys.stderr.write("%s - %s\n" % (self.address_string(), fmt % args))


if __name__ == "__main__":
    port = int(sys.argv[2]) if len(sys.argv) > 2 else 8080
    if not os.path.isdir(ROOT):
        sys.exit("目录不存在：%s" % ROOT)
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), Handler)
    print("serving %s/%s on 127.0.0.1:%d" % (ROOT, FILE, port), flush=True)
    srv.serve_forever()
