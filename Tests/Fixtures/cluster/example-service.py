#!/usr/bin/python3
"""Stand-ins for services a cluster moves: `builds PORT FOLDER` lists a folder of builds, `board PORT FOLDER`
keeps rows in a SQLite database. With LIFE set, each writes its process and the time there every 50 ms."""
import json
import os
import sqlite3
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

kind, port, folder = sys.argv[1], int(sys.argv[2]), sys.argv[3]
lock = threading.Lock()
db = None
if kind == "board":
    os.makedirs(folder, exist_ok=True)
    db = sqlite3.connect(os.path.join(folder, "board.db"), check_same_thread=False)
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("CREATE TABLE IF NOT EXISTS rows(text TEXT)")
    db.commit()


def live():
    with open(os.environ["LIFE"], "a") as out:
        while True:
            out.write(f"{os.getpid()} {time.time()}\n")
            out.flush()
            time.sleep(0.05)


class Handler(BaseHTTPRequestHandler):
    def reply(self, status, body):
        self.send_response(status)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.path == "/slow":  # An answer that has begun and isn't whole for a while.
            self.wfile.flush()
            time.sleep(0.4)
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self):
        if self.path in ("/where", "/slow"):
            return self.reply(200, folder.encode())
        if kind == "board":
            with lock:
                return self.reply(200, json.dumps([r[0] for r in db.execute("SELECT text FROM rows ORDER BY rowid")]).encode())
        name = os.path.join(folder, os.path.basename(self.path)) if self.path != "/" else ""
        if name and os.path.isfile(name):
            with open(name, "rb") as f:
                return self.reply(200, f.read())
        self.reply(404 if name else 200, json.dumps(sorted(os.listdir(folder))).encode())

    do_HEAD = do_GET

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with lock:
            db.execute("INSERT INTO rows VALUES (?)", (body.decode(),))
            db.commit()
        self.reply(200, b"saved")

    def log_message(self, *args):
        pass


if os.environ.get("LIFE"):
    threading.Thread(target=live, daemon=True).start()
ThreadingHTTPServer(("127.0.0.1", port), Handler).serve_forever()
