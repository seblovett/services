#!/usr/bin/env bash
# Offline end-to-end tests for s3-backup.sh / s3-restore.sh.
# Uses stub `aws` (a local folder pretends to be S3), stub `age` (marker
# header, NOT real encryption) and a python `flock`. Needs: bash, tar, zstd,
# python3, sha256sum or shasum.
#
#   ./tests/run-tests.sh
set -uo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(cd "$HERE/.." && pwd)
T=$(mktemp -d)
trap '[[ -n "${KEEP_TEST_DIR:-}" ]] && echo "kept $T" || rm -rf "$T"' EXIT

PASS=0 FAIL=0
ok()   { PASS=$((PASS+1)); printf '  ok   %s\n' "$*"; }
bad()  { FAIL=$((FAIL+1)); printf '  FAIL %s\n' "$*"; }
check() { local desc=$1; shift; if "$@"; then ok "$desc"; else bad "$desc"; fi; }

# ------------------------------------------------------------------ stubs --
mkdir -p "$T/bin" "$T/s3"
cat > "$T/bin/aws" <<'EOF'
#!/usr/bin/env bash
# Minimal fake of the aws CLI calls the scripts make. Objects live in $FAKE_S3/<key>.
set -euo pipefail
[[ "${1:-}" == --version ]] && { echo "aws-cli/2.30.0 Python/3 Linux"; exit 0; }
[[ -n "${FAKE_AWS_FAIL:-}" ]] && { echo "simulated AWS failure" >&2; exit 1; }
[[ -n "${FAKE_AWS_LOG:-}" ]] && echo "$* | config=${AWS_CONFIG_FILE:-}" >> "$FAKE_AWS_LOG"
svc=$1 op=$2; shift 2
args=("$@")
opt() { local n=$1 i; for ((i=0; i<${#args[@]}; i++)); do [[ "${args[$i]}" == "$n" ]] && { echo "${args[$((i+1))]}"; return; }; done; }
if [[ "$svc $op" == "s3 cp" ]]; then
  src=${args[0]} dst=${args[1]}
  if [[ "$dst" == s3://* ]]; then
    key=${dst#s3://*/}; mkdir -p "$FAKE_S3/$(dirname "$key")"
    if [[ "$src" == - ]]; then
      # Streamed upload. FAKE_AWS_STREAM_FAIL_FIRST=FILE: fail once (FILE marks it done).
      if [[ -n "${FAKE_AWS_STREAM_FAIL_FIRST:-}" && ! -e "$FAKE_AWS_STREAM_FAIL_FIRST" ]]; then
        touch "$FAKE_AWS_STREAM_FAIL_FIRST"; head -c 100 >/dev/null; echo "simulated stream failure" >&2; exit 1
      fi
      cat > "$FAKE_S3/$key"
      [[ -n "${FAKE_AWS_CONFIG_COPY:-}" ]] && cp "$AWS_CONFIG_FILE" "$FAKE_AWS_CONFIG_COPY"
      # What else is on disk in the work folder while uploading? (nothing big)
      [[ -n "${FAKE_AWS_PROBE:-}" ]] && find "$FAKE_WORK_DIR" -type f -size +4k > "$FAKE_AWS_PROBE"
    else
      cp "$src" "$FAKE_S3/$key"
    fi
    echo "$(opt --storage-class)" > "$FAKE_S3/$key.class"
    echo "$(opt --metadata)" > "$FAKE_S3/$key.meta"
  else
    key=${src#s3://*/}
    [[ -f "$FAKE_S3/$key" ]] || { echo "404 NoSuchKey" >&2; exit 1; }
    if [[ "$dst" == - ]]; then cat "$FAKE_S3/$key"; else cp "$FAKE_S3/$key" "$dst"; fi
  fi
elif [[ "$svc $op" == "s3api list-objects-v2" ]]; then
  prefix=$(opt --prefix)
  [[ -d "$FAKE_S3/$prefix" ]] || { echo None; exit 0; }
  ( cd "$FAKE_S3" && find "$prefix" \( -name '*.tar.zst.age' -o -name '*.manifest.json' \) -type f ) | while read -r k; do
    printf '%s\t%s\t%s\t%s\n' "$(basename "$k" | cut -d_ -f1)" "$(wc -c < "$FAKE_S3/$k" | tr -d ' ')" "$(cat "$FAKE_S3/$k.class")" "$k"
  done
elif [[ "$svc $op" == "s3api head-object" ]]; then
  key=$(opt --key); f="$FAKE_S3/$key"
  [[ -f "$f" ]] || { echo "An error occurred (404)" >&2; exit 255; }
  class=$(cat "$f.class"); [[ "$class" == STANDARD ]] && class=None
  restore=None
  [[ -f "$f.thawing" ]] && restore='ongoing-request="true"'
  [[ -f "$f.thawed" ]] && restore='ongoing-request="false", expiry-date="Fri, 01 Jan 2027 00:00:00 GMT"'
  meta=$(cat "$f.meta"); sha=None files=None
  [[ "$meta" =~ sha256=([0-9a-f]+) ]] && sha=${BASH_REMATCH[1]}
  [[ "$meta" =~ files=([0-9]+) ]] && files=${BASH_REMATCH[1]}
  printf '%s\t%s\t%s\t%s\t%s\n' "$class" "$restore" "$(wc -c < "$f" | tr -d ' ')" "$sha" "$files"
elif [[ "$svc $op" == "s3api restore-object" ]]; then
  key=$(opt --key); touch "$FAKE_S3/$key.thawing"
else
  echo "fake aws: unsupported: $svc $op" >&2; exit 2
fi
EOF
cat > "$T/bin/age" <<'EOF'
#!/usr/bin/env bash
# Fake age: prefixes a marker line instead of encrypting.
#   age [-r R] [-o OUT] [IN]      age -d -i ID [IN]      age --version
# FAKE_AGE_OLD=1 behaves like age 1.1.1: post-quantum (age1pq1...) recipients
# fail the way the real one does. "age1invalid" is always rejected.
set -euo pipefail
ver=v1.3.1; [[ -n "${FAKE_AGE_OLD:-}" ]] && ver=v1.1.1
dec=0 id="" rcpt="" out="" in=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --version) echo "$ver"; exit 0 ;;
    -d) dec=1; shift ;;
    -i) id=$2; shift 2 ;;
    -r) rcpt=$2; shift 2 ;;
    -o) out=$2; shift 2 ;;
    *) in=$1; shift ;;
  esac
done
if (( dec )); then
  [[ -r "$id" ]] || { echo "age: error: no identity" >&2; exit 1; }
  { IFS= read -r first; [[ "$first" == "FAKE-AGE v1" ]] || { echo "age: bad header" >&2; exit 1; }; cat; } < "${in:-/dev/stdin}"
  exit 0
fi
if [[ "$rcpt" == age1pq1* && -n "${FAKE_AGE_OLD:-}" ]]; then
  echo 'age: error: failed to wrap key for recipient #0: pq plugin: couldn'"'"'t start plugin: exec: "age-plugin-pq": executable file not found in $PATH' >&2
  exit 1
fi
[[ "$rcpt" == age1invalid ]] && { echo "age: error: malformed recipient" >&2; exit 1; }
# FAKE_AGE_FAIL: fail while encrypting real data (not the 4-byte pre-check).
if [[ -n "${FAKE_AGE_FAIL:-}" ]] && (( $(head -c 1000 "${in:-/dev/stdin}" | wc -c) > 100 )); then
  echo "age: error: simulated failure" >&2; exit 1
fi
if [[ -n "$out" ]]; then { echo "FAKE-AGE v1"; cat "${in:-/dev/stdin}"; } > "$out"
else echo "FAKE-AGE v1"; cat "${in:-/dev/stdin}"; fi
EOF
cat > "$T/bin/age-keygen" <<'EOF'
#!/usr/bin/env bash
# Fake age-keygen -y FILE: old versions can't read post-quantum identities.
set -euo pipefail
[[ "$1" == -y ]] || exit 2
grep -q '^AGE-SECRET-KEY-' "$2" || { echo "malformed secret key" >&2; exit 1; }
if grep -q '^AGE-SECRET-KEY-PQ-' "$2"; then
  [[ -n "${FAKE_AGE_OLD:-}" ]] && { echo "unknown identity type" >&2; exit 1; }
  echo age1pq1fakerecipient
else
  echo age1fakerecipient
fi
EOF
cat > "$T/bin/flock" <<'EOF'
#!/usr/bin/env python3
# Fake util-linux flock: `flock -n FD`. Locks the inherited descriptor.
import fcntl, sys
try:
    fcntl.flock(int(sys.argv[-1]), fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(1)
EOF
if ! command -v sha256sum >/dev/null; then
  printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' > "$T/bin/sha256sum"
fi
REAL_ZSTD=$(command -v zstd)
cat > "$T/bin/zstd" <<EOF
#!/usr/bin/env bash
# Wraps the real zstd. FAKE_ZSTD_TRUNCATE=1 cuts the *compressed* output short
# (simulates a corrupt stream); decompression is never touched.
if [[ -n "\${FAKE_ZSTD_TRUNCATE:-}" && " \$* " == *" -c "* && " \$* " != *" -d"* ]]; then
  "$REAL_ZSTD" "\$@" | head -c 2000
  exit 0
fi
exec "$REAL_ZSTD" "\$@"
EOF
chmod +x "$T/bin"/*
export PATH="$T/bin:$PATH" FAKE_S3="$T/s3"

# ------------------------------------------------------------- fixtures --
SRC="$T/mnt/vol_share_seblo"
mkdir -p "$SRC/data/partdb/db" "$SRC/share/photos" "$SRC/share/read-only-archive"
echo "sqlite" > "$SRC/data/partdb/db/app.db"
printf 'hello\nworld\n' > "$SRC/share/notes.txt"
head -c 200000 /dev/urandom > "$SRC/share/photos/img.bin"
echo "old stuff" > "$SRC/share/read-only-archive/big.iso"
echo "junk" > "$SRC/share/.DS_Store"
echo "AGE-SECRET-KEY-FAKE" > "$T/identity.txt"
echo "AGE-SECRET-KEY-PQ-FAKE" > "$T/identity-pq.txt"

write_conf() {  # write_conf STORAGE_CLASS [SOURCE] [RECIPIENT]
  cat > "$T/backup.conf" <<EOF
SOURCE_DIR="${2:-$SRC}"
EXCLUDES=("vol_share_seblo/share/read-only-archive" "*/.DS_Store")
HOST_LABEL="testhost"
BUCKET="test-bucket"
AWS_REGION="eu-west-2"
STORAGE_CLASS="$1"
AGE_RECIPIENT="${3:-age1testrecipient}"
WORK_DIR="$T/state/work"
STATUS_DIR="$T/state/status"
ZSTD_LEVEL=3
EOF
}
export FAKE_WORK_DIR="$T/state/work"
status_field() { sed -n "s/.*\"$1\": *\"\{0,1\}\([^\",]*\)\"\{0,1\},\{0,1\}$/\1/p" "$T/state/status/status.json"; }
backup()  { "$ROOT/s3-backup.sh" --config "$T/backup.conf" > "$T/out.log" 2>&1; }
restore() { "$ROOT/s3-restore.sh" "$@" --bucket test-bucket >> "$T/out.log" 2>&1; }

echo "1. STANDARD backup and restore"
write_conf STANDARD
check "backup exits 0" backup
check "status is ok" [ "$(status_field status)" = ok ]
check "status.json is world-readable" [ -n "$(find "$T/state/status/status.json" -perm -0444)" ]
check "archive uploaded" [ -n "$(find "$T/s3/backups/testhost" -name '*.tar.zst.age')" ]
check "archive was streamed (aws s3 cp -)" bash -c "FAKE_AWS_LOG='$T/aws.log' '$ROOT/s3-backup.sh' --config '$T/backup.conf' >/dev/null 2>&1 && grep -q '^s3 cp - s3://test-bucket/backups/testhost/' '$T/aws.log'"
check "aws gets a low-memory config" bash -c "FAKE_AWS_CONFIG_COPY='$T/aws-config' '$ROOT/s3-backup.sh' --config '$T/backup.conf' >/dev/null 2>&1 && grep -q 'max_concurrent_requests = 2' '$T/aws-config' && grep -q 'preferred_transfer_client = classic' '$T/aws-config'"
check "manifest records the sha256" grep -q '"archive_sha256": "[0-9a-f]\{64\}"' "$(find "$T/s3/backups/testhost" -name '*.manifest.json' | head -1)"
check "manifest uploaded as STANDARD" grep -qx STANDARD "$(find "$T/s3/backups/testhost" -name '*.manifest.json.class' | head -1)"
check "work dir cleaned up" [ -z "$(ls -A "$T/state/work")" ]
check "list shows archive" bash -c "'$ROOT/s3-restore.sh' list --bucket test-bucket 2>&1 | grep -q testhost"
check "verify --latest passes" restore verify --latest --identity "$T/identity.txt"
check "restore --latest passes" restore restore --latest --identity "$T/identity.txt" --dest "$T/restored"
check "restored notes.txt matches" cmp -s "$SRC/share/notes.txt" "$T/restored/vol_share_seblo/share/notes.txt"
check "restored binary matches" cmp -s "$SRC/share/photos/img.bin" "$T/restored/vol_share_seblo/share/photos/img.bin"
check "excluded folder not restored" [ ! -e "$T/restored/vol_share_seblo/share/read-only-archive" ]
check "excluded .DS_Store not restored" [ ! -e "$T/restored/vol_share_seblo/share/.DS_Store" ]
check "restore refuses non-empty dest" bash -c "! '$ROOT/s3-restore.sh' restore --latest --identity '$T/identity.txt' --dest '$T/restored' --bucket test-bucket 2>/dev/null"

echo "2. Failure handling"
first_success=$(status_field last_success)
mkdir -p "$T/empty"
write_conf STANDARD "$T/empty"
check "empty source fails" bash -c "! '$ROOT/s3-backup.sh' --config '$T/backup.conf' 2>/dev/null"
check "status is failed" [ "$(status_field status)" = failed ]
check "last_success kept after failure" [ "$(status_field last_success)" = "$first_success" ]
write_conf STANDARD "$T/not-mounted"
check "missing source fails" bash -c "! '$ROOT/s3-backup.sh' --config '$T/backup.conf' 2>/dev/null"
write_conf STANDARD
check "AWS failure fails (no retries wait in test)" bash -c "FAKE_AWS_FAIL=1 S3_BACKUP_RETRY_DELAY=0 '$ROOT/s3-backup.sh' --config '$T/backup.conf' >/dev/null 2>&1; [ \$? -eq 1 ]"
check "status is failed after AWS error" [ "$(status_field status)" = failed ]
check "work dir cleaned after failure" [ -z "$(ls -A "$T/state/work")" ]
check "status names the upload failure" grep -q 'upload of archive failed' "$T/state/status/status.json"
rm -f "$T/failed-once"
check "a failed streamed upload is retried and succeeds" bash -c "FAKE_AWS_STREAM_FAIL_FIRST='$T/failed-once' S3_BACKUP_RETRY_DELAY=0 '$ROOT/s3-backup.sh' --config '$T/backup.conf' >/dev/null 2>&1"
check "status is ok after the retry" [ "$(status_field status)" = ok ]

echo "3. Locking"
exec 8>"$T/state/lock"
python3 -c 'import fcntl; fcntl.flock(8, fcntl.LOCK_EX)'
check "second run exits 75 while locked" bash -c "'$ROOT/s3-backup.sh' --config '$T/backup.conf' >/dev/null 2>&1; [ \$? -eq 75 ]"
exec 8>&-

echo "4. File count drop warning"
mkdir -p "$SRC/share/many"; for i in $(seq 1 40); do echo "$i" > "$SRC/share/many/f$i"; done
check "baseline backup ok" backup
rm -rf "$SRC/share/many"
check "backup after mass deletion still uploads" backup
check "status is warning" [ "$(status_field status)" = warning ]

echo "5. DEEP_ARCHIVE thaw flow"
rm -rf "$T/s3/backups"
write_conf DEEP_ARCHIVE
check "deep archive backup ok" backup
check "first restore requests thaw and exits 3" bash -c "'$ROOT/s3-restore.sh' verify --latest --identity '$T/identity.txt' --bucket test-bucket >/dev/null 2>&1; [ \$? -eq 3 ]"
check "thaw marker set" [ -n "$(find "$T/s3" -name '*.thawing')" ]
check "in-progress re-run also exits 3" bash -c "'$ROOT/s3-restore.sh' verify --latest --identity '$T/identity.txt' --bucket test-bucket >/dev/null 2>&1; [ \$? -eq 3 ]"
find "$T/s3" -name '*.thawing' | while read -r f; do mv "$f" "${f%.thawing}.thawed"; done
check "after thaw, verify passes" restore verify --latest --identity "$T/identity.txt"

echo "6. Tamper detection"
arch=$(find "$T/s3" -name '*.tar.zst.age' | head -1)
printf 'x' >> "$arch"
check "SHA mismatch is rejected" bash -c "! '$ROOT/s3-restore.sh' verify --latest --identity '$T/identity.txt' --bucket test-bucket >/dev/null 2>&1"

echo "7. Dry run"
rm -rf "$T/s3/backups"; write_conf STANDARD
check "dry run exits 0" bash -c "'$ROOT/s3-backup.sh' --config '$T/backup.conf' --dry-run >/dev/null 2>&1"
check "dry run uploads nothing" [ ! -d "$T/s3/backups" ]

echo "8. age version / key checks"
rm -rf "$T/s3/backups"
write_conf STANDARD "$SRC" age1pq1testrecipient
check "old age + post-quantum key fails" bash -c "FAKE_AGE_OLD=1 '$ROOT/s3-backup.sh' --config '$T/backup.conf' >/dev/null 2>&1; [ \$? -eq 1 ]"
check "status names the age 1.3 requirement" grep -q 'needs age 1.3 or later' "$T/state/status/status.json"
check "it failed before archiving (no upload, work dir empty)" bash -c "[ ! -d '$T/s3/backups' ] && [ -z \"\$(ls -A '$T/state/work' 2>/dev/null)\" ]"
check "new age + post-quantum key works" backup
write_conf STANDARD "$SRC" age1invalid
check "bad recipient fails with age's message" bash -c "'$ROOT/s3-backup.sh' --config '$T/backup.conf' >/dev/null 2>&1; grep -q 'malformed recipient' '$T/state/status/status.json'"
write_conf STANDARD
check "backup with classic key ok" backup
check "restore: old age + post-quantum identity fails early" bash -c "FAKE_AGE_OLD=1 '$ROOT/s3-restore.sh' verify --latest --identity '$T/identity-pq.txt' --bucket test-bucket 2>&1 | grep -q 'cannot read the key'"
echo "not a key" > "$T/identity-bad.txt"
check "restore: malformed identity fails early" bash -c "! '$ROOT/s3-restore.sh' verify --latest --identity '$T/identity-bad.txt' --bucket test-bucket >/dev/null 2>&1"
printf 'age-encryption.org/v1\\n-> scrypt xyz\\n' > "$T/identity-pass.txt"
check "restore: passphrase-protected identity skips the check" bash -c "'$ROOT/s3-restore.sh' verify --latest --identity '$T/identity-pass.txt' --bucket test-bucket 2>&1 | grep -q 'SHA-256 OK'"
check "restore: classic identity still verifies" restore verify --latest --identity "$T/identity.txt"

echo "9. Streaming pipeline"
rm -rf "$T/s3/backups"; write_conf STANDARD
check "nothing big is written to disk while uploading" bash -c "FAKE_AWS_PROBE='$T/probe.txt' '$ROOT/s3-backup.sh' --config '$T/backup.conf' >/dev/null 2>&1 && [ -f '$T/probe.txt' ] && [ ! -s '$T/probe.txt' ]"
check "file count recorded from the in-stream check" grep -q '"file_count": [1-9]' "$(find "$T/s3/backups" -name '*.manifest.json' | head -1)"
check "single-pass archive restores intact" bash -c "rm -rf '$T/restored2' && '$ROOT/s3-restore.sh' restore --latest --identity '$T/identity.txt' --dest '$T/restored2' --bucket test-bucket >/dev/null 2>&1 && cmp -s '$SRC/share/photos/img.bin' '$T/restored2/vol_share_seblo/share/photos/img.bin'"
rm -rf "$T/s3/backups"
check "corrupt compressed stream is caught" bash -c "FAKE_ZSTD_TRUNCATE=1 '$ROOT/s3-backup.sh' --config '$T/backup.conf' >/dev/null 2>&1; [ \$? -eq 1 ]"
check "status explains the archive check failed" grep -q 'archive check failed' "$T/state/status/status.json"
check "no manifest after a corrupt stream" [ -z "$(find "$T/s3" -name '*.manifest.json' 2>/dev/null)" ]
check "list marks it incomplete" bash -c "'$ROOT/s3-restore.sh' list --bucket test-bucket 2>&1 | grep -q incomplete"
check "verify --latest refuses when only incomplete archives exist" bash -c "! '$ROOT/s3-restore.sh' verify --latest --identity '$T/identity.txt' --bucket test-bucket >/dev/null 2>&1"
check "verify --key of an incomplete archive explains why" bash -c "'$ROOT/s3-restore.sh' verify --key \"\$(cd '$T/s3' && find backups -name '*.tar.zst.age' | head -1)\" --identity '$T/identity.txt' --bucket test-bucket 2>&1 | grep -q 'no manifest'"
check "good backup after a bad one" backup
sleep 1
FAKE_ZSTD_TRUNCATE=1 "$ROOT/s3-backup.sh" --config "$T/backup.conf" >/dev/null 2>&1
check "--latest skips a newer incomplete archive" restore verify --latest --identity "$T/identity.txt"
check "age failing mid-stream is caught" bash -c "FAKE_AGE_FAIL=1 '$ROOT/s3-backup.sh' --config '$T/backup.conf' >/dev/null 2>&1; [ \$? -eq 1 ] && grep -q 'age failed' '$T/state/status/status.json'"
check "work dir clean after pipeline failures" [ -z "$(ls -A "$T/state/work")" ]
mkdir -p "$T/state/work/run.leftover"; head -c 100000 /dev/urandom > "$T/state/work/run.leftover/archive.tar.zst"
check "leftovers from a killed run are removed" bash -c "'$ROOT/s3-backup.sh' --config '$T/backup.conf' >/dev/null 2>&1 && [ ! -e '$T/state/work/run.leftover' ]"

echo "10. Runs that are killed still show as failed"
write_conf STANDARD
check "baseline ok" backup
# A run killed with SIGKILL (OOM, power cut) leaves status "running".
sed -i.bak 's/"status": "ok"/"status": "running"/' "$T/state/status/status.json"
check "--mark-interrupted (systemd, OOM) marks it failed" bash -c "SERVICE_RESULT=oom-kill EXIT_CODE=killed EXIT_STATUS=KILL '$ROOT/s3-backup.sh' --config '$T/backup.conf' --mark-interrupted 2>/dev/null"
check "status is failed" [ "$(status_field status)" = failed ]
check "message says memory" grep -q 'too much memory' "$T/state/status/status.json"
check "last good backup kept" [ -n "$(status_field last_success)" ]
sed -i.bak 's/"status": "failed"/"status": "running"/' "$T/state/status/status.json"
check "--mark-interrupted boot marks it failed" bash -c "'$ROOT/s3-backup.sh' --config '$T/backup.conf' --mark-interrupted boot 2>/dev/null && grep -q 'server restarted' '$T/state/status/status.json'"
check "backup again ok" backup
check "--mark-interrupted leaves a finished run alone" bash -c "SERVICE_RESULT=success '$ROOT/s3-backup.sh' --config '$T/backup.conf' --mark-interrupted 2>/dev/null && grep -q '\"status\": \"ok\"' '$T/state/status/status.json'"
sed -i.bak 's/"status": "ok"/"status": "running"/' "$T/state/status/status.json"
python3 -c 'import fcntl, sys, time; f = open(sys.argv[1], "w"); fcntl.flock(f, fcntl.LOCK_EX); time.sleep(30)' "$T/state/lock" &
lpid=$!; sleep 0.5
check "--mark-interrupted leaves a run that holds the lock alone" bash -c "'$ROOT/s3-backup.sh' --config '$T/backup.conf' --mark-interrupted boot 2>/dev/null; grep -q '\"status\": \"running\"' '$T/state/status/status.json'"
kill "$lpid"; wait "$lpid" 2>/dev/null
# SIGTERM (systemctl stop, shutdown) mid-run: the script reports it itself.
cat > "$T/bin/slowtar" <<'EOF'
#!/usr/bin/env bash
sleep 5; exec tar "$@"
EOF
chmod +x "$T/bin/slowtar"
mkdir -p "$T/slowbin"; ln -sf "$T/bin/slowtar" "$T/slowbin/tar"
PATH="$T/slowbin:$PATH" "$ROOT/s3-backup.sh" --config "$T/backup.conf" >/dev/null 2>&1 &
bpid=$!
for _ in $(seq 1 50); do compgen -G "$T/state/work/run.*/verify.fifo" >/dev/null && break; sleep 0.1; done
pkill -TERM -P "$bpid" 2>/dev/null; kill -TERM "$bpid" 2>/dev/null
wait "$bpid"; rc=$?
check "SIGTERM mid-run exits 1" [ "$rc" -eq 1 ]
check "SIGTERM mid-run is reported as failed" grep -q 'interrupted by SIGTERM' "$T/state/status/status.json"
# systemd would now kill whatever is left in the unit's cgroup; do the same.
for _ in $(seq 1 30); do
  holders=$(lsof -t "$T/state/lock" 2>/dev/null) || break
  [[ -n "$holders" ]] || break
  kill $holders 2>/dev/null; sleep 0.2
done
check "--mark-interrupted then names the real cause (timeout)" bash -c "SERVICE_RESULT=timeout '$ROOT/s3-backup.sh' --config '$T/backup.conf' --mark-interrupted 2>/dev/null && grep -q 'TimeoutStartSec' '$T/state/status/status.json'"

echo
echo "passed: $PASS  failed: $FAIL"
if (( FAIL )); then echo "--- last log ---"; tail -n 30 "$T/out.log"; exit 1; fi
