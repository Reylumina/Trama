#!/usr/bin/env python3
"""本地 OpenAI 兼容 SSE 服务，供 Stream Check 在模拟器里伪装大段生成。"""

from __future__ import annotations

import json
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CHUNKS = [
    (
        f"第{i}段：流式输出测试片段，用于校验多段文本渲染、行高计算与滚动锚点稳定性。"
        "本段仅用于模拟长文增量推送过程，不代表真实作品内容。"
    )
    for i in range(1, 91)
]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def do_GET(self) -> None:  # noqa: N802
        if self.path == "/health":
            self.send_response(200)
            self.send_header("Content-Type", "text/plain")
            self.end_headers()
            self.wfile.write(b"ok")
            return
        self.send_error(404)

    def do_POST(self) -> None:  # noqa: N802
        length = int(self.headers.get("Content-Length", "0"))
        if length:
            self.rfile.read(length)

        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()

        for text in CHUNKS:
            payload = json.dumps(
                {"choices": [{"delta": {"content": text}}]},
                ensure_ascii=False,
            )
            self.wfile.write(f"data: {payload}\n\n".encode())
            self.wfile.flush()
            time.sleep(0.03)

        self.wfile.write(b"data: [DONE]\n\n")
        self.wfile.flush()

    def log_message(self, *args: object) -> None:
        return


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", 8765), Handler).serve_forever()
