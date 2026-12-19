# SPDX-License-Identifier: Apache-2.0
"""A stand-in for NeoStore's POST /v1/ci/releases, for the action's self-test.

python3 test/mock-store.py PORT LOG: serves on 127.0.0.1:PORT and appends one JSON line per upload to LOG (the
headers it got, the decoded notes, the manifest's key/version/code and the signer's public key). The bearer
`nst_refuse` gets a 422 with problem lines, as the store answers a package it refuses.
"""

import base64
import io
import json
import re
import sys
import zipfile
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, urlsplit


def claims(jwt):
    try:
        body = jwt.split(".")[1]
        return json.loads(base64.urlsafe_b64decode(body + "=" * (-len(body) % 4)))
    except Exception:
        return None


class Store(BaseHTTPRequestHandler):
    def reply(self, status, body, kind="application/json"):
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        url = urlsplit(self.path)
        channel = parse_qs(url.query).get("channel", [""])[0]
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        auth = self.headers.get("Authorization", "")
        problems = []
        if url.path != "/v1/ci/releases":
            problems.append(f"no such endpoint {url.path}")
        if channel not in ("dev", "stable"):
            problems.append(f"channel {channel!r}")
        if self.headers.get("Content-Type") != "application/octet-stream":
            problems.append("Content-Type isn't application/octet-stream")
        if not auth.startswith("Bearer ") or len(auth) < 12:
            problems.append("no bearer")
        notes = self.headers.get("X-Neo-Notes")
        if notes is not None:
            notes = base64.b64decode(notes, validate=True)
            if len(notes) > 4096:
                problems.append("notes over 4 KB")
            notes = notes.decode("utf-8")
        key = version = code = signer = None
        try:
            z = zipfile.ZipFile(io.BytesIO(body))
            manifest = z.read("manifest.toml").decode()
            signer = z.read("META/SIGNATURE")[:32].hex()
            field = lambda k: re.search(rf"^{k} = \"?([^\"\n]*)", manifest, re.M).group(1)
            key, version, code = field("key"), field("version"), int(field("code"))
        except Exception as e:
            problems.append(f"not an .npk: {e}")
        if auth == "Bearer nst_refuse":
            problems.append("code 1 isn't higher than the last one on this channel (2)")
        token = auth.removeprefix("Bearer ")
        with open(sys.argv[2], "a") as log:
            log.write(json.dumps({
                "channel": channel,
                "token": token if token.startswith("nst_") else "jwt",
                "aud": (claims(token) or {}).get("aud"),
                "source": self.headers.get("X-Neo-Source"),
                "notes": notes,
                "problems": problems,
                "key": key,
                "version": version,
                "code": code,
                "signer": signer,
            }) + "\n")
        if problems:
            return self.reply(422, "".join(f"problem: {p}\n" for p in problems), "text/plain")
        state = "approved" if channel == "dev" else "review"
        self.reply(200, json.dumps({"release": 7, "app": key, "version": version, "code": code, "channel": channel,
                                    "state": state, "url": f"https://store.example/app/{key}"}))


HTTPServer(("127.0.0.1", int(sys.argv[1])), Store).serve_forever()
