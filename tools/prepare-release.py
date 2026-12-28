#!/usr/bin/env python3
"""
Prepare & validate a NAMICH Panel release for GitHub Releases and panel.namichx.com (/admin).

Usage:
  python tools/prepare-release.py path/to/namich-panel-v21.0.1-full.zip
  python tools/prepare-release.py path/to/namich-panel-v21.0.1-full.zip \
      --linux-x86_64 path/to/namich-v21.0.1-linux-x86_64.tar.gz \
      --origin https://panel.namichx.com \
      --note-th "ปรับปรุงระบบอัปเดต" \
      --note-en "Improved updater"
"""
from __future__ import annotations

import argparse
import datetime
import hashlib
import json
import pathlib
import re
import sys
import tarfile
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
ZIP_RE = re.compile(r"^namich-panel-v(\d+\.\d+\.\d+(?:-[A-Za-z0-9]+(?:\.[A-Za-z0-9]+)*)?)(?:-full)?\.zip$")
TAR_RE = re.compile(r"^namich-v(\d+\.\d+\.\d+(?:-[A-Za-z0-9]+(?:\.[A-Za-z0-9]+)*)?)-linux-(x86_64|arm64)\.tar\.gz$")


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def safe_entry(name: str) -> bool:
    return bool(name) and "\x00" not in name and "\\" not in name and not name.startswith("/") and ".." not in name.split("/")


def validate_zip(path: pathlib.Path) -> tuple[str, int]:
    m = ZIP_RE.match(path.name)
    if not m:
        raise SystemExit(f"Invalid ZIP filename: {path.name} (expected namich-panel-v<ver>-full.zip)")
    version = m.group(1)
    with zipfile.ZipFile(path, "r") as zf:
        bad = zf.testzip()
        if bad is not None:
            raise SystemExit(f"Corrupt ZIP entry: {bad}")
        has_dist = False
        has_runtime = False
        for info in zf.infolist():
            if not safe_entry(info.filename):
                raise SystemExit(f"Unsafe path in ZIP: {info.filename}")
            if ((info.external_attr >> 16) & 0o170000) == 0o120000:
                raise SystemExit(f"Symlink blocked in ZIP: {info.filename}")
            norm = info.filename.lstrip("./")
            if norm == "dist/index.html":
                has_dist = True
            if norm in ("Cargo.toml", "bin/namich", "server/index.js") or norm.startswith("prebuilt/"):
                has_runtime = True
        if not has_dist:
            raise SystemExit("ZIP missing dist/index.html")
        if not has_runtime:
            raise SystemExit("ZIP missing runtime (Cargo.toml / bin/namich / prebuilt)")
        if "VERSION" in zf.namelist():
            inside = zf.read("VERSION").decode("utf-8", errors="replace").strip().lstrip("vV")
            if inside and inside != version:
                raise SystemExit(f"VERSION mismatch: filename={version}, inside ZIP={inside}")
        return version, len(zf.infolist())


def validate_tarball(path: pathlib.Path, expected_version: str) -> tuple[str, int]:
    m = TAR_RE.match(path.name)
    if not m:
        raise SystemExit(f"Invalid tarball filename: {path.name}")
    version, arch = m.group(1), m.group(2)
    if version != expected_version:
        raise SystemExit(f"Tarball version {version} does not match ZIP version {expected_version}")
    need = {"bin/namich", "dist/index.html", "deploy/namich-panel.service"}
    bin_bytes = 0
    with tarfile.open(path, "r:gz") as tf:
        for member in tf.getmembers():
            if member.issym() or member.islnk() or member.isdev():
                raise SystemExit(f"Blocked link/device in tarball: {member.name}")
            if not safe_entry(member.name):
                raise SystemExit(f"Unsafe path in tarball: {member.name}")
            norm = member.name.lstrip("./")
            need.discard(norm)
            if norm == "bin/namich":
                bin_bytes = member.size
    if need:
        raise SystemExit(f"Tarball missing required entries: {', '.join(sorted(need))}")
    return f"linux-{arch}", bin_bytes


def main() -> None:
    ap = argparse.ArgumentParser(description="Validate NAMICH Panel ZIP and generate checksums + release.json")
    ap.add_argument("zip_file", type=pathlib.Path, help="Path to namich-panel-v<ver>-full.zip")
    ap.add_argument("--linux-x86_64", type=pathlib.Path, default=None, help="Optional linux-x86_64 .tar.gz")
    ap.add_argument("--linux-arm64", type=pathlib.Path, default=None, help="Optional linux-arm64 .tar.gz")
    ap.add_argument("--origin", default="https://panel.namichx.com", help="Download portal base URL")
    ap.add_argument("--github", default="", help="Optional GitHub OWNER/REPO (generates GitHub Release URLs instead of --origin)")
    ap.add_argument("--note-th", action="append", default=[], help="Thai changelog bullet (repeatable)")
    ap.add_argument("--note-en", action="append", default=[], help="English changelog bullet (repeatable)")
    ap.add_argument("--out-dir", type=pathlib.Path, default=ROOT, help="Output folder for release.json & CHECKSUMS.sha256")
    args = ap.parse_args()

    zip_path: pathlib.Path = args.zip_file.resolve()
    if not zip_path.is_file():
        raise SystemExit(f"File not found: {zip_path}")

    version, count = validate_zip(zip_path)
    zip_sha = sha256_file(zip_path)
    zip_size = zip_path.stat().st_size
    (zip_path.parent / f"{zip_path.name}.sha256").write_text(f"{zip_sha}  {zip_path.name}\n", encoding="utf-8", newline="\n")
    print(f"[OK] Validated ZIP: {zip_path.name} (version={version}, entries={count}, sha256={zip_sha[:16]}...)")

    def make_url(filename: str) -> str:
        if args.github:
            return f"https://github.com/{args.github}/releases/download/v{version}/{filename}"
        return f"{args.origin.rstrip('/')}/download/{filename}"

    major = version.split(".")[0]
    built_at = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    checksum_lines = [f"{zip_sha}  {zip_path.name}"]

    manifest: dict = {
        "schema": 2,
        "product": "namich-panel",
        "version": version,
        "currentVersion": version,
        "displayVersion": major,
        "channel": "beta" if "-" in version else "stable",
        "builtAt": built_at,
        "changelog": args.note_en,
        "changelogTh": args.note_th,
        "fullSource": {
            "file": zip_path.name,
            "url": make_url(zip_path.name),
            "sha256": zip_sha,
            "sizeBytes": zip_size,
        },
        "artifacts": {},
        "downloads": [
            {
                "id": "full",
                "kind": "full",
                "badge": f"V{major} FULL ZIP",
                "label": f"NAMICH Panel {major} — Full ZIP Package",
                "file": zip_path.name,
                "summaryTh": "ชุดติดตั้งและอัปเดต ZIP ครบชุด มีไบนารี ซอร์สโค้ด หน้าเว็บ และสคริปต์",
                "summaryEn": "Complete install & update ZIP bundle with binary, source, web UI and scripts.",
            }
        ],
    }

    for tar_opt in (args.linux_x86_64, args.linux_arm64):
        if not tar_opt:
            continue
        tp = tar_opt.resolve()
        kind, bin_bytes = validate_tarball(tp, version)
        t_sha = sha256_file(tp)
        t_size = tp.stat().st_size
        sig_path = tp.parent / f"{tp.name}.sig"
        sig_hex = sig_path.read_text(encoding="utf-8").strip() if sig_path.is_file() else ""
        (tp.parent / f"{tp.name}.sha256").write_text(f"{t_sha}  {tp.name}\n", encoding="utf-8", newline="\n")
        checksum_lines.append(f"{t_sha}  {tp.name}")
        cpu = kind.removeprefix("linux-")
        manifest["artifacts"][kind] = {
            "file": tp.name,
            "url": make_url(tp.name),
            "sha256": t_sha,
            "sigHex": sig_hex,
            "sizeBytes": t_size,
            "binaryBytes": bin_bytes,
        }
        manifest["downloads"].append(
            {
                "id": kind,
                "kind": "binary",
                "badge": f"LINUX {cpu.upper()}",
                "label": f"NAMICH Panel {major} — Linux {cpu}",
                "file": tp.name,
                "summaryTh": f"ไบนารีสำเร็จรูปสำหรับ Linux {cpu} ใช้กับ install.sh และ namich update",
                "summaryEn": f"Prebuilt Linux {cpu} binary for install.sh and namich update.",
            }
        )
        print(f"[OK] Validated Tarball: {tp.name} (binary={bin_bytes} B, sha256={t_sha[:16]}...)")

    # Include scripts checksums from github-update/scripts/
    scripts_dir = args.out_dir / "scripts"
    if scripts_dir.is_dir():
        for sp in sorted(scripts_dir.iterdir()):
            if sp.is_file():
                checksum_lines.append(f"{sha256_file(sp)}  scripts/{sp.name}")

    args.out_dir.mkdir(parents=True, exist_ok=True)
    out_manifest = args.out_dir / "release.json"
    out_sums = args.out_dir / "CHECKSUMS.sha256"
    out_manifest.write_text(json.dumps(manifest, indent=2, ensure_ascii=False) + "\n", encoding="utf-8", newline="\n")
    out_sums.write_text("\n".join(checksum_lines) + "\n", encoding="utf-8", newline="\n")
    print(f"[OK] Wrote {out_manifest}")
    print(f"[OK] Wrote {out_sums}")


if __name__ == "__main__":
    main()
