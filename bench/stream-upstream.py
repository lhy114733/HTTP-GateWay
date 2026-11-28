#!/usr/bin/env python3
"""Local benchmark fixture serving a deterministic 16 MiB chunked response."""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import time


BODY = bytes(range(256)) * 64
FRAME = b"4000\r\n" + BODY + b"\r\n"
CHUNKS = 1024


class StreamHandler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        if self.path == "/healthz":
            body = b'{"ok":true}'
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path != "/stream":
            self.send_error(404)
            return

        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Transfer-Encoding", "chunked")
        self.send_header("Connection", "close")
        try:
            self.end_headers()
            for _ in range(CHUNKS):
                self.wfile.write(FRAME)
            self.wfile.write(b"0\r\n\r\n")
        except (BrokenPipeError, ConnectionResetError):
            print(f"ts_ms={time.time_ns() // 1_000_000} event=fixture_peer_closed", flush=True)
        finally:
            self.close_connection = True


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--bind", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=8080)
    args = parser.parse_args()
    with ThreadingHTTPServer((args.bind, args.port), StreamHandler) as server:
        print(f"Stream fixture listening on {args.bind}:{server.server_port}", flush=True)
        server.serve_forever()
