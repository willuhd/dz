#!/usr/bin/env python3
"""The REAL page over HTTP, with fixture state and nothing else.

The popover host is a real WKWebView, so the page has to arrive over http: a
file:// document would have a different origin, a different __DZ_UI_TOKEN story
and no fetch(). This server answers exactly the requests dz/MCPServer.swift
answers for the panel:

    GET  /            the page itself, read once at startup
    GET  /api/state   the current fixture, re-read from disk on every request
    POST /api/*       {"ok":true} - the page only clicks through these, the host
                      drives state by rewriting the fixture file instead

Everything else returns {"ok":true,"fixture":true} so a stray fetch is noise in
the log rather than a page-level error.

The fixture file is <rundir>/state.json, written by the host before each push.
No endpoint changes state: there is one fewer moving part than a control API.

usage: serve.py <page.html> <rundir>
prints: LISTENING <port>   (then every request in <rundir>/server.log)
"""
import http.server
import os
import signal
import sys
import threading

PAGE = os.path.abspath(sys.argv[1])
RUNDIR = os.path.abspath(sys.argv[2])
STATE = os.path.join(RUNDIR, "state.json")
LOG = os.path.join(RUNDIR, "server.log")

with open(PAGE, "rb") as f:
    PAGE_BYTES = f.read()

_loglock = threading.Lock()


def log(line):
    with _loglock:
        with open(LOG, "a") as f:
            f.write(line + "\n")


class Handler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "dz-fixture/1"

    def log_message(self, fmt, *args):
        log("%s %s" % (self.command, self.path))

    def _send(self, code, body, ctype):
        try:
            self.send_response(code)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.write(body)
        except (BrokenPipeError, ConnectionResetError):
            log("client went away: %s %s" % (self.command, self.path))

    def do_GET(self):
        path = self.path.split("?")[0]
        if path == "/" or path == "/index.html":
            self._send(200, PAGE_BYTES, "text/html; charset=utf-8")
        elif path == "/api/state":
            try:
                with open(STATE, "rb") as f:
                    body = f.read()
            except FileNotFoundError:
                body = b'{"error":"no fixture written yet"}'
            self._send(200, body, "application/json")
        else:
            log("unhandled GET %s" % path)
            self._send(200, b'{"ok":true,"fixture":true}', "application/json")

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            self.rfile.read(n)
        log("POST %s" % self.path)
        self._send(200, b'{"ok":true,"fixture":true}', "application/json")


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def handle_error(self, request, client_address):
        log("handler error for %s" % (client_address,))


def main():
    server = Server(("127.0.0.1", 0), Handler)
    log("serving %s on port %d" % (PAGE, server.server_address[1]))

    def bye(*_):
        server.server_close()
        os._exit(0)

    signal.signal(signal.SIGTERM, bye)
    signal.signal(signal.SIGINT, bye)
    print("LISTENING %d" % server.server_address[1], flush=True)
    server.serve_forever(poll_interval=0.1)


if __name__ == "__main__":
    main()
