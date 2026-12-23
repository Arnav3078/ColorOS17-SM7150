#!/usr/bin/env python3
"""Upload built ROM zip(s) in out/ to GoFile."""
import glob
import os
import sys
import requests

out_dir = os.environ.get("OUT_DIR", "out")
token = os.environ.get("GOFILE_TOKEN", "").strip()
files = sorted(glob.glob(os.path.join(out_dir, "*.zip")))
if not files:
    print(f"ERROR: No .zip files found in {out_dir}", file=sys.stderr)
    sys.exit(1)

srv_resp = requests.get("https://api.gofile.io/servers", timeout=30)
srv_resp.raise_for_status()
servers = srv_resp.json().get("data", {}).get("servers", [])
if not servers:
    print("ERROR: GoFile returned no upload servers", file=sys.stderr)
    sys.exit(1)

server = servers[0]["name"]
upload_url = f"https://{server}.gofile.io/contents/uploadfile"
headers = {"Authorization": f"Bearer {token}"} if token else {}

summary_lines = ["## GoFile Upload Links\n"]
for fp in files:
    name = os.path.basename(fp)
    print(f"Uploading {name} to {upload_url}...")
    with open(fp, "rb") as f:
        resp = requests.post(upload_url, headers=headers, files={"file": (name, f)}, timeout=3600)
    resp.raise_for_status()
    data = resp.json()
    if data.get("status") != "ok":
        print(f"ERROR uploading {name}: {data}", file=sys.stderr)
        sys.exit(1)
    dl_page = data["data"]["downloadPage"]
    print(f"SUCCESS: {name} -> {dl_page}")
    summary_lines.append(f"- **{name}**: {dl_page}\n")

summary_path = os.environ.get("GITHUB_STEP_SUMMARY")
if summary_path:
    with open(summary_path, "a", encoding="utf-8") as sf:
        sf.write("".join(summary_lines))
