#!/usr/bin/env python3
"""Regression test: the admin dashboard must render on the PINNED Python deps.

A Starlette major can break `GET /` (500) while `/api/health` stays green.
Needs: pip install -r admin/requirements.txt
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ADMIN = os.path.join(HERE, "..", "admin")

os.environ["ADMIN_PASSWORD"] = "render-test-not-a-real-secret"
os.environ.pop("ADMIN_IP_WHITELIST", None)
os.chdir(ADMIN)  # main.py loads templates from the relative "templates" dir
sys.path.insert(0, ADMIN)

try:
    from fastapi.testclient import TestClient
    import main
except ImportError as e:
    print(f"  FAIL  cannot import the admin app ({e}); "
          "run: pip install -r admin/requirements.txt")
    sys.exit(1)

AUTH = ("any", os.environ["ADMIN_PASSWORD"])
passed = failed = 0


def check(label, cond):
    global passed, failed
    if cond:
        passed += 1
        print(f"  ok    {label}")
    else:
        failed += 1
        print(f"  FAIL  {label}")


print("admin dashboard render (pinned deps)")
client = TestClient(main.app, raise_server_exceptions=False)

r = client.get("/api/health")
check("/api/health answers 200 without auth", r.status_code == 200)
# Anti-fingerprinting: /api/health must not leak a distinguishing MoaV detail.
check("/api/health body is minimal (no timestamp/build)", r.json() == {"status": "ok"})
# The Server banner must not advertise uvicorn (a Python-admin-service tell);
# it is normalized to blend with the decoy nginx on :80.
srv = r.headers.get("server", "")
check(f"Server banner is not uvicorn (got '{srv}')", "uvicorn" not in srv.lower())

r = client.get("/")
check("dashboard without credentials is 401", r.status_code == 401)

r = client.get("/", auth=("any", "wrong-password"))
check("dashboard with a wrong password is 401", r.status_code == 401)

r = client.get("/", auth=AUTH)
check(f"dashboard renders (200, got {r.status_code})", r.status_code == 200)
check("dashboard is HTML", "text/html" in r.headers.get("content-type", ""))
check("dashboard body is the rendered template", "<!DOCTYPE html>" in r.text)

# Lantern in the user list: the tag follows the user's own bundle (lantern.json
# is written only for a user on the Lantern roster), like every other bearer.
import tempfile
from pathlib import Path

with tempfile.TemporaryDirectory() as tmp:
    bundles = Path(tmp)
    (bundles / "alice").mkdir()
    (bundles / "alice" / "lantern.json").write_text("{}")
    (bundles / "alice" / "reality.txt").write_text("x")
    (bundles / "bob").mkdir()
    (bundles / "bob" / "reality.txt").write_text("x")
    saved, main.BUNDLE_PATHS = main.BUNDLE_PATHS, [bundles]
    try:
        users = {u["username"]: u for u in main.list_users()}
        check("a user with lantern.json in the bundle is listed as a Lantern user",
              users.get("alice", {}).get("has_lantern") is True)
        check("a user without it is not",
              users.get("bob", {}).get("has_lantern") is False)
        r = client.get("/", auth=AUTH)
        check("the user table tags the Lantern user", r.status_code == 200
              and r.text.count('>Lantern</span>') == 1)
        check("the users summary counts Lantern users",
              '<span class="stat-val green">1</span> Lantern' in r.text)
    finally:
        main.BUNDLE_PATHS = saved

r = client.get("/", auth=AUTH)
check("no Lantern user, no Lantern count in the summary", "</span> Lantern</span>" not in r.text)
names = [s["name"] for s in main.get_services_status()]
check("the Lantern bearer has a service card", "lantern" in names
      and main.SERVICE_CONTAINERS.get("lantern") == "moav-lantern")

r = client.get("/api/stats", auth=AUTH)
check("/api/stats answers 200 JSON", r.status_code == 200 and isinstance(r.json(), dict))

print(f"\n{passed} passed, {failed} failed")
sys.exit(1 if failed else 0)
