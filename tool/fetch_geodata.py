"""Packs the built-in Geo databases into assets/data/ for builds that run `flutter build`
directly (setup.dart does this through tool/geodata.dart). Same sources, codecs and
geo-manifest.json as tool/geodata.dart: xz -6 with a CRC64 check, BundleMRS.7z shipped raw.
Plain Python, so it runs before any Dart build hook (`dart run` would build the native core).
"""
import hashlib
import json
import lzma
import os
import sys
import time
import urllib.request

BASE = "https://github.com/MetaCubeX/meta-rules-dat/releases/download/latest/"
# Only what concord reads (crates/rules/src/geo GeoFile::ALL); GEOIP rules use the MMDB, and
# GeoIP.dat and BundleMRS.7z are never opened by this core.
SOURCES = [
    ("GeoIP.metadb", "geoip.metadb"),
    ("ASN.mmdb", "GeoLite2-ASN.mmdb"),
    ("GeoSite.dat", "geosite.dat"),
]
UNPACKED = set()
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DATA = os.path.join(ROOT, "assets", "data")


def fetch(url):
    for attempt in range(4):
        try:
            with urllib.request.urlopen(url, timeout=120) as r:
                return r.read()
        except Exception as error:  # noqa: BLE001 - retried, then raised
            if attempt == 3:
                raise
            print(f"retry {url}: {error}", file=sys.stderr)
            time.sleep(5 * (attempt + 1))
    raise AssertionError


def main():
    os.makedirs(DATA, exist_ok=True)
    resources = []
    for name, remote in SOURCES:
        raw = fetch(BASE + remote)
        if len(raw) < 1024:
            raise SystemExit(f"{name}: only {len(raw)} bytes")
        digest = hashlib.sha256(raw).hexdigest()
        for stale in (name, f"{name}.xz", f"{name}.zlib"):
            # (kept per name; the dropped ones are removed below)
            path = os.path.join(DATA, stale)
            if os.path.exists(path):
                os.remove(path)
        if name in UNPACKED:
            asset, codec, body = name, "none", raw
        else:
            asset, codec = f"{name}.xz", "xz"
            body = lzma.compress(raw, format=lzma.FORMAT_XZ, check=lzma.CHECK_CRC64, preset=6)
            assert lzma.decompress(body) == raw
        with open(os.path.join(DATA, asset), "wb") as f:
            f.write(body)
        resources.append({"name": name, "asset": asset, "codec": codec, "size": len(raw), "sha256": digest})
        print(f"{name}: {len(raw)} bytes -> {asset} ({len(body)} bytes)")
    for dropped in ("GeoIP.dat", "GeoIP.dat.xz", "GeoIP.dat.zlib", "BundleMRS.7z"):
        path = os.path.join(DATA, dropped)
        if os.path.exists(path):
            os.remove(path)
    with open(os.path.join(DATA, "geo-manifest.json"), "w", encoding="utf-8") as f:
        json.dump({"version": 1, "resources": resources}, f, indent=2)


if __name__ == "__main__":
    main()
