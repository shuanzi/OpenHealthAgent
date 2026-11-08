"""Plain HTTP synthetic receiver with its own receipt store and separate read credential."""

import hashlib
import http.client
import json
import os
import socket
import sqlite3
import time
from contextlib import closing
from http.server import BaseHTTPRequestHandler, HTTPServer

from protocol import HOOK, MAX_BODY, SUMMARY, authenticated, validate

DB = "/data/db/receipts.db"


class DualStackHTTPServer(HTTPServer):
    address_family = socket.AF_INET6

    def server_bind(self):
        self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        super().server_bind()


def metadata_only():
    return os.environ.get("RW4_METADATA_ONLY") == "1"


def initialize():
    with closing(sqlite3.connect(DB)) as db:
        db.executescript("""
            CREATE TABLE IF NOT EXISTS receipts (
                event_id TEXT PRIMARY KEY, digest TEXT NOT NULL, markdown TEXT
            );
            CREATE TABLE IF NOT EXISTS nonces (nonce TEXT PRIMARY KEY, expires INTEGER NOT NULL);
        """)
        if metadata_only():
            if db.execute('SELECT 1 FROM receipts WHERE markdown IS NOT NULL LIMIT 1').fetchone():
                raise RuntimeError('metadata mode requires a fresh receipt store')
            columns = {row[1] for row in db.execute('PRAGMA table_info(receipts)')}
            if 'rendered' not in columns:
                db.execute('ALTER TABLE receipts ADD COLUMN rendered INTEGER NOT NULL DEFAULT 0')


def receive(headers, body, secret):
    if not authenticated(headers, body, secret):
        return 401
    try:
        event = json.loads(body)
        validate(event)
    except (ValueError, TypeError, AttributeError, RecursionError):
        return 400
    digest = hashlib.sha256(json.dumps(event, separators=(",", ":"), sort_keys=True).encode()).hexdigest()
    with closing(sqlite3.connect(DB)) as db, db:
        db.execute("BEGIN IMMEDIATE")
        db.execute("DELETE FROM nonces WHERE expires < ?", (int(time.time()),))
        nonce = db.execute("INSERT OR IGNORE INTO nonces VALUES (?, ?)",
                           (headers["X-RW3-Nonce"], int(headers["X-RW3-Timestamp"]) + 300))
        if not nonce.rowcount:
            return 409
        row = db.execute("SELECT digest FROM receipts WHERE event_id=?", (event["event_id"],)).fetchone()
        if row:
            return 200 if row[0] == digest else 409
        db.execute("INSERT INTO receipts(event_id,digest) VALUES (?,?)", (event["event_id"], digest))
        return 202


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        if self.path != HOOK:
            return self.respond(404)
        lengths = self.headers.get_all("Content-Length", [])
        if (len(lengths) != 1 or not lengths[0].isascii() or not lengths[0].isdigit()
                or len(lengths[0]) > 5 or "Transfer-Encoding" in self.headers):
            return self.respond(400)
        length = int(lengths[0])
        if length > MAX_BODY:
            return self.respond(413)
        self.connection.settimeout(3)
        body = self.rfile.read(length)
        if len(body) != length:
            return self.respond(400)
        code = receive(self.headers, body, self.server.signing_secret)
        # One deliberate lost response after the commit exercises the sender's retry.
        if code == 202 and self.server.drop_first:
            self.server.drop_first = False
            return
        self.respond(code)

    def respond(self, status):
        self.send_response(status)
        self.send_header("Content-Length", "0")
        self.end_headers()


def render_next():
    with closing(sqlite3.connect(DB)) as db, db:
        condition = "rendered=0" if metadata_only() else "markdown IS NULL"
        row = db.execute("SELECT event_id FROM receipts WHERE " + condition + " LIMIT 1").fetchone()
        if not row:
            return
        with closing(http.client.HTTPConnection("health-server.railway.internal", 8787, timeout=4)) as conn:
            conn.request("GET", SUMMARY, headers={"Accept": "text/markdown",
                         "Authorization": "Bearer " + os.environ["RW3_READER_TOKEN"]})
            response = conn.getresponse()
            if response.status != 200 or response.getheader("Content-Type", "").split(";")[0] != "text/markdown":
                raise RuntimeError("private summary unavailable")
            content = response.read(65537)
            if not content or len(content) > 65536:
                raise ValueError("invalid summary size")
        text = content.decode()
        if metadata_only():
            db.execute("UPDATE receipts SET rendered=1 WHERE event_id=?", (row[0],))
        else:
            db.execute("UPDATE receipts SET markdown=? WHERE event_id=?", (text, row[0]))


if __name__ == "__main__":
    os.umask(0o077)
    initialize()
    with DualStackHTTPServer(("::", 8081), Handler) as server:
        server.signing_secret = os.environ["RW3_SIGNING_SECRET"]
        if len(server.signing_secret) < 32 or server.signing_secret == os.environ["RW3_READER_TOKEN"]:
            raise ValueError("synthetic signing credential required")
        server.drop_first = os.getenv("RW3_DROP_FIRST_REPLY") == "1"
        server.timeout = 0.25
        while True:
            server.handle_request()
            try:
                render_next()
            except (OSError, http.client.HTTPException, RuntimeError):
                time.sleep(1)
