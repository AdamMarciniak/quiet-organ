#!/usr/bin/env python3
"""Receive Quiet Organ performance batches over paired local HTTPS."""
import argparse
import datetime
import hmac
import http.server
import json
import math
import os
import pathlib
import sqlite3
import subprocess
import tempfile
import time
import ssl
import uuid

DEFAULT = pathlib.Path.home() / "Library/Application Support/QuietOrganReceiver"
MAX_BODY = 512 * 1024


def database(directory):
    db = sqlite3.connect(directory / "performance.sqlite3", timeout=5)
    return db


def prepare(directory):
    with database(directory) as db:
        db.execute("PRAGMA journal_mode=WAL")
        db.execute("""CREATE TABLE IF NOT EXISTS samples (
            batch TEXT NOT NULL, ordinal INTEGER NOT NULL, session TEXT NOT NULL,
            captured REAL NOT NULL, received REAL NOT NULL, metrics TEXT NOT NULL,
            PRIMARY KEY (batch, ordinal)) WITHOUT ROWID""")
        db.execute("CREATE INDEX IF NOT EXISTS by_capture ON samples(captured)")


def decode_batches(batches):
    if not isinstance(batches, list) or not 1 <= len(batches) <= 8:
        raise ValueError("invalid batch count")
    received = datetime.datetime.now(datetime.timezone.utc).timestamp()
    for batch in batches:
        batch_id, session = (str(uuid.UUID(batch[key])) for key in ("id", "session"))
        rows = batch["rows"]
        if not isinstance(rows, list) or not 1 <= len(rows) <= 30:
            raise ValueError("invalid sample count")
        for i, row in enumerate(rows):
            captured = float(row["time"])
            if not math.isfinite(captured) or not isinstance(row.get("renderPeakPct"), (int, float)):
                raise ValueError("invalid sample")
            metrics = json.dumps(row, allow_nan=False, separators=(",", ":"))
            if len(metrics) > 4096:
                raise ValueError("oversized sample")
            yield batch_id, i, session, captured, received, metrics


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        if self.path != "/v1/performance":
            return self.send_error(404)
        expected = "Bearer " + self.server.token
        if not hmac.compare_digest(self.headers.get("Authorization", "").encode(), expected.encode()):
            return self.send_error(403)
        try:
            size = int(self.headers.get("Content-Length", 0))
            if not 0 < size <= MAX_BODY:
                return self.send_error(413)
            payload = self.rfile.read(size)
            if len(payload) != size:
                return self.send_error(400)
            rows = list(decode_batches(json.loads(payload)))
        except (ValueError, TypeError, KeyError, AttributeError, OverflowError, RecursionError):
            return self.send_error(400)
        try:
            with database(self.server.directory) as db:
                db.executemany("INSERT INTO samples VALUES (?,?,?,?,?,?) ON CONFLICT(batch,ordinal) DO NOTHING", rows)
        except sqlite3.Error:
            return self.send_error(503)
        self.send_response(204)
        self.end_headers()


def local_tls(directory, host, openssl):
    # Keep the paired private CA stable while rotating the short-lived TLS leaf.
    leaf, key = directory / "listener.pem", directory / "listener.key"
    fresh = leaf.exists() and key.exists() and subprocess.run(
        [openssl, "x509", "-in", leaf, "-checkend", str(14 * 86400), "-noout"],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
    if fresh:
        fresh = subprocess.run([openssl, "verify", "-x509_strict", "-verify_hostname", host,
                                "-CAfile", directory / "pairing-ca.pem", leaf],
                               stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode == 0
    if not fresh:
        with tempfile.TemporaryDirectory(dir=directory) as tmp:
            stage = pathlib.Path(tmp)
            def run(*args):
                subprocess.run([openssl, *args], check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
            run("req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=Quiet Organ local listener",
                "-keyout", stage / "key", "-out", stage / "request")
            (stage / "extensions").write_text(
                "basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\n"
                "subjectKeyIdentifier=hash\nauthorityKeyIdentifier=keyid:always\n"
                "extendedKeyUsage=serverAuth\nsubjectAltName=DNS:" + host + "\n")
            run("x509", "-req", "-in", stage / "request", "-CA", directory / "pairing-ca.pem",
                "-CAkey", directory / "pairing-ca.key", "-set_serial", str(uuid.uuid4().int),
                "-days", "90", "-sha256", "-extfile", stage / "extensions", "-out", stage / "leaf")
            (stage / "key").replace(key)
            (stage / "leaf").replace(leaf)
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    tls.minimum_version = ssl.TLSVersion.TLSv1_2
    tls.load_cert_chain(leaf, key)
    return tls


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def service_actions(self):
        if time.monotonic() >= self.next_check:
            self.tls = local_tls(self.directory, self.host, self.openssl)
            self.next_check = time.monotonic() + 86400

    def finish_request(self, sock, address):
        sock.settimeout(10)
        try:
            with self.tls.wrap_socket(sock, server_side=True) as secure:
                super().finish_request(secure, address)
        except (ssl.SSLError, OSError):
            pass


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--directory", type=pathlib.Path, default=DEFAULT)
    parser.add_argument("--bind", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=48180)
    args = parser.parse_args()
    os.umask(0o077)
    prepare(args.directory)
    config = json.loads((args.directory / "listener.json").read_text())
    with Server((args.bind, args.port), Handler) as server:
        server.directory = args.directory
        server.host = config["host"]
        server.openssl = config["openssl"]
        server.next_check = 0
        server.service_actions()
        server.token = (args.directory / "token").read_text().strip()
        if len(server.token) != 64:
            raise ValueError("invalid receiver token")
        server.serve_forever()


if __name__ == "__main__":
    main()
