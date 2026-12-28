# NAMICH Panel — Update & Release Package (GitHub)

โฟลเดอร์นี้แยกเฉพาะไฟล์ **สคริปต์อัปเดต / ติดตั้ง / Release Manifest / เครื่องมือเตรียม Release / GitHub Actions** สำหรับนำขึ้น GitHub Repository **แบบไม่มีซอร์สโค้ด** (แจกเฉพาะไบนารี `namich-v*-linux-x86_64.tar.gz` ใน GitHub Release เพื่อล็อคซอร์สโค้ด Rust/React ไว้เป็นส่วนตัว)

## โครงสร้างไฟล์

```text
github-update/
├── release.json                   # Release Manifest เวอร์ชันล่าสุด (ใช้กับ install.sh / namich update)
├── CHECKSUMS.sha256               # รวมค่า SHA-256 ของแพ็กเกจและสคริปต์
├── scripts/
│   ├── update.sh                  # สคริปต์เช็คอัปเดต โหลด ZIP สำรองไฟล์เดิม และติดตั้งพร้อม auto-rollback
│   ├── install.sh                 # สคริปต์ติดตั้งใหม่ / อัปเกรดบน Linux systemd
│   ├── os-shield.sh               # Kernel sysctl + nftables firewall
│   └── xdp-shield.c               # eBPF/XDP packet filter
├── tools/
│   └── prepare-release.py         # ตรวจโครงสร้าง ZIP + สร้าง .sha256 + อัปเดต release.json
└── .github/workflows/
    └── release.yml                # GitHub Actions ตรวจสคริปต์/manifest และออก GitHub Release อัตโนมัติเมื่อ push tag v*
```

## คำสั่งติดตั้งและอัปเดตบน Linux VPS

### อัปเดตจาก Download Center (`panel.namichx.com`)
```bash
# เช็คเวอร์ชันอย่างเดียว
curl -fsSL "https://panel.namichx.com/update.sh" | bash -s -- --check

# ดาวน์โหลด ZIP, ตรวจ SHA-256, สำรองไฟล์เดิม และอัปเดตอัตโนมัติ
curl -fsSL "https://panel.namichx.com/update.sh" | sudo bash
```

### อัปเดตจาก GitHub Releases โดยตรง (Mirror / Fallback)
```bash
curl -fsSL "https://raw.githubusercontent.com/Aomkungth/namich-panel-updates/main/scripts/update.sh" | sudo bash -s -- --github Aomkungth/namich-panel-updates
```

### ติดตั้งใหม่
```bash
curl -fsSL "https://panel.namichx.com/install.sh" | sudo bash
```

## ขั้นตอนปล่อยเวอร์ชันใหม่ขึ้น GitHub

1. ตรวจไฟล์ ZIP และสร้าง `release.json` + `CHECKSUMS.sha256` (และไฟล์ `.sha256` ข้าง ZIP):
   ```bash
   python tools/prepare-release.py ../web-portal/storage/releases/namich-panel-v21.0.1-full.zip \
     --linux-x86_64 ../web-portal/storage/releases/namich-v21.0.1-linux-x86_64.tar.gz \
     --note-th "ปรับปรุงระบบอัปเดต" \
     --note-en "Improved updater"
   ```
   *(หากต้องการให้ URL ใน `release.json` ชี้ไปดาวน์โหลดจาก GitHub Releases ให้เพิ่ม `--github Aomkungth/namich-panel-updates`)*

2. Commit และ Push พร้อม Tag ขึ้น GitHub:
   ```bash
   git add release.json CHECKSUMS.sha256 scripts/
   git commit -m "Release v21.0.1"
   git tag v21.0.1
   git push origin main --tags
   ```
3. GitHub Actions (`.github/workflows/release.yml`) จะตรวจสคริปต์และสร้าง **GitHub Release** ให้อัตโนมัติ จากนั้นแนบไฟล์ `namich-panel-v21.0.1-full.zip`, `.tar.gz`, `.sha256` (และ `.sig`) ในหน้า Release ของ GitHub และ/หรืออัปโหลดขึ้น `https://panel.namichx.com/admin`
