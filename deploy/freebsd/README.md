# Deploying `oura-backup-server` on FreeBSD

`oura-backup-server` is a single pure-Rust LAN HTTPS daemon that receives gzipped `VACUUM INTO` snapshots of your iPhone's `oura.db` (ring events + runs + swims), verifies SHA-256 and `PRAGMA quick_check` before committing atomically, and serves them back for one-tap restore.

## 1. Create a ZFS Dataset (Recommended)

On the FreeBSD host (or mounted into a dedicated jail):

```sh
zfs create -o mountpoint=/var/db/oura-backup -o compression=off -o atime=off zroot/oura-backup
# Optional: enable automatic immutable ZFS snapshots (e.g. via sysutils/zfs-periodic or sanoid)
```

*(Files are already gzip-compressed on the phone, so `compression=off` avoids redundant work while ZFS snapshots give you immutable rollback history. Explicitly setting `mountpoint=/var/db/oura-backup` ensures the vault actually writes inside the ZFS dataset. Note: if you enable automatic ZFS snapshots and set a ZFS quota, leave headroom — ZFS snapshots retain deleted file blocks until older ZFS snapshots expire.)*

## 2. Build the Binary on FreeBSD

```sh
pkg install rust git
git clone https://github.com/meridaio/open_health.git
cd open_health
cargo build --release -p oura-backup-server
install -m 0755 target/release/oura-backup-server /usr/local/bin/oura-backup-server
```

## 3. Create Service User & Initialize the Vault

```sh
pw useradd ourabackup -d /var/db/oura-backup -s /usr/sbin/nologin -c "Open Oura Backup"
install -d -o ourabackup -g ourabackup -m 0700 /var/db/oura-backup
```

### Option A: Use your own local CA certificate (recommended if trusted by your devices)

Pass your PEM certificate (or fullchain) and private key (make sure `ourabackup` can read both):

```sh
su -m ourabackup -c \
  "/usr/local/bin/oura-backup-server init \
    --data-dir /var/db/oura-backup \
    --host oura-backup.home.arpa \
    --port 8443 \
    --tls-cert /usr/local/etc/ssl/oura-backup.fullchain.pem \
    --tls-key /usr/local/etc/ssl/oura-backup.key.pem"
```

This omits the leaf `pin` from the pairing URI so iOS validates against your installed local CA via standard OS trust — renewing your leaf cert later won't break the phone.

> **Certificate renewal:** `oura-backup-server` loads the TLS certificate and key at startup. Whenever your local CA renews the certificate, run `service oura_backup restart` (e.g., from your renewal deploy hook) so the daemon picks up the new cert.

### Option B: Let `oura-backup-server` generate a self-signed certificate

```sh
su -m ourabackup -c \
  "/usr/local/bin/oura-backup-server init \
    --data-dir /var/db/oura-backup \
    --host oura-backup.home.arpa \
    --port 8443 \
    --san 192.168.1.50"
```

Save the printed `ourabackup://v1?...` pairing URI (or re-print it anytime with `oura-backup-server print-pairing`). Paste it once into the iOS app under **Your ring → Home server backup**.

## 4. Install and Enable the `rc.d` Service

```sh
install -m 0555 deploy/freebsd/oura_backup /usr/local/etc/rc.d/oura_backup
sysrc oura_backup_enable="YES"
sysrc oura_backup_bind="0.0.0.0:8443"
sysrc oura_backup_data_dir="/var/db/oura-backup"
sysrc oura_backup_retain="90"

# If using your own local-CA cert (Option A):
sysrc oura_backup_tls_cert="/usr/local/etc/ssl/oura-backup.fullchain.pem"
sysrc oura_backup_tls_key="/usr/local/etc/ssl/oura-backup.key.pem"

service oura_backup start
service oura_backup status
```

Verify locally:

```sh
curl -k https://127.0.0.1:8443/v1/health
```

## 5. Firewall (`pf`) — Keep It LAN-Only

Only allow port `8443` from your home LAN subnet (never port-forward to the public internet):

```pf
pass in quick on $lan_if proto tcp from 192.168.1.0/24 to ($lan_if) port 8443
```

## 6. Inspecting Backups on FreeBSD

```sh
/usr/local/bin/oura-backup-server inspect /var/db/oura-backup/snapshots/latest.sqlite.gz
```
