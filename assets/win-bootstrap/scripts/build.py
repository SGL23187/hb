#!/usr/bin/env python3
"""把填好参数的 setup.src.ps1 打包成混淆版 setup.ps1。

混淆方式：gzip 压缩 -> base64 -> 切成三段字符串，前面加 6 行解压执行器。
效果是源码不可读、一眼看不出结构，但**不是加密**——任何人把那段 base64
解出来就能看到全部源码。真正的秘密只有 AES 密文里的 authkey。

gzip mtime 固定为 0，同样的输入必然得到同样的输出，方便做字节级回归。
"""
import base64
import gzip
import io
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ASSETS = os.path.join(os.path.dirname(HERE), "assets")
DEFAULT_SRC = os.path.join(ASSETS, "setup.src.ps1")

DECODER = (
    "$a='{p1}'\n"
    "$b='{p2}'\n"
    "$c='{p3}'\n"
    "$k=$a+$b+$c\n"
    "$m=New-Object IO.MemoryStream(,[Convert]::FromBase64String($k))\n"
    "$g=New-Object IO.Compression.GZipStream($m,[IO.Compression.CompressionMode]::Decompress)\n"
    "$t=(New-Object IO.StreamReader($g)).ReadToEnd()\n"
    # 5.1 上先给自己留一份源码文件：正文第一步就是「装 7 再重跑自己」，
    # 而重跑需要一个磁盘上的 .ps1 —— irm | iex 是没有文件的。
    # **必须带 BOM**：5.1 读无 BOM 的 .ps1 会按系统 ANSI（936）解码，
    # 里面的中文注释会把引号吃掉，报「表达式或语句中包含意外的标记」。
    # 这个坑 2026-11-13 实测过：7 里跑得好好的桩，在 5.1 里直接语法错。
    "if ($PSVersionTable.PSVersion.Major -lt 7) {{\n"
    "  $__s = Join-Path $env:TEMP ('hb-setup-' + [guid]::NewGuid().ToString('N') + '.ps1')\n"
    "  [IO.File]::WriteAllText($__s, $t, (New-Object Text.UTF8Encoding($true)))\n"
    "  $env:HB_SETUP_SRC = $__s\n"
    "}}\n"
    "&([scriptblock]::Create($t)) @args\n"
)


def pack(src):
    """bytes -> 混淆后的脚本文本。"""
    buf = io.BytesIO()
    with gzip.GzipFile(fileobj=buf, mode="wb", mtime=0) as f:
        f.write(src)
    b64 = base64.b64encode(buf.getvalue()).decode()
    n = len(b64)
    return DECODER.format(p1=b64[:n // 3], p2=b64[n // 3:2 * n // 3], p3=b64[2 * n // 3:])


def main():
    src_path = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_SRC
    out_path = sys.argv[2] if len(sys.argv) > 2 else "setup.ps1"

    src = open(src_path, "rb").read()
    text = pack(src)
    open(out_path, "w", encoding="utf-8", newline="\n").write(text)

    print("源文件   : %d 字节  %s" % (len(src), src_path))
    print("混淆版   : %d 字节 / %d 行  %s" % (len(text), text.count("\n"), out_path))


if __name__ == "__main__":
    main()
