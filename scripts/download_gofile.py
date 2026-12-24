#!/usr/bin/env python3
"""Download a file from a public GoFile share link (https://gofile.io/d/<id>)."""
import json
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.request

UA = "Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
LANG = "en-US"


def extract_content_id(url: str) -> str:
    m = re.search(r"gofile\.io/d/([A-Za-z0-9]+)", url)
    if m:
        return m.group(1)
    if re.fullmatch(r"[A-Za-z0-9]+", url.strip()):
        return url.strip()
    raise ValueError(f"Could not extract GoFile content ID from: {url}")


def create_guest_token() -> str:
    req = urllib.request.Request(
        "https://api.gofile.io/accounts",
        data=b"{}",
        headers={"Content-Type": "application/json", "User-Agent": UA},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=30) as r:
        payload = json.loads(r.read().decode())
    token = payload.get("data", {}).get("token", "")
    if not token:
        raise RuntimeError(f"GoFile guest token missing: {payload}")
    return token


def compute_website_token(token: str) -> str:
    node = shutil.which("node")
    if not node:
        raise RuntimeError("node is required to compute GoFile website token")
    wt_js = urllib.request.urlopen(
        urllib.request.Request("https://gofile.io/js/wt.obf.js", headers={"User-Agent": UA}),
        timeout=30,
    ).read().decode("utf-8")
    with tempfile.NamedTemporaryFile("w", suffix=".js", delete=True) as tf:
        tf.write(
            f"globalThis.navigator = {{ userAgent: {json.dumps(UA)}, language: {json.dumps(LANG)} }};\n"
            + wt_js
            + f"\nconsole.log(generateWT({json.dumps(token)}));\n"
        )
        tf.flush()
        out = subprocess.check_output([node, tf.name], text=True).strip()
    if not out:
        raise RuntimeError("generateWT returned empty output")
    return out


def main() -> None:
    if len(sys.argv) != 3:
        print(f"Usage: {sys.argv[0]} <gofile_url_or_id> <output_path>", file=sys.stderr)
        sys.exit(2)

    content_id = extract_content_id(sys.argv[1])
    dest = sys.argv[2]

    print(f"    Resolving GoFile folder {content_id}...")
    token = create_guest_token()
    wt = compute_website_token(token)

    req = urllib.request.Request(
        f"https://api.gofile.io/contents/{content_id}?cache=true",
        headers={
            "Authorization": f"Bearer {token}",
            "X-Website-Token": wt,
            "X-BL": LANG,
            "User-Agent": UA,
        },
    )
    with urllib.request.urlopen(req, timeout=30) as r:
        data = json.loads(r.read().decode())

    if data.get("status") != "ok":
        raise RuntimeError(f"GoFile API error: {data}")

    children = data.get("data", {}).get("children", {})
    if not children:
        raise RuntimeError(f"No files found in GoFile folder {content_id}")

    # Prefer the largest .zip file; fallback to largest file overall
    items = [v for v in children.values() if isinstance(v, dict) and v.get("type") == "file"]
    if not items:
        raise RuntimeError(f"No downloadable file entries in GoFile folder {content_id}")
    zips = [v for v in items if str(v.get("name", "")).lower().endswith(".zip")]
    chosen = max(zips or items, key=lambda v: int(v.get("size", 0)))

    dl_url = chosen.get("link", "")
    name = chosen.get("name", "unknown")
    size = int(chosen.get("size", 0))
    if not dl_url:
        raise RuntimeError(f"Missing download link for {name}")

    print(f"    Downloading GoFile file: {name} ({size} bytes)...")
    subprocess.check_call(
        [
            "curl",
            "-fSL",
            "--retry",
            "3",
            "--retry-delay",
            "5",
            "-H",
            f"Cookie: accountToken={token}",
            "-H",
            f"User-Agent: {UA}",
            "-o",
            dest,
            dl_url,
        ]
    )


if __name__ == "__main__":
    main()
