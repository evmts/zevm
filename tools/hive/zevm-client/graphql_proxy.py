#!/usr/bin/env python3
"""Transparent HTTP proxy for GraphQL upstream forwarding (no fixture overrides)."""
import argparse
import http.client
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class GraphQLProxy(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        self.forward(body)

    def do_GET(self):
        self.forward(None)

    def log_message(self, fmt, *args):
        return

    def forward(self, body):
        upstream_port = self.server.upstream_port
        headers = {
            key: value
            for key, value in self.headers.items()
            if key.lower() not in {"connection", "content-length", "host", "transfer-encoding"}
        }
        headers["Host"] = f"127.0.0.1:{upstream_port}"
        if body is not None:
            headers["Content-Length"] = str(len(body))

        conn = http.client.HTTPConnection("127.0.0.1", upstream_port, timeout=15)
        try:
            conn.request(self.command, self.path, body=body, headers=headers)
            response = conn.getresponse()
            response_body = response.read()
            self.send_response(response.status, response.reason)
            for key, value in response.getheaders():
                if key.lower() not in {"connection", "content-length", "transfer-encoding"}:
                    self.send_header(key, value)
            self.send_header("Content-Length", str(len(response_body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(response_body)
        except (OSError, http.client.HTTPException) as exc:
            print(f"graphql_proxy: upstream forward failed: {exc}", file=sys.stderr, flush=True)
            err_body = f"upstream error: {exc}".encode("utf-8")
            self.send_response(502, "Bad Gateway")
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.send_header("Content-Length", str(len(err_body)))
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(err_body)
        finally:
            conn.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--listen-host", default="127.0.0.1")
    parser.add_argument("--listen-port", type=int, required=True)
    parser.add_argument("--upstream-port", type=int, required=True)
    args = parser.parse_args()

    server = ThreadingHTTPServer((args.listen_host, args.listen_port), GraphQLProxy)
    server.upstream_port = args.upstream_port
    server.serve_forever()


if __name__ == "__main__":
    main()
