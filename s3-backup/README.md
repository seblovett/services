# s3-backup: write-only, locked, off-site disaster-recovery backups

A weekly, encrypted, full backup of `/mnt/vol_share_seblo` to an AWS S3
bucket in London (`eu-west-2`), plus a restore script.

It's built for the worst case: **someone has root on the droplet.** Even then
they cannot read, change or delete any existing backup.

| Protection | How |
|---|---|
| The server can't delete backups | Its AWS keys can only upload (`s3:PutObject` under `backups/`). The bucket policy also explicitly denies it delete, read, retention and bucket-config changes. |
| Nobody can delete backups early, not even you | S3 **Object Lock in COMPLIANCE mode**: every upload is locked for `LockDays` (30). Not even the AWS root user can shorten it. |
| Overwrites don't destroy anything | Versioning: re-uploading a key adds a new version; the old one stays locked. |
| The server can't read backups | Archives are encrypted with [`age`](https://age-encryption.org) to a public key. The private key is only in your password manager. The upload keys can't download either. |
| Silent corruption is caught | A SHA-256 of each archive is stored in its manifest; restore refuses a mismatch. The compressed stream is read back fully as it's made, and the manifest is only uploaded if that passes. |
| You'll notice when it breaks | Homepage shows status, time since the last good backup and last run, size and the last error, including runs that were killed or cut short by a reboot. |
| It can't take the server down | It streams to S3 with nothing written to disk, and systemd caps its memory, CPU and disk reads so the containers keep running. |
| Cost surprises | Optional AWS Budgets email alert. |

## Files

| File | Purpose |
|---|---|
| `backup-bucket.cfn.yaml` | CloudFormation template: bucket, lock, lifecycle, IAM users, cost alert |
| `s3-backup.sh` | Runs on the droplet: tar → zstd → age → upload, streamed in one pass (with an in-stream archive check) → manifest → `status.json` |
| `s3-restore.sh` | Runs anywhere with the restore keys + private key: `list`, `verify`, `restore` |
| `print-key-qr.sh` | Makes a printable paper backup (QR code + text) of the age private key |
| `backup.conf.example` | Template for `/etc/s3-backup/backup.conf` |
| `systemd/s3-backup.{service,timer}` | Weekly schedule (Sunday 03:00, catches up if the droplet was off), with resource limits |
| `systemd/s3-backup-recover.service` | At boot, marks a backup that a reboot cut short as failed |
| `tests/run-tests.sh` | Offline end-to-end tests with a fake S3 (no AWS needed) |

The Homepage tile and the `backup-status` container are in the main
`docker-compose.yml` and `homepage/services.yaml`.

## How it works

```
droplet (weekly)                                          AWS eu-west-2
────────────────                                          ─────────────
/mnt/vol_share_seblo
   │ tar (minus EXCLUDES)          streamed: nothing is written to disk
   ▼
 zstd ──┬──► copy read back: every entry listed (catches a bad archive)
   │    │
   ▼
 age -r <public key> ──┬──► sha256 + size
   │                   ▼
   │              aws s3 cp - ───────────────────────────► s3://BUCKET/backups/droplet/
   │              (writer keys: PutObject only)             20261206T030012Z_vol_share_seblo.tar.zst.age
   │   all checks passed? ──► manifest (sha256, count) ──►  20261206T030012Z_vol_share_seblo.manifest.json
   ▼                                                        │ locked COMPLIANCE 30 days
/var/lib/s3-backup/status/status.json                       │ expired by lifecycle after ExpireDays
   │                                                        ▼
backup-status (busybox httpd) ──► Homepage tile          s3-restore.sh (restore keys + private key,
                                                          from any machine)
```

Each run is a **full** backup: no incremental chains that one bad link can
break. At ~5 GB a week that's cheap (see [Cost](#cost)).

The manifest is the **completion marker**. Because the archive is streamed,
it is already in S3 by the time the in-stream check finishes; if that check
(or anything else) fails, no manifest is uploaded. `s3-restore.sh list`
shows such an archive as `incomplete`, `--latest` skips it, and it expires
like any other backup.

### Resource use

The backup shares a small droplet with the containers, so it's built to stay
out of their way. An older version wrote the whole encrypted archive to disk
before uploading; with more containers running, that filled memory with
page cache and the droplet stalled (no HTTP, SSH or DigitalOcean metrics)
until it was rebooted. Now:

- **Nothing is written to disk.** The archive streams straight into a
  multipart upload; the AWS CLI holds at most ~80 MB of parts in memory.
- **zstd runs on one core** (`-T1`), about 40 MB at level 10.
- **systemd caps it** (`s3-backup.service`): `MemoryHigh=400M` (the kernel
  reclaims the backup's own cache and slows it down there, rather than
  evicting the containers'), `MemoryMax=600M` (a hard stop: the run is
  killed and shows as FAILED), lowest CPU and IO priority, and disk reads
  from the data volume limited to 30 MB/s. A backup takes a few minutes
  longer; that's the trade.

The pipeline needs about 250 MB. To change the limits without editing the
repo copy: `sudo systemctl edit s3-backup` and add e.g.

```ini
[Service]
MemoryHigh=300M
MemoryMax=500M
```

**The droplet needs a swap file.** The limits stop the backup taking more
than its share, but they can't create spare RAM. Without swap, a droplet
already near full ends up with `kswapd0` busy and the containers stalled
while the backup runs (SSH keeps working). A 2 GB swap file fixed this here;
setup and checks are in the main README:
[First-time setup](../README.md#first-time-setup) step 1 and
[Sites stall during the backup](../README.md#sites-stall-during-the-backup-kswapd-busy).
Check the headroom with `free -h` while a backup runs.

## Storage class: S3 vs Glacier

Glacier is **not a different service**: `GLACIER` and `DEEP_ARCHIVE` are S3
storage classes, in the same bucket, through the same API. Switching is one
line of config (`STORAGE_CLASS`) plus the stack's `ExpireDays`. The
differences:

| | `STANDARD` | `STANDARD_IA` | `GLACIER` | `DEEP_ARCHIVE` |
|---|---|---|---|---|
| Restore | Immediate | Immediate | Request a thaw, wait 5–12 h (Bulk, free) | Request a thaw, wait up to 48 h (Bulk) |
| Minimum billed days | none | 30 | 90 | 180 |
| Suggested `ExpireDays` | 35 | 35 | 90 | 180 |
| Approx. cost/yr at 5 GB weekly | ~£6 | ~£3 | ~£3 | ~£3 (with 6 months of history) |

`s3-restore.sh` handles all of them: for Glacier classes it requests the thaw
and tells you to re-run later (or use `--wait`). The small manifest is always
stored as `STANDARD` so it's readable without a thaw.

Start on `STANDARD` while testing. Afterwards, `DEEP_ARCHIVE` with
`ExpireDays=180` gives six months of history for about the same money, which
helps if a compromise goes unnoticed for weeks. Objects already uploaded keep
their class until they expire.

## Setup

### 1. Create the AWS side (CloudFormation)

CloudFormation reads the template and creates everything in one go. The
stack is kept in your AWS account, so there's nothing to look after locally.

1. Sign in to the AWS console as your admin user, **not the root user**, and
   switch the region (top right) to **Europe (London) eu-west-2**. If the
   account only has a root login: enable MFA on root, then create an admin
   IAM user (or IAM Identity Center user) for day-to-day use.
2. **CloudFormation → Create stack → With new resources → Upload a template
   file** → `backup-bucket.cfn.yaml`.
3. Parameters:
   - `BucketName`: globally unique, e.g. `<yourname>-dr-backups`.
   - `LockDays`: **`1` while testing.** Test uploads then can't sit locked
     for a month. Raise it to `30` once everything works (step 8).
   - `ExpireDays`: `35` (for `STANDARD`).
   - `AlertEmail` and `MonthlyBudgetUSD`: e.g. `3`. You'll get a confirmation
     email from AWS; the alert covers the whole account.
4. Create the stack and wait for `CREATE_COMPLETE`.

> Object Lock is permanent for the bucket, and COMPLIANCE locks can't be
> removed early by anyone. That's the point, but it means a stack delete
> leaves the bucket in place (it's set to `Retain`), and locked objects stay
> billable until their lock ends.

### 2. Create access keys

Keys aren't created by the stack, so the secrets never appear in
CloudFormation. In **IAM → Users**:

- **`<bucket>-writer`** → Security credentials → Create access key ("Application
  running outside AWS"). This goes on the droplet (step 4).
- **`<bucket>-restore`** → Create access key. Store it **only in your password
  manager**, never on the droplet.

### 3. Create the encryption key (on your laptop, not the droplet)

Do this **outside the repo folder** (e.g. in `~`), so the private key can
never end up in git.

```bash
brew install age
```

```bash
cd ~ && age-keygen -pq -o backup-key.txt
```

This makes a **post-quantum** key (public key starts `age1pq1...`); from age
1.4 that's also the default without `-pq`. It protects against someone
storing your backups now and decrypting them with a future quantum computer,
which matters most for the long-lived read-only archive. It needs **age 1.3
or later on every machine that encrypts or decrypts** (step 4 covers the
droplet). For a classic `age1...` key that works with any age version, use
`age-keygen -pq=false` on age 1.4+, or plain `age-keygen` on older versions.

It prints the public key, which goes in `backup.conf`. Then:

1. Copy the whole contents of `backup-key.txt` into your password manager.
2. Make a printed copy (below).
3. Delete the file: `rm ~/backup-key.txt`.

**Without this private key the backups can't be decrypted by anyone.** Keep
it in your password manager and on paper somewhere safe, away from the
server.

#### Printed copy (QR code)

```bash
brew install qrencode zbar
```

```bash
./s3-backup/print-key-qr.sh ~/backup-key.txt
```

This opens a one-page sheet in your browser: a QR code of the private key,
the same key as text in groups of four (for typing in if the QR code won't
scan), a short fingerprint of the public key, and restore instructions.
Before showing the page, the script decodes the QR image and checks it
matches the key. Print it, close the tab, and press Enter: the temporary file
is deleted.

- Use a printer you trust: printer queues and "print to PDF" into iCloud
  can keep a copy.
- Store the sheet somewhere safe and away from the droplet (a safe, or with
  family). Anyone holding it can decrypt your backups.
- Test it once: scan it back
  (`zbarimg --raw -q photo.jpg > key.txt`), then check
  `age-keygen -y key.txt` matches the fingerprint on the sheet.
- If you change the key, print a new sheet and destroy the old one.
  Backups made with the old key still need the old key until they expire.

### 4. Install on the droplet

```bash
sudo apt update && sudo apt install -y zstd unzip
```

**age 1.3 or later** is required for post-quantum keys. Ubuntu's `apt`
package is older (1.1.1 on 24.04) and fails with
`"age-plugin-pq": executable file not found`. Install the official release
instead: on https://github.com/FiloSottile/age/releases, copy the link to
the latest `age-v1.x.x-linux-amd64.tar.gz` (use `linux-arm64` on an ARM
server), then:

```bash
cd /tmp && curl -sSLo age.tar.gz <link copied from the releases page>
```

```bash
tar -xzf age.tar.gz && sudo install -m 755 age/age age/age-keygen /usr/local/bin/
```

```bash
sudo apt remove -y age; hash -r; age --version
```

`age --version` must show 1.3 or later. `s3-backup.sh` checks before it
starts the archive, and stops with a clear message if the installed age
can't encrypt to your key. `s3-restore.sh` checks the private key the same
way before downloading anything.

AWS CLI **v2** is required (Ubuntu's `awscli` package is v1 or missing):

```bash
cd /tmp && curl -sSLo awscliv2.zip https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip
```

```bash
unzip -q awscliv2.zip && sudo ./aws/install && aws --version
```

Config and credentials:

```bash
sudo install -d -m 700 /etc/s3-backup
```

```bash
sudo install -m 600 /root/services/s3-backup/backup.conf.example /etc/s3-backup/backup.conf
```

```bash
sudo nano /etc/s3-backup/backup.conf
```

Set `BUCKET`, `AGE_RECIPIENT` and any `EXCLUDES`. Then create
`/etc/s3-backup/aws-credentials` (`sudo nano`, then `sudo chmod 600`):

```ini
[backup-writer]
aws_access_key_id = AKIA...
aws_secret_access_key = ...
```

No free disk space is needed for the archive: it streams straight to S3.
Archives up to ~80 GB (compressed) are supported with the 8 MB upload
parts the script uses.

### 5. First run

```bash
sudo /root/services/s3-backup/s3-backup.sh --dry-run
```

This builds, verifies and encrypts but throws the result away instead of
uploading. Run as root by hand, it has none of systemd's resource limits;
to test with them: `sudo systemd-run --wait -p MemoryHigh=400M -p MemoryMax=600M /root/services/s3-backup/s3-backup.sh --dry-run`.
Then for real:

```bash
sudo /root/services/s3-backup/s3-backup.sh
```

```bash
cat /var/lib/s3-backup/status/status.json
```

### 6. Prove you can restore (on your laptop)

Do this now, not during a disaster. On a machine with `aws` (v2), `age` (1.3+ for a post-quantum key) and
`zstd`:

```bash
aws configure --profile backup-restore      # restore user's key, region eu-west-2
```

Paste the private key from your password manager into a temporary file, then:

```bash
./s3-restore.sh list --bucket <bucket> --profile backup-restore
```

```bash
./s3-restore.sh verify --latest --bucket <bucket> --profile backup-restore --identity ~/backup-key.txt
```

```bash
rm ~/backup-key.txt
```

`verify` downloads, checks the SHA-256, decrypts and reads every entry,
without writing any files. Also check what's **blocked**: from the droplet,
the writer keys must fail to delete or read:

```bash
sudo AWS_SHARED_CREDENTIALS_FILE=/etc/s3-backup/aws-credentials AWS_PROFILE=backup-writer \
  aws s3 rm s3://<bucket>/backups/droplet/<key-from-list> --region eu-west-2
```

Expected: `AccessDenied`.

### 7. Schedule it and show it on Homepage

```bash
sudo cp /root/services/s3-backup/systemd/s3-backup* /etc/systemd/system/
```

```bash
sudo systemctl daemon-reload && sudo systemctl enable --now s3-backup.timer && sudo systemctl enable s3-backup-recover.service
```

After pulling changes to these files, run the same two commands again.

```bash
systemctl list-timers s3-backup.timer
```

Logs go to the journal (`journalctl -u s3-backup`). To run one now:
`sudo systemctl start s3-backup`, or click the **Off-site backup** tile on
Homepage. It opens the service in Cockpit: turn on administrative access
if Cockpit shows "Limited access", then press **Start**. Cockpit's page also
shows the log and the timer. Starting it while a backup is already running
does nothing.

Homepage: from the `services` folder:

```bash
docker compose up -d backup-status homepage
```

The **Off-site backup** tile (Infrastructure group) shows the status, how long
ago the last good backup and the last run were, its size and the last
message. Rules of thumb:

- **"Last good backup" older than ~8 days** → a run was missed or failed.
- **"Last run" older than ~8 days** → the timer isn't firing:
  `systemctl list-timers s3-backup.timer`.
- **FAILED** → the Detail line says where; `journalctl -u s3-backup` has more.
  A run that was killed (out of memory, timeout, stopped) is recorded by the
  service's `ExecStopPost`; one cut short by a reboot or power cycle is
  recorded at the next boot by `s3-backup-recover.service`. For the run
  before a reboot, use `journalctl -u s3-backup -b -1`.
- **Running** for more than an hour or so → look at `systemctl status s3-backup`.
- **OK with warnings** → uploaded, but either files changed mid-backup
  (normal for a live SQLite file) or **the file count dropped by more than
  half** since the last run, which could mean deletion or ransomware. Look
  into it before the good backups age out.

If you prefer cron to systemd, use
`0 3 * * 0 /root/services/s3-backup/s3-backup.sh`. The systemd timer is
preferred: it catches up after downtime and adds sandboxing.

### 8. After testing: lock for real

CloudFormation → the stack → **Update** → use current template → set
`LockDays` to `30` (and `ExpireDays` / `STORAGE_CLASS` if you're moving to
Glacier). The new lock applies to uploads from then on.

## The read-only archive (one-off upload)

The writer can't write outside `backups/`, so do this once with your **admin**
credentials, and don't leave them on the droplet afterwards. Example for
`/mnt/vol_share_seblo/share/read-only-archive`:

```bash
tar -C /mnt/vol_share_seblo/share -cf - read-only-archive | zstd -T0 -10 | age -r age1... > /var/tmp/ro-archive.tar.zst.age
```

```bash
sha256sum /var/tmp/ro-archive.tar.zst.age
```

```bash
aws s3 cp /var/tmp/ro-archive.tar.zst.age s3://<bucket>/archive/read-only-archive-2026-12.tar.zst.age \
  --storage-class DEEP_ARCHIVE --metadata sha256=<hash from above> --region eu-west-2
```

Then extend its lock (COMPLIANCE locks can be lengthened but never shortened):

```bash
aws s3api put-object-retention --bucket <bucket> --key archive/read-only-archive-2026-12.tar.zst.age \
  --retention Mode=COMPLIANCE,RetainUntilDate=2031-12-31T00:00:00Z --region eu-west-2
```

Nothing under `archive/` expires automatically. Add the folder to `EXCLUDES`
in `backup.conf` so the weekly job skips it. Restore it with
`s3-restore.sh restore --key archive/read-only-archive-2026-12.tar.zst.age ...`.

## Disaster recovery

1. **New droplet**: install Docker, set up the firewall and clone the
   `services` repo (main README, First-time setup). Recreate `.env` and
   `samba/users.conf` from your password manager (see "Not covered" below).
2. Install `zstd`, `age` 1.3+ and AWS CLI v2 (step 4). Use the **restore** keys from
   your password manager, not the writer keys:
   ```bash
   aws configure --profile backup-restore
   ```
3. Put the age private key in a file (`/root/backup-key.txt`, `chmod 600`).
4. Restore into a **new, empty** folder. The script never overwrites:
   ```bash
   sudo ./s3-backup/s3-restore.sh list --bucket <bucket> --profile backup-restore
   ```
   ```bash
   sudo ./s3-backup/s3-restore.sh restore --latest --bucket <bucket> --profile backup-restore \
     --identity /root/backup-key.txt --dest /mnt/restore
   ```
   Use `--key <key>` instead of `--latest` to pick an older backup, e.g. one
   from before a compromise. Run as root so the container users' file
   ownership (UIDs) is restored exactly.
   For a Glacier class, the first run requests the thaw and exits with code
   3: re-run the same command later, or add `--wait`.
5. Check the files, then move them into place and start the stack:
   ```bash
   sudo rsync -aHAX /mnt/restore/vol_share_seblo/ /mnt/vol_share_seblo/
   ```
   ```bash
   docker compose up -d
   ```
6. `shred -u /root/backup-key.txt`, and remove the restore profile from the
   droplet (`~/.aws/credentials`).
7. If this was a compromise: **rotate everything**. That means new writer
   keys, VPN keys and app passwords, and checking IAM for anything you
   didn't create.

**Restore costs:** download from S3 is free up to 100 GB/month. A Deep
Archive Bulk thaw of 5 GB costs pennies.

## Keep it honest

- **Run `verify` every couple of months** from your laptop (step 6). A green
  Homepage tile only proves the upload worked; `verify` proves you can get
  the data back.
- **Run the offline tests** after changing a script:
  `./s3-backup/tests/run-tests.sh` (needs `zstd` and `python3`; uses fakes
  for AWS, `age` and `flock`).

## Not covered by this backup

The backup covers `/mnt/vol_share_seblo` only. Not in it:

- **The `services` repo** (compose file, Homepage config, scripts). It's in
  git.
- **`.env` and `samba/users.conf`** (secrets, not in git). Keep a copy of
  each in your password manager.
- **`/etc/s3-backup/`**. Recreate it from this README; the writer key can be
  re-issued in IAM.
- **Cockpit's host config**. See the main README.

## What this does *not* protect against

- **Losing the age private key** or **losing access to the AWS account**.
  Keep the key in two places, and enable MFA on the AWS root user and your
  admin user.
- **An attacker with your AWS admin credentials** can't delete locked
  backups. They could close the account or change future lifecycle/lock
  settings, so protect that login well.
- **Slow, unnoticed corruption** older than the retention window. A longer
  `ExpireDays` (e.g. `DEEP_ARCHIVE` with 180) widens that window.
- **Junk uploads** by an attacker with the writer key, to run up your bill.
  They can't delete anything, and the budget alert tells you it's happening.
  Rotate the writer key if that happens.

## Cost

At ~5 GB/week, `STANDARD` with 35-day expiry keeps ~5 copies (~25 GB),
about **£6/yr**. `DEEP_ARCHIVE` with 180-day expiry keeps ~26 copies, about
**£3/yr**. Requests and the small manifests cost pennies. Check current
prices for eu-west-2 on the AWS pricing page.
