#!/usr/bin/env bash
# ==============================================================================
# NAMICH Panel Updater (Step 5: Update Checker -> Step 6: Download & Update)
#
#   curl -fsSL https://panel.namichx.com/update.sh | sudo bash
#   curl -fsSL https://panel.namichx.com/update.sh | bash -s -- --check
#   curl -fsSL https://panel.namichx.com/update.sh | sudo bash -s -- --github OWNER/REPO
#
# Flow:
#   5. Checks latest version via /api/check-update (or GitHub Releases with --github)
#   6. Downloads ZIP (Range resume), verifies SHA-256 (and optional .sig),
#      backs up current installation to /var/lib/namich-rollback/<timestamp>,
#      extracts safely, installs new version, verifies health, or rolls back.
# ==============================================================================
set -euo pipefail

ORIGIN_URL="${NAMICH_ORIGIN_URL:-https://panel.namichx.com}"
GITHUB_REPO="${NAMICH_GITHUB_REPO:-}"
INSTALL_DIR="${INSTALL_DIR:-/usr/local/namich}"
DATA_DIR="${NAMICH_DATA_DIR:-/var/lib/namich}"
CONFIG_DIR="/etc/namich"
CFG_FILE="${CONFIG_DIR}/config.toml"
BACKUP_ROOT="/var/lib/namich-rollback"
RELEASE_PUBKEY="${NAMICH_RELEASE_PUBKEY:-}"
CHECK_ONLY=0
FORCE=0

log() { echo "[NAMICH-UPDATE] $*"; }
err() { echo "[NAMICH-UPDATE][ERROR] $*" >&2; }
die() { err "$*"; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) CHECK_ONLY=1; shift ;;
    --force) FORCE=1; shift ;;
    --origin|--github|--pubkey)
      [[ -n "${2:-}" ]] || die "$1 requires a value"
      case "$1" in
        --origin) ORIGIN_URL="${2%/}" ;;
        --github) GITHUB_REPO="$2" ;;
        --pubkey) RELEASE_PUBKEY="$2" ;;
      esac
      shift 2 ;;
    *) die "Unknown option: $1" ;;
  esac
done

case "$(uname -m)" in
  x86_64|amd64) ARCH="x86_64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) die "Unsupported CPU: $(uname -m)" ;;
esac

for tool in curl python3 sha256sum; do
  command -v "$tool" >/dev/null 2>&1 || die "Required tool not found: ${tool}"
done

# Detect currently installed version and whether this is a legacy v18 (Node.js) install
IS_V18=0
if [[ -f "${INSTALL_DIR}/server/index.js" && ! -x /usr/local/bin/namich ]]; then IS_V18=1; fi
CURRENT_VER=""
if [[ -x /usr/local/bin/namich ]]; then
  CURRENT_VER="$(/usr/local/bin/namich version 2>/dev/null | awk '{print $2}' || true)"
fi
if [[ -z "$CURRENT_VER" && -f "${INSTALL_DIR}/VERSION" ]]; then
  CURRENT_VER="$(tr -d '[:space:]' < "${INSTALL_DIR}/VERSION")"
fi
CURRENT_VER="${CURRENT_VER:-0.0.0}"

# ---------------------------------------------------------------- Step 5: Update Checker (Portal API or GitHub Releases)
if [[ -n "$GITHUB_REPO" ]]; then
  [[ "$GITHUB_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "Invalid --github repo (expected OWNER/REPO)"
  log "Checking latest GitHub Release from ${GITHUB_REPO} (current: ${CURRENT_VER})..."
  GH_JSON="$(curl -fsSL --proto '=https' --connect-timeout 15 --max-time 30 \
    -H "Accept: application/vnd.github+json" \
    -H "User-Agent: namich-panel-updater" \
    "https://api.github.com/repos/${GITHUB_REPO}/releases/latest")" \
    || die "Failed to reach GitHub Releases API for ${GITHUB_REPO}"

  GH_PARSED="$(python3 - "$GH_JSON" "$CURRENT_VER" "$ARCH" <<'PYEOF'
import json, re, sys
d = json.loads(sys.argv[1])
cur = sys.argv[2].lstrip('vV').strip()
arch = sys.argv[3].strip()
tag = (d.get('tag_name') or '').lstrip('vV').strip()
if not re.fullmatch(r'\d+\.\d+\.\d+(?:-[A-Za-z0-9]+(?:\.[A-Za-z0-9]+)*)?', tag):
    raise SystemExit(f'Invalid GitHub release tag: {tag}')
assets = d.get('assets') or []
bin_pat = re.compile(rf'^namich-v[A-Za-z0-9._-]+-linux-{re.escape(arch)}\.tar\.gz$')
zip_pat = re.compile(r'^namich-panel-v[A-Za-z0-9._-]+(?:-full)?\.zip$')
pkg_asset = next((a for a in assets if bin_pat.match(a.get('name') or '')), None)
if not pkg_asset:
    pkg_asset = next((a for a in assets if zip_pat.match(a.get('name') or '')), None)
if not pkg_asset:
    raise SystemExit(f'No namich-v*-linux-{arch}.tar.gz or namich-panel-v*.zip asset found in latest GitHub release')
fname = pkg_asset['name']
furl = pkg_asset.get('browser_download_url') or ''
if not furl.startswith('https://'):
    raise SystemExit('Invalid asset URL')
sha_asset = next((a for a in assets if a.get('name') in (fname + '.sha256', 'CHECKSUMS.sha256')), None)
sha_url = (sha_asset.get('browser_download_url') or '') if sha_asset else ''
sig_asset = next((a for a in assets if a.get('name') == fname + '.sig'), None)
sig_url = (sig_asset.get('browser_download_url') or '') if sig_asset else ''
channel = 'beta' if (d.get('prerelease') or '-' in tag) else 'stable'
upd = '1' if tag != cur else '0'
print('|'.join([upd, tag, channel, fname, furl, sha_url, sig_url]))
PYEOF
  )" || die "Failed to parse GitHub Release metadata"

  IFS='|' read -r UPDATE_AVAIL LATEST_VER CHANNEL FILE_NAME FILE_URL SHA_URL SIG_URL <<< "$GH_PARSED"
  [[ -n "$SHA_URL" ]] || die "GitHub Release is missing ${FILE_NAME}.sha256 or CHECKSUMS.sha256"
  SHA_BODY="$(curl -fsSL --proto '=https' --connect-timeout 15 --max-time 30 "$SHA_URL")" \
    || die "Failed to download checksum from ${SHA_URL}"
  EXPECTED_SHA="$(python3 - "$SHA_BODY" "$FILE_NAME" <<'PYEOF'
import re, sys
body, target = sys.argv[1], sys.argv[2]
for line in body.splitlines():
    m = re.match(r'^\s*([0-9a-fA-F]{64})(?:\s+\*?(.+))?\s*$', line)
    if not m:
        continue
    name = (m.group(2) or '').strip()
    if name == '' or name.endswith('/' + target) or name == target:
        print(m.group(1).lower())
        sys.exit(0)
raise SystemExit(f'SHA-256 entry for {target} not found')
PYEOF
  )" || die "Invalid SHA-256 file in GitHub Release"
else
  log "Checking latest version from ${ORIGIN_URL}/api/check-update (current: ${CURRENT_VER}, arch: ${ARCH})..."
  API_JSON="$(curl -fsSL --proto '=https' --connect-timeout 15 --max-time 30 --get \
    --data-urlencode "current=${CURRENT_VER}" \
    --data-urlencode "arch=${ARCH}" \
    --data-urlencode "kind=auto" \
    "${ORIGIN_URL}/api/check-update")" \
    || die "Failed to reach ${ORIGIN_URL}/api/check-update"

  PARSED="$(python3 - "$API_JSON" <<'PYEOF'
import json, re, sys
d = json.loads(sys.argv[1])
if not d.get('ok'):
    raise SystemExit(d.get('error') or 'API error')
pkg = d.get('package') or {}
file_name = pkg.get('file') or ''
url = pkg.get('url') or ''
sha = (pkg.get('sha256') or '').lower()
sig_url = pkg.get('sigUrl') or ''
if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', file_name):
    raise SystemExit('Invalid package filename from API')
if not url.startswith('https://') or not re.fullmatch(r'[0-9a-f]{64}', sha):
    raise SystemExit('Invalid package URL or SHA-256 from API')
upd = '1' if d.get('updateAvailable') else '0'
print('|'.join([upd, d.get('latestVersion', ''), d.get('channel', ''), file_name, url, sha, sig_url]))
PYEOF
  )" || die "Invalid response from update checker API"

  IFS='|' read -r UPDATE_AVAIL LATEST_VER CHANNEL FILE_NAME FILE_URL EXPECTED_SHA SIG_URL <<< "$PARSED"
fi

log "Installed: ${CURRENT_VER} | Latest: ${LATEST_VER} (${CHANNEL}) | Package: ${FILE_NAME}"

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  if [[ "$UPDATE_AVAIL" -eq 1 ]]; then
    log "Update available: ${CURRENT_VER} -> ${LATEST_VER}"
  else
    log "Already up to date (${CURRENT_VER})"
  fi
  exit 0
fi

if [[ "$UPDATE_AVAIL" -eq 0 && "$FORCE" -eq 0 ]]; then
  log "Already on the latest version (${CURRENT_VER}). Use --force to reinstall."
  exit 0
fi

[[ $EUID -eq 0 ]] || die "Run as root to install updates: curl -fsSL ${ORIGIN_URL}/update.sh | sudo bash"
[[ -d /run/systemd/system ]] || die "systemd is required"
for dir in "$INSTALL_DIR" "$DATA_DIR"; do
  [[ "$dir" =~ ^(/[A-Za-z0-9_-][A-Za-z0-9._-]*){2,}$ ]] || die "Unsupported folder: ${dir}"
done

config_value() {
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\{0,1\}\([^\"#]*\)\"\{0,1\}.*/\1/p" "$CFG_FILE" 2>/dev/null | tail -n1 | tr -d '[:space:]' || true
}

STAGING_DIR=""
STATE_BACKUP=""
ROLLBACK_ARMED=0

set_aside() {
  local path="$1" bucket="$2"
  [[ -e "$path" || -L "$path" ]] || return 0
  mkdir -p "${STATE_BACKUP}/${bucket}"
  mv "$path" "${STATE_BACKUP}/${bucket}/"
}

rollback() {
  ROLLBACK_ARMED=0
  err "Update failed; restoring backup from ${STATE_BACKUP}..."
  systemctl stop namich-panel namich-privd 2>/dev/null || true
  if [[ -f "${STATE_BACKUP}/complete" ]]; then
    local f
    for f in namich namichd namich-privd namichctl; do set_aside "/usr/local/bin/$f" failed/bin; done
    cp -a "${STATE_BACKUP}/bin/." /usr/local/bin/ 2>/dev/null || true
    if [[ -d "${STATE_BACKUP}/app" ]]; then
      set_aside "$INSTALL_DIR" failed
      cp -a "${STATE_BACKUP}/app" "$INSTALL_DIR"
    fi
    for f in namich.db namichx.db; do
      if [[ -f "${STATE_BACKUP}/data/$f" ]]; then
        set_aside "${DATA_DIR}/$f" failed/data
        set_aside "${DATA_DIR}/$f-wal" failed/data
        set_aside "${DATA_DIR}/$f-shm" failed/data
      fi
    done
    cp -a "${STATE_BACKUP}/data/." "$DATA_DIR/" 2>/dev/null || true
    cp -a "${STATE_BACKUP}/units/." /etc/systemd/system/ 2>/dev/null || true
    cp -a "${STATE_BACKUP}/libexec/." /usr/local/libexec/ 2>/dev/null || true
  fi
  systemctl daemon-reload || true
  systemctl restart namich-privd namich-panel 2>/dev/null || true
}

cleanup() {
  local rc=$?
  set +e
  if [[ "$rc" -ne 0 && "$ROLLBACK_ARMED" -eq 1 ]]; then rollback; fi
  if [[ "$STAGING_DIR" == /var/tmp/namich-update.?* ]]; then rm -rf -- "${STAGING_DIR:?}"; fi
  exit "$rc"
}
trap cleanup EXIT

# ---------------------------------------------------------------- Step 6: Download ZIP, Verify, Backup & Install
STAGING_DIR="$(mktemp -d /var/tmp/namich-update.XXXXXX)"
chmod 0700 "$STAGING_DIR"
ARCHIVE="${STAGING_DIR}/${FILE_NAME}"
EXT="${STAGING_DIR}/ext"
mkdir -p "$EXT/bin"

log "Downloading ${FILE_NAME}..."
curl -fSL --proto '=https' -C - --retry 3 --connect-timeout 15 --max-time 900 -o "$ARCHIVE" "$FILE_URL" \
  || die "Download failed: ${FILE_URL}"

ACTUAL_SHA="$(sha256sum "$ARCHIVE" | awk '{print $1}')"
[[ "${ACTUAL_SHA,,}" == "${EXPECTED_SHA,,}" ]] || die "SHA-256 mismatch: expected ${EXPECTED_SHA}, got ${ACTUAL_SHA}"
log "SHA-256 verified (${ACTUAL_SHA})"

if [[ "$ARCHIVE" == *.zip ]]; then
  SRC="${STAGING_DIR}/src"
  mkdir -p "$SRC"
  python3 - "$ARCHIVE" "$SRC" <<'PYEOF'
import os, sys, zipfile
zpath, dest = sys.argv[1], os.path.realpath(sys.argv[2])
with zipfile.ZipFile(zpath) as zf:
    for info in zf.infolist():
        name = info.filename
        if '..' in name.split('/') or name.startswith('/') or '\\' in name or '\x00' in name:
            raise SystemExit(f'Blocked unsafe zip entry: {name}')
        if (info.external_attr >> 16) & 0o170000 == 0o120000:
            raise SystemExit(f'Blocked symlink zip entry: {name}')
        target = os.path.realpath(os.path.join(dest, name))
        if not (target == dest or target.startswith(dest + os.sep)):
            raise SystemExit(f'Zip path traversal blocked: {name}')
    zf.extractall(dest)
PYEOF
  [[ -f "$SRC/dist/index.html" ]] || die "ZIP missing dist/index.html"
  if [[ -f "$SRC/prebuilt/linux-${ARCH}/namich" ]]; then
    cp "$SRC/prebuilt/linux-${ARCH}/namich" "$EXT/bin/namich"
  elif [[ -f "$SRC/bin/namich" ]]; then
    cp "$SRC/bin/namich" "$EXT/bin/namich"
  elif [[ -f "$SRC/Cargo.toml" ]] && command -v cargo >/dev/null 2>&1; then
    log "No prebuilt binary for ${ARCH}; building from source..."
    (cd "$SRC" && cargo build --release --locked --bin namich)
    cp "$SRC/target/release/namich" "$EXT/bin/namich"
  else
    die "No usable binary for ${ARCH} in ZIP and cargo is not installed"
  fi
  cp -a "$SRC/dist" "$EXT/"
  [[ -d "$SRC/deploy" ]] && cp -a "$SRC/deploy" "$EXT/"
  [[ -d "$SRC/scripts" ]] && cp -a "$SRC/scripts" "$EXT/"
else
  tar -xzf "$ARCHIVE" --no-same-owner --no-same-permissions -C "$EXT"
fi

[[ -f "$EXT/bin/namich" && -f "$EXT/dist/index.html" ]] || die "Incomplete release package"
chmod 0755 "$EXT/bin/namich"

# Legacy v18 (Node.js) or unconfigured server: hand off to install.sh so config.toml, SSL,
# service user, port migration, full v18 backup/rollback and sudoers cleanup run cleanly.
if [[ "$IS_V18" -eq 1 || ( ! -x /usr/local/bin/namich && ! -f "$CFG_FILE" ) ]]; then
  log "Legacy v18 or unconfigured panel detected — migrating via install.sh --upgrade-from-v18..."
  MIGRATE_SH="${STAGING_DIR}/install.sh"
  if curl -fsSL --proto '=https' --retry 3 --connect-timeout 15 --max-time 60 -o "$MIGRATE_SH" "${ORIGIN_URL}/install.sh" 2>/dev/null \
     && [[ "$(head -c 2 "$MIGRATE_SH" 2>/dev/null || true)" == "#!" ]]; then
    :
  elif [[ -f "${STAGING_DIR}/src/scripts/install.sh" ]]; then
    cp "${STAGING_DIR}/src/scripts/install.sh" "$MIGRATE_SH"
  elif [[ -f "${EXT}/scripts/install.sh" ]]; then
    cp "${EXT}/scripts/install.sh" "$MIGRATE_SH"
  else
    rm -f "$MIGRATE_SH"
  fi
  [[ -f "$MIGRATE_SH" ]] || die "Could not obtain install.sh to migrate legacy v18 installation"
  if [[ -n "$SIG_URL" ]]; then
    curl -fsSL --proto '=https' "$SIG_URL" -o "${ARCHIVE}.sig" 2>/dev/null || rm -f "${ARCHIVE}.sig"
  fi
  INSTALL_ARGS=(--file "$ARCHIVE" --sha256 "$EXPECTED_SHA" --upgrade-from-v18)
  [[ -n "$RELEASE_PUBKEY" ]] && INSTALL_ARGS+=(--pubkey "$RELEASE_PUBKEY")
  NAMICH_ORIGIN_URL="$ORIGIN_URL" bash "$MIGRATE_SH" "${INSTALL_ARGS[@]}"
  exit 0
fi

NEW_VERSION="$("$EXT/bin/namich" version | awk '{print $2}')" || die "Extracted binary failed to execute"
[[ -n "$NEW_VERSION" ]] || die "New binary did not report a version"

[[ -n "$RELEASE_PUBKEY" ]] || RELEASE_PUBKEY="$(config_value release_signing_pubkey_hex)"
if [[ -n "$RELEASE_PUBKEY" ]]; then
  [[ -n "$SIG_URL" ]] || die "Release signing key is configured but this release has no signature"
  SIG_VAL="$(curl -fsSL --proto '=https' "$SIG_URL" | tr -d '\r\n')" || die "Failed to fetch release signature"
  "$EXT/bin/namich" verify-release "$RELEASE_PUBKEY" "$ARCHIVE" "$SIG_VAL"
  log "Release signature verified"
fi

STATE_BACKUP="${BACKUP_ROOT}/$(date -u +%Y%m%d%H%M%S)"
log "Backing up current installation to ${STATE_BACKUP}..."
mkdir -p "$STATE_BACKUP"/{bin,data,units,libexec}
systemctl stop namich-panel namich-privd 2>/dev/null || true
ROLLBACK_ARMED=1

for f in namich namichd namich-privd namichctl; do
  [[ -e "/usr/local/bin/$f" || -L "/usr/local/bin/$f" ]] && cp -a "/usr/local/bin/$f" "$STATE_BACKUP/bin/"
done
if [[ -f /usr/local/bin/namich ]]; then
  cp -a /usr/local/bin/namich "$STATE_BACKUP/namich"
  echo "$CURRENT_VER" > "$STATE_BACKUP/version.txt"
fi
[[ -d "$INSTALL_DIR" ]] && cp -a "$INSTALL_DIR" "$STATE_BACKUP/app"
if [[ -d "$DATA_DIR" ]]; then
  find "$DATA_DIR" -maxdepth 1 -type f \( -name '*.db*' -o -name '.panel_secret' -o -name '.vault.key' \) -exec cp -a -t "$STATE_BACKUP/data" {} + 2>/dev/null || true
fi
cp -a /etc/systemd/system/namich-*.service "$STATE_BACKUP/units/" 2>/dev/null || true
cp -a /usr/local/libexec/namich-* "$STATE_BACKUP/libexec/" 2>/dev/null || true
touch "$STATE_BACKUP/complete"

for d in dist scripts deploy server node_modules namich-rs; do set_aside "${INSTALL_DIR}/$d" replaced; done
install -m 0755 "$EXT/bin/namich" /usr/local/bin/.namich.new
mv -f /usr/local/bin/.namich.new /usr/local/bin/namich
for l in namichd namich-privd namichctl; do ln -sfn /usr/local/bin/namich "/usr/local/bin/$l"; done

mkdir -p "$INSTALL_DIR"
cp -a "$EXT/dist" "$INSTALL_DIR/"
[[ -d "$EXT/scripts" ]] && cp -a "$EXT/scripts" "$INSTALL_DIR/"
[[ -d "$EXT/deploy" ]] && cp -a "$EXT/deploy" "$INSTALL_DIR/"
chown -R root:root "$INSTALL_DIR"
chmod -R u=rwX,go=rX "$INSTALL_DIR"

if [[ -f "$EXT/scripts/namich-priv-helper.sh" ]]; then
  mkdir -p /usr/local/libexec
  install -m 0750 -o root -g root "$EXT/scripts/namich-priv-helper.sh" /usr/local/libexec/namich-priv-helper
fi

if [[ -f "$CFG_FILE" ]]; then
  /usr/local/bin/namich check-config --config "$CFG_FILE" >/dev/null
  if [[ -d "$EXT/deploy" ]]; then
    for unit in namich-panel.service namich-privd.service; do
      if [[ -f "$EXT/deploy/$unit" ]]; then
        sed -e "s|@INSTALL_DIR@|${INSTALL_DIR}|g" -e "s|@DATA_DIR@|${DATA_DIR}|g" \
            -e "s|@CONFIG_FILE@|${CFG_FILE}|g" -e "s|@SERVICE_USER@|namich|g" \
            "$EXT/deploy/$unit" > "/etc/systemd/system/$unit"
        chmod 0644 "/etc/systemd/system/$unit"
      fi
    done
  fi
fi

PANEL_PORT="$(config_value port)"
PANEL_PORT="${PANEL_PORT:-2222}"
systemctl daemon-reload
systemctl restart namich-privd namich-panel

GOOD=0
for _ in $(seq 1 60); do
  ANS="$(curl -fsS -m 5 "http://127.0.0.1:${PANEL_PORT}/api/health" 2>/dev/null || true)"
  if [[ "$ANS" == *"\"version\":\"${NEW_VERSION}\""* ]]; then GOOD=$((GOOD + 1)); else GOOD=0; fi
  [[ "$GOOD" -ge 3 ]] && break
  sleep 1
done
if [[ "$GOOD" -lt 3 ]]; then
  journalctl -u namich-panel -u namich-privd -n 30 --no-pager >&2 || true
  die "Panel did not report healthy version ${NEW_VERSION} on port ${PANEL_PORT}"
fi

ROLLBACK_ARMED=0
log "Updated successfully: ${CURRENT_VER} -> ${NEW_VERSION}"
log "Backup saved at: ${STATE_BACKUP} (rollback: sudo namich rollback)"
