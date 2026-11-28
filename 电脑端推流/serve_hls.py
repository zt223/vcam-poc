# -*- coding: utf-8 -*-
"""HLS 分片 HTTP 服务：给 AVPlayer 提供 live.m3u8 + ts 分片。
关键点：必须禁用缓存，否则 iPhone 端会一直读旧的 m3u8（分片已滚动但列表没更新）。
"""
import os, sys, http.server, socketserver

PORT = int(os.environ.get("VCAM_PORT", "8080"))
ROOT = os.path.dirname(os.path.abspath(__file__))
HLS_DIR = os.path.join(ROOT, "hls")


class NoCacheHandler(http.server.SimpleHTTPRequestHandler):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, directory=HLS_DIR, **kwargs)

    def end_headers(self):
        self.send_header("Cache-Control", "no-store, no-cache, must-revalidate, max-age=0")
        self.send_header("Pragma", "no-cache")
        self.send_header("Expires", "0")
        self.send_header("Access-Control-Allow-Origin", "*")
        super().end_headers()

    def log_message(self, fmt, *args):
        # 分片请求很频繁，只打印 m3u8 请求，避免刷屏
        if "m3u8" in (args[0] if args else ""):
            super().log_message(fmt, *args)


class ThreadedServer(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True


if __name__ == "__main__":
    os.makedirs(HLS_DIR, exist_ok=True)
    with ThreadedServer(("0.0.0.0", PORT), NoCacheHandler) as httpd:
        print("HLS server on 0.0.0.0:%d  root=%s" % (PORT, HLS_DIR), flush=True)
        try:
            httpd.serve_forever()
        except KeyboardInterrupt:
            print("stopped", flush=True)
