#!/usr/bin/env bash
# ==============================================================================
# NAMICH Panel installer and upgrader.
#
#   curl -fsSL https://panel.namichx.com/install.sh | sudo bash
#   sudo bash install.sh --file ./namich-panel-full.zip     install a file you already have
#   sudo bash install.sh --from-source                      compile on this server
#
# There is no version number in this script: it installs what release.json announces.
# Nothing of an old installation is deleted: replaced files are moved into the backup folder.
# Options: --file F  --sha256 HASH  --pubkey KEY  --port N  --from-source  --upgrade-from-v18
# ==============================================================================
set -euo pipefail

INSTALL_DIR="${INSTALL_DIR:-/usr/local/namich}"
DATA_DIR="${NAMICH_DATA_DIR:-/var/lib/namich}"
CONFIG_DIR="/etc/namich"
CFG_FILE="${CONFIG_DIR}/config.toml"
SERVICE_USER="namich"
ORIGIN_URL="${NAMICH_ORIGIN_URL:-https://panel.namichx.com}"
BACKUP_ROOT="/var/lib/namich-rollback"
LOCAL_FILE=""
FROM_SOURCE=0
FROM_V18=0
PANEL_PORT="${PANEL_PORT:-}"
RELEASE_PUBKEY="${NAMICH_RELEASE_PUBKEY:-}"
EXPECTED_SHA256="${NAMICH_EXPECTED_SHA256:-}"

log() { echo "[NAMICH] $*"; }
err() { echo "[NAMICH][ERROR] $*" >&2; }
die() { err "$*"; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --file|--port|--pubkey|--sha256)
      [[ -n "${2:-}" ]] || die "$1 needs a value"
      case "$1" in
        --file) LOCAL_FILE="$2" ;;
        --port) PANEL_PORT="$2" ;;
        --pubkey) RELEASE_PUBKEY="$2" ;;
        --sha256) EXPECTED_SHA256="$2" ;;
      esac
      shift 2 ;;
    --from-source) FROM_SOURCE=1; shift ;;
    --upgrade-from-v18) FROM_V18=1; shift ;;
    *) die "Unknown option: $1" ;;
  esac
done

[[ $EUID -eq 0 ]] || die "Run as root: curl -fsSL ${ORIGIN_URL}/install.sh | sudo bash"
[[ -d /run/systemd/system ]] || die "systemd is required"
[[ -z "$LOCAL_FILE" || -f "$LOCAL_FILE" ]] || die "File not found: ${LOCAL_FILE}"
[[ -z "$PANEL_PORT" || "$PANEL_PORT" =~ ^[0-9]{1,5}$ ]] || die "Invalid port: ${PANEL_PORT}"
# At least two levels deep, plain characters only: never /, /usr or a path with spaces or "..".
for dir in "$INSTALL_DIR" "$DATA_DIR"; do
  [[ "$dir" =~ ^(/[A-Za-z0-9_-][A-Za-z0-9._-]*){2,}$ ]] || die "Unsupported folder: ${dir}"
done

case "$(uname -m)" in
  x86_64|amd64) ARCH="x86_64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) die "Unsupported CPU: $(uname -m)" ;;
esac

# Detect NAMICH Panel 18 or older (Node.js) and proceed smoothly with full backup & rollback.
# (--upgrade-from-v18 is still accepted for backward compatibility with existing commands.)
IS_V18=0
if [[ -f "${INSTALL_DIR}/server/index.js" && ! -x /usr/local/bin/namich ]]; then IS_V18=1; fi
if [[ "$IS_V18" -eq 1 ]]; then
  if [[ "$FROM_V18" -eq 0 ]]; then
    log "Detected NAMICH Panel 18 or older (Node.js) — proceeding with automatic backup & upgrade."
  else
    log "Detected NAMICH Panel 18 or older (Node.js) — upgrading (--upgrade-from-v18)."
  fi
  cat >&2 <<'TXT'
[NAMICH][WARN] Upgrading from NAMICH Panel 18 or older (Node.js):
  - Database, accounts, domains and passwords are kept.
  - On first start, nginx, BIND, Postfix/Dovecot, Pure-FTPd and cron configs are regenerated from panel data
    (original main files are saved as *.namich-bak).
  - Mailboxes/FTP accounts from very old versions may need a password reset (check panel logs).
  - Full backup is saved in /var/lib/namich-rollback/<timestamp> with automatic rollback on failure.
TXT
fi

STAGING_DIR=""
STATE_BACKUP=""
ROLLBACK_ARMED=0

# Moves a path into the backup folder under the given name. Used instead of deleting.
set_aside() {
  local path="$1" bucket="$2"
  if [[ ! -e "$path" && ! -L "$path" ]]; then return 0; fi
  mkdir -p "${STATE_BACKUP}/${bucket}"
  mv "$path" "${STATE_BACKUP}/${bucket}/"
}

rollback() {
  ROLLBACK_ARMED=0
  err "Installation failed; restoring the previous version from ${STATE_BACKUP}..."
  systemctl stop namich-panel namich-privd 2>/dev/null || true
  if [[ -f "${STATE_BACKUP}/complete" ]]; then
    local f
    for f in namich namichd namich-privd namichctl; do set_aside "/usr/local/bin/$f" failed/bin; done
    cp -a "${STATE_BACKUP}/bin/." /usr/local/bin/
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
    cp -a "${STATE_BACKUP}/data/." "$DATA_DIR/"
    cp -a "${STATE_BACKUP}/units/." /etc/systemd/system/
    cp -a "${STATE_BACKUP}/libexec/." /usr/local/libexec/
    if [[ -f "${STATE_BACKUP}/panel.env" ]]; then cp -a "${STATE_BACKUP}/panel.env" "${CONFIG_DIR}/panel.env"; fi
    if [[ -f "${STATE_BACKUP}/sudoers-namich-helper" ]]; then cp -a "${STATE_BACKUP}/sudoers-namich-helper" /etc/sudoers.d/namich-helper; fi
    if [[ -f "${STATE_BACKUP}/had-no-config-toml" ]]; then set_aside "$CFG_FILE" failed; fi
  fi
  systemctl daemon-reload || true
  systemctl restart namich-privd namich-panel 2>/dev/null || true
}

cleanup() {
  local rc=$?
  set +e
  if [[ "$rc" -ne 0 && "$ROLLBACK_ARMED" -eq 1 ]]; then rollback; fi
  # Only ever the folder mktemp created below.
  if [[ "$STAGING_DIR" == /var/tmp/namich-install.?* ]]; then rm -rf -- "${STAGING_DIR:?}"; fi
  exit "$rc"
}
trap cleanup EXIT

pkg_install() {
  if command -v apt-get >/dev/null 2>&1; then
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 update -y
    DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=300 install -y "$@"
  elif command -v dnf >/dev/null 2>&1; then dnf install -y "$@"
  elif command -v yum >/dev/null 2>&1; then yum install -y "$@"
  else die "Unsupported package manager (needs apt, dnf or yum)"; fi
}

install_build_deps() {
  log "Installing the compiler (this and the build take several minutes)..."
  if command -v apt-get >/dev/null 2>&1; then pkg_install build-essential cmake pkg-config perl
  else pkg_install gcc gcc-c++ make cmake pkgconfig perl; fi
  if ! command -v cargo >/dev/null 2>&1; then
    curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal
  fi
  export PATH="${HOME:-/root}/.cargo/bin:/root/.cargo/bin:$PATH"
}

fetch() { curl -fSL --proto '=https' --retry 3 --connect-timeout 15 --max-time 900 -o "$2" "$1"; }

safe_extract_zip() {
  python3 - "$1" "$2" <<'PYEOF'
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
}

# Prints "<version>|<file>|<url>|<sha256>|<signature>" for this CPU, or for the full bundle.
read_manifest() {
  python3 - "$1" "$2" <<'PYEOF'
import json, re, sys
m = json.load(open(sys.argv[1], encoding='utf-8'))
want = sys.argv[2]
a = m.get('fullSource') if want == 'full' else (m.get('artifacts') or {}).get('linux-' + want)
if not a or not re.fullmatch(r'[0-9a-fA-F]{64}', a.get('sha256') or '') or not str(a.get('url', '')).startswith('https://'):
    sys.exit(3)
if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', a['file']):
    sys.exit(4)
print('|'.join([m['version'], a['file'], a['url'], a['sha256'], a.get('sigHex') or '']))
PYEOF
}

# Reads a simple `key = value` from config.toml.
config_value() {
  sed -n "s/^[[:space:]]*$1[[:space:]]*=[[:space:]]*\"\{0,1\}\([^\"#]*\)\"\{0,1\}.*/\1/p" "$CFG_FILE" 2>/dev/null | tail -n1 | tr -d '[:space:]' || true
}

# True when the running panel reports exactly this version.
is_healthy() {
  local answer
  answer="$(curl -fsS -m 5 "http://127.0.0.1:${PANEL_PORT}/api/health" 2>/dev/null)" || return 1
  [[ "$answer" == *"\"version\":\"$1\""* ]]
}

log "Preparing (${ARCH})..."
missing=0
for tool in curl tar unzip python3 openssl setfacl; do command -v "$tool" >/dev/null 2>&1 || missing=1; done
[[ "$missing" -eq 0 ]] || pkg_install acl curl ca-certificates tar unzip python3 openssl

STAGING_DIR="$(mktemp -d /var/tmp/namich-install.XXXXXX)"
chmod 0700 "$STAGING_DIR"
EXT="${STAGING_DIR}/ext"
mkdir -p "$EXT"
SIGNATURE=""

# ---------------------------------------------------------------- 1. get the release
if [[ -n "$LOCAL_FILE" ]]; then
  ARCHIVE="${STAGING_DIR}/$(basename "$LOCAL_FILE")"
  cp "$LOCAL_FILE" "$ARCHIVE"
  if [[ -z "$EXPECTED_SHA256" && -f "${LOCAL_FILE}.sha256" ]]; then EXPECTED_SHA256="$(awk 'NR==1{print $1}' "${LOCAL_FILE}.sha256" | tr -d '\r')"; fi
  if [[ -f "${LOCAL_FILE}.sig" ]]; then SIGNATURE="$(tr -d '\r\n' < "${LOCAL_FILE}.sig")"; fi
  [[ -n "$EXPECTED_SHA256" ]] || die "Put ${LOCAL_FILE}.sha256 next to the file, or pass --sha256 HASH"
else
  MANIFEST="${STAGING_DIR}/release.json"
  fetch "${ORIGIN_URL}/download/release.json" "$MANIFEST" || die "Cannot download ${ORIGIN_URL}/download/release.json"
  LINE=""
  if [[ "$FROM_SOURCE" -eq 0 ]]; then LINE="$(read_manifest "$MANIFEST" "$ARCH")" || LINE=""; fi
  if [[ -z "$LINE" ]]; then
    log "Using the full bundle"
    LINE="$(read_manifest "$MANIFEST" full)" || die "release.json has no usable download"
  fi
  IFS='|' read -r VERSION FILE_NAME FILE_URL EXPECTED_SHA256 SIGNATURE <<< "$LINE"
  ARCHIVE="${STAGING_DIR}/${FILE_NAME}"
  log "Downloading NAMICH Panel ${VERSION}: ${FILE_NAME}"
  fetch "$FILE_URL" "$ARCHIVE" || die "Download failed: ${FILE_URL}"
  if [[ -z "$SIGNATURE" ]] && fetch "${FILE_URL}.sig" "${STAGING_DIR}/sig" 2>/dev/null; then SIGNATURE="$(tr -d '\r\n' < "${STAGING_DIR}/sig")"; fi
fi

ACTUAL="$(sha256sum "$ARCHIVE" | awk '{print $1}')"
[[ "${ACTUAL,,}" == "${EXPECTED_SHA256,,}" ]] || die "SHA-256 mismatch: expected ${EXPECTED_SHA256}, got ${ACTUAL}"
log "SHA-256 verified"

# ---------------------------------------------------------------- 2. unpack
if [[ "$ARCHIVE" == *.zip ]]; then
  SRC="${STAGING_DIR}/src"
  mkdir -p "$SRC" "$EXT/bin"
  safe_extract_zip "$ARCHIVE" "$SRC"
  [[ -f "$SRC/Cargo.toml" && -f "$SRC/dist/index.html" ]] || die "This is not a full NAMICH Panel bundle"
  if [[ "$FROM_SOURCE" -eq 0 && -f "$SRC/prebuilt/linux-${ARCH}/namich" ]]; then
    cp "$SRC/prebuilt/linux-${ARCH}/namich" "$EXT/bin/namich"
  else
    install_build_deps
    log "Compiling..."
    (cd "$SRC" && cargo build --release --locked --bin namich)
    cp "$SRC/target/release/namich" "$EXT/bin/namich"
  fi
  cp -a "$SRC/dist" "$SRC/deploy" "$SRC/scripts" "$EXT/"
else
  while IFS= read -r line; do
    [[ "${line:0:1}" == "-" || "${line:0:1}" == "d" ]] || die "Blocked archive entry: ${line}"
    [[ "${line:1:9}" != *[sS]* && "$line" != *".."* ]] || die "Blocked archive entry: ${line}"
  done < <(tar -tvzf "$ARCHIVE")
  tar -xzf "$ARCHIVE" --no-same-owner --no-same-permissions -C "$EXT"
fi
[[ -f "$EXT/bin/namich" && -f "$EXT/dist/index.html" && -f "$EXT/deploy/namich-panel.service" ]] || die "Incomplete release"
chmod 0755 "$EXT/bin/namich"
NEW_VERSION="$("$EXT/bin/namich" version | awk '{print $2}')" || die "The new binary does not run on this server"
[[ -n "$NEW_VERSION" ]] || die "The new binary does not report a version"

# An upgrade keeps using the key from the existing config.
[[ -n "$RELEASE_PUBKEY" ]] || RELEASE_PUBKEY="$(config_value release_signing_pubkey_hex)"
if [[ -n "$RELEASE_PUBKEY" ]]; then
  [[ -n "$SIGNATURE" ]] || die "A release key is configured, but this release is not signed"
  "$EXT/bin/namich" verify-release "$RELEASE_PUBKEY" "$ARCHIVE" "$SIGNATURE"
fi

# ---------------------------------------------------------------- 3. settings of the old installation
# The port an administrator chose stays, whether it is in config.toml or in the v18 panel.env.
OLD_PORT="$(config_value port)"
if [[ -z "$OLD_PORT" && -f "${CONFIG_DIR}/panel.env" ]]; then OLD_PORT="$(tr -d '\r' < "${CONFIG_DIR}/panel.env" | sed -n 's/^[[:space:]]*PORT=[[:space:]]*"\{0,1\}\([0-9]\{1,5\}\)"\{0,1\}[[:space:]]*$/\1/p' | tail -n1)"; fi
if [[ -f "$CFG_FILE" ]]; then PANEL_PORT="${OLD_PORT:-2222}"; else PANEL_PORT="${PANEL_PORT:-${OLD_PORT:-2222}}"; fi

id -u "$SERVICE_USER" >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin "$SERVICE_USER"
WEB_GROUP="$SERVICE_USER"
for g in www-data nginx; do if getent group "$g" >/dev/null 2>&1; then WEB_GROUP="$g"; break; fi; done
mkdir -p "$DATA_DIR/home" "$DATA_DIR/pma-sso" "$DATA_DIR/rollback-ownership" "$CONFIG_DIR/ssl" /var/lib/namich-staging "$BACKUP_ROOT" /usr/local/libexec
chown "${SERVICE_USER}:${SERVICE_USER}" "$DATA_DIR" "$DATA_DIR/home"
chown "${SERVICE_USER}:${WEB_GROUP}" "$DATA_DIR/pma-sso"
chown "root:${SERVICE_USER}" "$CONFIG_DIR" "$CONFIG_DIR/ssl"
chmod 0751 "$DATA_DIR" "$DATA_DIR/home"
chmod 0750 "$CONFIG_DIR" "$CONFIG_DIR/ssl" "$DATA_DIR/pma-sso"
chmod 0700 /var/lib/namich-staging "$BACKUP_ROOT" "$DATA_DIR/rollback-ownership"

FRESH=1
if [[ -f "$DATA_DIR/namich.db" || -f "$DATA_DIR/namichx.db" ]]; then FRESH=0; fi

# ---------------------------------------------------------------- 4. back up, then replace
if [[ "$FRESH" -eq 0 || -f /usr/local/bin/namich || -d "$INSTALL_DIR" ]]; then
  STATE_BACKUP="${BACKUP_ROOT}/$(date -u +%Y%m%d%H%M%S)"
  log "Backing up the current version to ${STATE_BACKUP}"
  mkdir -p "$STATE_BACKUP"/{data,units,libexec,bin}
  systemctl stop namich-panel namich-privd 2>/dev/null || true
  ROLLBACK_ARMED=1
  for f in namich namichd namich-privd namichctl; do
    if [[ -e "/usr/local/bin/$f" || -L "/usr/local/bin/$f" ]]; then cp -a "/usr/local/bin/$f" "$STATE_BACKUP/bin/"; fi
  done
  if [[ -f /usr/local/bin/namich ]]; then
    # `namich rollback <id>` looks for these two names.
    cp -a /usr/local/bin/namich "$STATE_BACKUP/namich"
    /usr/local/bin/namich version 2>/dev/null | awk '{print $2}' > "$STATE_BACKUP/version.txt" || true
  fi
  log "Replacing version $(cat "$STATE_BACKUP/version.txt" 2>/dev/null || echo 18 or older) with ${NEW_VERSION}"
  if [[ -d "$INSTALL_DIR" ]]; then cp -a "$INSTALL_DIR" "$STATE_BACKUP/app"; fi
  find "$DATA_DIR" -maxdepth 1 -type f \( -name '*.db*' -o -name '.panel_secret' -o -name '.vault.key' \) -exec cp -a -t "$STATE_BACKUP/data" {} +
  cp -a /etc/systemd/system/namich-*.service "$STATE_BACKUP/units/" 2>/dev/null || true
  cp -a /usr/local/libexec/namich-* "$STATE_BACKUP/libexec/" 2>/dev/null || true
  if [[ -f "${CONFIG_DIR}/panel.env" ]]; then cp -a "${CONFIG_DIR}/panel.env" "$STATE_BACKUP/panel.env"; fi
  if [[ -f /etc/sudoers.d/namich-helper ]]; then cp -a /etc/sudoers.d/namich-helper "$STATE_BACKUP/sudoers-namich-helper"; fi
  if [[ ! -f "$CFG_FILE" ]]; then touch "$STATE_BACKUP/had-no-config-toml"; fi
  touch "$STATE_BACKUP/complete"
  # Start from clean folders, so that files of older versions do not pile up.
  for d in dist scripts deploy server node_modules namich-rs; do set_aside "${INSTALL_DIR}/$d" replaced; done
fi

install -m 0755 "$EXT/bin/namich" /usr/local/bin/.namich.new
mv -f /usr/local/bin/.namich.new /usr/local/bin/namich
for l in namichd namich-privd namichctl; do ln -sfn /usr/local/bin/namich "/usr/local/bin/$l"; done

mkdir -p "$INSTALL_DIR"
cp -a "$EXT/dist" "$EXT/scripts" "$EXT/deploy" "$INSTALL_DIR/"
chown -R root:root "$INSTALL_DIR/dist" "$INSTALL_DIR/scripts" "$INSTALL_DIR/deploy"
chmod -R u=rwX,go=rX "$INSTALL_DIR/dist" "$INSTALL_DIR/scripts" "$INSTALL_DIR/deploy"
chmod 0755 "$INSTALL_DIR"
install -m 0750 -o root -g root "$EXT/scripts/namich-priv-helper.sh" /usr/local/libexec/namich-priv-helper

CRT="$CONFIG_DIR/ssl/panel.crt"
KEY="$CONFIG_DIR/ssl/panel.key"
if [[ ! -f "$CRT" || ! -f "$KEY" ]]; then
  openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:P-384 -sha384 -days 825 \
    -keyout "$KEY" -out "$CRT" -subj "/CN=$(hostname -f 2>/dev/null || hostname)" >/dev/null 2>&1
fi
chown "root:${SERVICE_USER}" "$CRT" "$KEY"
chmod 0640 "$CRT" "$KEY"

if [[ ! -f "$CFG_FILE" ]]; then
  cat > "$CFG_FILE" <<EOF
# NAMICH Panel settings. All options: config.toml.example.
# After a change: systemctl restart namich-privd namich-panel
host = "0.0.0.0"
port = ${PANEL_PORT}
mode = "production_vps"
deployment = "panel"
data_dir = "${DATA_DIR}"
dist_dir = "${INSTALL_DIR}/dist"
releases_dir = "${INSTALL_DIR}/releases"
scripts_dir = "${INSTALL_DIR}/scripts"
pma_sso_dir = "${DATA_DIR}/pma-sso"
ssl_cert = "${CRT}"
ssl_key = "${KEY}"
update_feed_url = "${ORIGIN_URL}/download/release.json"
release_signing_pubkey_hex = "${RELEASE_PUBKEY}"
EOF
fi
chown "root:${SERVICE_USER}" "$CFG_FILE"
chmod 0640 "$CFG_FILE"
/usr/local/bin/namich check-config --config "$CFG_FILE" >/dev/null

for unit in namich-panel.service namich-privd.service; do
  sed -e "s|@INSTALL_DIR@|${INSTALL_DIR}|g" -e "s|@DATA_DIR@|${DATA_DIR}|g" -e "s|@CONFIG_FILE@|${CFG_FILE}|g" -e "s|@SERVICE_USER@|${SERVICE_USER}|g" \
    "$EXT/deploy/$unit" > "/etc/systemd/system/$unit"
  chmod 0644 "/etc/systemd/system/$unit"
done

# ---------------------------------------------------------------- 5. start and check
systemctl daemon-reload
systemctl enable namich-privd namich-panel >/dev/null 2>&1
systemctl restart namich-privd
systemctl restart namich-panel
GOOD=0
for _ in $(seq 1 60); do
  if is_healthy "$NEW_VERSION"; then GOOD=$((GOOD + 1)); else GOOD=0; fi
  if [[ "$GOOD" -ge 3 ]]; then break; fi
  sleep 1
done
if [[ "$GOOD" -lt 3 ]]; then
  journalctl -u namich-panel -u namich-privd -n 40 --no-pager >&2 || true
  die "The panel did not become healthy on port ${PANEL_PORT}"
fi
ROLLBACK_ARMED=0
# v18 let the panel user run the helper through sudo. The Rust panel uses namich-privd instead.
if [[ -n "$STATE_BACKUP" ]]; then set_aside /etc/sudoers.d/namich-helper replaced; fi

IP="$(hostname -I 2>/dev/null | awk '{print $1}')" || IP=""
echo
echo "=============================================================="
echo "  NAMICH Panel ${NEW_VERSION} is running"
echo "  Open:      https://${IP:-SERVER}:${PANEL_PORT}   (self-signed certificate until you add a hostname)"
if [[ "$FRESH" -eq 1 ]]; then
  echo "  User:      admin"
  echo "  Password:  sudo cat ${DATA_DIR}/initial-admin-password.txt   (you will be asked to change it)"
fi
if [[ -n "$STATE_BACKUP" ]]; then echo "  Backup:    ${STATE_BACKUP}"; fi
echo "  Update:    sudo namich update      Saved versions:  sudo namich rollback"
echo "=============================================================="
