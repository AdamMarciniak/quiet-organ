#!/usr/bin/env python3
"""Serve one chosen transfer ZIP on a LAN, with a random URL and resumable downloads."""
import argparse
import html
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import ipaddress
from pathlib import Path
import secrets
import threading
from urllib.parse import urlsplit


def byte_range(header, size):
    if not header:
        return 0, size - 1, False
    if not header.startswith('bytes=') or ',' in header:
        raise ValueError('Only a single byte range is supported')
    first, last = header[6:].split('-', 1)
    if not first:
        length = int(last)
        if length <= 0:
            raise ValueError('Invalid suffix')
        return max(0, size - length), size - 1, True
    start = int(first)
    end = min(int(last), size - 1) if last else size - 1
    if start < 0 or start >= size or end < start:
        raise ValueError('Invalid range')
    return start, end, True


def handler_for(bundle, token):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = 'HTTP/1.1'
        def log_message(self, *_):
            pass  # Do not write the private download URL into access logs.
        def do_HEAD(self):
            self.serve(False)
        def do_GET(self):
            self.serve(True)
        def serve(self, body):
            path = urlsplit(self.path).path
            if path == '/' + token:
                page = (f'<!doctype html><meta name="viewport" content="width=device-width"><title>Quiet Organ transfer</title>'
                        f'<body style="font:20px system-ui;max-width:700px;margin:60px auto;padding:20px">'
                        f'<h1>Quiet Organ</h1><p>Download the app and your imported organs directly from the other Mac.</p>'
                        f'<p><a href="/{token}/Quiet-Organ-Transfer.zip">Download ({bundle.stat().st_size / 1024**3:.2f} GB)</a></p>'
                        f'<p>After downloading, unzip and keep the app and Organs folder together. Open Quiet Organ.app. '
                        f'To choose Cracow, click Open organ and select Organs / Cracow / organ.json.</p>'
                        f'<p>Keep the sending Mac awake and both computers on the same Wi-Fi during the download.</p></body>').encode()
                self.send_response(200); self.send_header('Content-Type', 'text/html; charset=utf-8')
                self.send_header('Content-Length', str(len(page))); self.end_headers()
                if body: self.wfile.write(page)
                return
            if path != '/' + token + '/Quiet-Organ-Transfer.zip':
                self.send_error(404); return
            size = bundle.stat().st_size
            try:
                start, end, partial = byte_range(self.headers.get('Range'), size)
            except (ValueError, TypeError):
                self.send_response(416); self.send_header('Content-Range', f'bytes */{size}')
                self.send_header('Content-Length', '0'); self.end_headers(); return
            self.send_response(206 if partial else 200)
            self.send_header('Content-Type', 'application/zip')
            self.send_header('Content-Disposition', 'attachment; filename="Quiet-Organ-Transfer.zip"')
            self.send_header('Accept-Ranges', 'bytes')
            self.send_header('Content-Length', str(end - start + 1))
            if partial: self.send_header('Content-Range', f'bytes {start}-{end}/{size}')
            self.end_headers()
            if body:
                try:
                    with bundle.open('rb') as f:
                        f.seek(start); remaining = end - start + 1
                        while remaining:
                            block = f.read(min(1024 * 1024, remaining))
                            if not block: break
                            self.wfile.write(block); remaining -= len(block)
                except (BrokenPipeError, ConnectionResetError):
                    pass
    return Handler


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('bundle', type=Path)
    parser.add_argument('--bind', required=True, help='Private LAN IPv4 address of this computer')
    parser.add_argument('--port', type=int, default=8765)
    parser.add_argument('--hours', type=float, default=2)
    args = parser.parse_args()
    address = ipaddress.ip_address(args.bind)
    if not address.is_private or address.is_unspecified or address.is_multicast:
        parser.error('Choose a private LAN address, not a public or wildcard address')
    bundle = args.bundle.resolve(strict=True)
    if not bundle.is_file() or bundle.suffix.lower() != '.zip': parser.error('Choose a ZIP file')
    if args.hours <= 0: parser.error('--hours must be positive')
    token = secrets.token_urlsafe(24)
    server = ThreadingHTTPServer((args.bind, args.port), handler_for(bundle, token))
    server.daemon_threads = True
    timer = threading.Timer(args.hours * 3600, server.shutdown); timer.daemon = True; timer.start()
    print(f'Open on the other computer: http://{args.bind}:{args.port}/{token}', flush=True)
    print(f'Sharing only {bundle.name}. Stops after {args.hours:g} hours or Ctrl+C.', flush=True)
    try: server.serve_forever()
    except KeyboardInterrupt: pass
    finally: timer.cancel(); server.server_close()

if __name__ == '__main__': main()
