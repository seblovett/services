#!/usr/bin/env bash
# s3-backup.sh - encrypted full backup of one folder to a write-only,
# Object-Locked S3 bucket.
#
#   s3-backup.sh [--config FILE] [--dry-run]
#   s3-backup.sh [--config FILE] --mark-interrupted [boot]
#
# Streams, in one pass: tar | zstd | age-encrypt to the public key | upload,
# with nothing written to disk. Alongside, a copy of the compressed stream is
# read back to prove the archive is complete, and the encrypted stream is
# hashed. The manifest (SHA-256, file count) is uploaded last and only if
# every check passed: it marks a backup as complete. Then status.json.
#
# --mark-interrupted: for systemd (ExecStopPost, and a unit at boot). If the
# status still says "running", the run was killed before it could report,
# so record it as failed.
#
# The server only ever holds the age PUBLIC key and upload-only AWS keys, so
# a compromised server can neither read nor delete existing backups.
#
# Exit codes: 0 ok, 1 failed, 2 bad usage/config, 75 another run in progress.

set -Eeuo pipefail
umask 077

CONFIG="/etc/s3-backup/backup.conf"
DRY_RUN=0
MARK_INTERRUPTED=""

usage() { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --config) CONFIG="${2:?--config needs a path}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    --mark-interrupted)
      MARK_INTERRUPTED=systemd; shift
      if [[ "${1:-}" == boot ]]; then MARK_INTERRUPTED=boot; shift; fi ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

log() { printf '%s [s3-backup] %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
die_config() { log "CONFIG ERROR: $*"; exit 2; }

json_escape() {
  local s=$1
  s=${s//\\/\\\\}; s=${s//\"/\\\"}; s=${s//$'\n'/\\n}; s=${s//$'\r'/}; s=${s//$'\t'/\\t}
  printf '%s' "$s"
}
# Emit a JSON string, or null for an empty value.
jstr() { if [[ -n "${1:-}" ]]; then printf '"%s"' "$(json_escape "$1")"; else printf 'null'; fi; }
# Emit a JSON number, or null.
jnum() { if [[ "${1:-}" =~ ^[0-9]+$ ]]; then printf '%s' "$1"; else printf 'null'; fi; }

# ---------------------------------------------------------------- config ----
[[ -r "$CONFIG" ]] || die_config "cannot read $CONFIG"
# shellcheck source=/dev/null
source "$CONFIG"

: "${ZSTD_LEVEL:=10}"
: "${STORAGE_CLASS:=STANDARD}"
: "${WORK_DIR:=/var/lib/s3-backup/work}"
: "${STATUS_DIR:=/var/lib/s3-backup/status}"
: "${STATE_DIR:=$(dirname "$STATUS_DIR")}"
: "${S3_MAX_CONCURRENT_REQUESTS:=2}"
: "${UPLOAD_ATTEMPTS:=2}"
[[ -n "${EXCLUDES+x}" ]] || EXCLUDES=()

for v in SOURCE_DIR HOST_LABEL BUCKET AWS_REGION AGE_RECIPIENT; do
  [[ -n "${!v:-}" ]] || die_config "$v is not set"
done
[[ "$AGE_RECIPIENT" == age1* ]] || die_config "AGE_RECIPIENT must be an age public key (age1...)"
[[ "$HOST_LABEL" =~ ^[A-Za-z0-9._-]+$ ]] || die_config "HOST_LABEL may only contain A-Z a-z 0-9 . _ -"
[[ "$ZSTD_LEVEL" =~ ^[0-9]+$ ]] || die_config "ZSTD_LEVEL must be a number"
[[ "$S3_MAX_CONCURRENT_REQUESTS" =~ ^[1-9][0-9]*$ ]] || die_config "S3_MAX_CONCURRENT_REQUESTS must be a number"
[[ "$UPLOAD_ATTEMPTS" =~ ^[1-9][0-9]*$ ]] || die_config "UPLOAD_ATTEMPTS must be a number"
case "$STORAGE_CLASS" in
  STANDARD|STANDARD_IA|GLACIER|DEEP_ARCHIVE|GLACIER_IR) ;;
  *) die_config "unsupported STORAGE_CLASS $STORAGE_CLASS" ;;
esac
SOURCE_DIR="${SOURCE_DIR%/}"
case "${WORK_DIR%/}/" in
  "$SOURCE_DIR"/*) die_config "WORK_DIR must not be inside SOURCE_DIR" ;;
esac

export AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"
[[ -n "${AWS_SHARED_CREDENTIALS_FILE:-}" ]] && export AWS_SHARED_CREDENTIALS_FILE
[[ -n "${AWS_PROFILE:-}" ]] && export AWS_PROFILE
# Retry transient network/S3 errors inside the CLI as well as our own loop.
export AWS_RETRY_MODE="${AWS_RETRY_MODE:-adaptive}" AWS_MAX_ATTEMPTS="${AWS_MAX_ATTEMPTS:-10}"
export AWS_PAGER=""

mkdir -p "$WORK_DIR" "$STATUS_DIR" "$STATE_DIR"
chmod 755 "$STATUS_DIR"   # the status web container must be able to read it

STATUS_FILE="$STATUS_DIR/status.json"
STATE_FILE="$STATE_DIR/last_success.state"
START_EPOCH=$(date +%s)
START_ISO=$(date -u +%FT%TZ)

# ------------------------------------------------------------ last state ----
LAST_SUCCESS_ISO="" LAST_SUCCESS_EPOCH="" LAST_SIZE="" LAST_DURATION="" LAST_KEY="" LAST_FILE_COUNT=""
if [[ -r "$STATE_FILE" ]]; then
  while IFS='=' read -r k val; do
    case "$k" in
      LAST_SUCCESS_ISO|LAST_SUCCESS_EPOCH|LAST_SIZE|LAST_DURATION|LAST_KEY|LAST_FILE_COUNT)
        printf -v "$k" '%s' "$val" ;;
    esac
  done < "$STATE_FILE"
fi

# status.json is what Homepage shows. Always written atomically.
write_status() {
  local status=$1 message=$2 tmp
  tmp=$(mktemp "$STATUS_DIR/.status.XXXXXX")
  {
    printf '{\n'
    printf '  "status": %s,\n' "$(jstr "$status")"
    printf '  "message": %s,\n' "$(jstr "$message")"
    printf '  "host": %s,\n' "$(jstr "$HOST_LABEL")"
    printf '  "storage_class": %s,\n' "$(jstr "$STORAGE_CLASS")"
    printf '  "last_run": %s,\n' "$(jstr "$START_ISO")"
    printf '  "last_success": %s,\n' "$(jstr "$LAST_SUCCESS_ISO")"
    printf '  "last_success_epoch": %s,\n' "$(jnum "$LAST_SUCCESS_EPOCH")"
    printf '  "last_size_bytes": %s,\n' "$(jnum "$LAST_SIZE")"
    printf '  "last_duration_seconds": %s,\n' "$(jnum "$LAST_DURATION")"
    printf '  "last_file_count": %s,\n' "$(jnum "$LAST_FILE_COUNT")"
    printf '  "last_key": %s\n' "$(jstr "$LAST_KEY")"
    printf '}\n'
  } > "$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$STATUS_FILE"
}

RUN_DIR=""
cleanup() { [[ -n "$RUN_DIR" && -d "$RUN_DIR" ]] && rm -rf "${RUN_DIR:?}"; return 0; }

on_error() {
  local line=$1 cmd=$2 rc=$3
  trap - ERR
  log "FAILED (exit $rc) at line $line: $cmd"
  write_status "failed" "Backup failed (exit $rc) at line $line: $cmd" || true
  cleanup
  exit 1
}
fail() {
  trap - ERR
  log "FAILED: $*"
  write_status "failed" "$*" || true
  cleanup
  exit 1
}

# ------------------------------------------------- --mark-interrupted ----
# A run that is killed (out of memory, timeout, reboot, power cut) never gets
# to write "failed" itself, so Homepage would keep showing "Running" or the
# previous result. systemd calls this afterwards to set the record straight.
if [[ -n "$MARK_INTERRUPTED" ]]; then
  exec 9>"$STATE_DIR/lock"
  flock -n 9 || exit 0                                        # a run is in progress
  [[ -r "$STATUS_FILE" ]] || exit 0
  if ! grep -q '"status": *"running"' "$STATUS_FILE"; then
    # It reported itself. But when systemd stops the run for memory or time,
    # the script only sees the SIGTERM: replace that with the real cause.
    case "${SERVICE_RESULT:-}" in oom-kill|timeout) ;; *) exit 0 ;; esac
    grep -q 'interrupted by SIGTERM' "$STATUS_FILE" || exit 0
  fi
  prev_run=$(sed -n 's/.*"last_run": *"\([^"]*\)".*/\1/p' "$STATUS_FILE")
  [[ -n "$prev_run" ]] && START_ISO=$prev_run
  if [[ "$MARK_INTERRUPTED" == boot ]]; then
    why="the server restarted while it was running"
  else
    case "${SERVICE_RESULT:-}" in
      oom-kill) why="it was killed for using too much memory (MemoryMax in s3-backup.service)" ;;
      timeout) why="it ran longer than TimeoutStartSec and was stopped" ;;
      signal|core-dump) why="it was killed (signal ${EXIT_STATUS:-unknown})" ;;
      *) why="it stopped without reporting (systemd: ${SERVICE_RESULT:-unknown} ${EXIT_CODE:-} ${EXIT_STATUS:-})" ;;
    esac
  fi
  log "the run started $START_ISO did not finish: $why"
  write_status "failed" "Backup started $START_ISO did not finish: $why. See journalctl -u s3-backup."
  exit 0
fi

# ------------------------------------------------------------------ lock ----
exec 9>"$STATE_DIR/lock"
if ! flock -n 9; then
  log "another backup is already running; exiting"
  exit 75
fi

trap 'on_error "$LINENO" "$BASH_COMMAND" "$?"' ERR
trap cleanup EXIT
# The ERR trap doesn't fire on signals: a stop or shutdown must still report.
trap 'fail "Backup interrupted by SIGTERM (service stopped or server shutting down)"' TERM
trap 'fail "Backup interrupted by SIGINT"' INT
trap 'fail "Backup interrupted by SIGHUP"' HUP

# --------------------------------------------------------------- checks ----
for c in tar zstd age aws sha256sum flock df du; do
  command -v "$c" >/dev/null 2>&1 || fail "required command not found: $c"
done
aws_ver=$(aws --version 2>&1 || true)
[[ "$aws_ver" == aws-cli/2.* ]] || fail "AWS CLI v2 is required (found: ${aws_ver:-none})"

# Prove this age can encrypt to the recipient before spending time on the
# archive. Catches typos and keys this age version doesn't understand.
if ! age_err=$(printf 'test' | age -r "$AGE_RECIPIENT" 2>&1 >/dev/null); then
  age_ver=$(age --version 2>/dev/null || echo unknown)
  if [[ "$AGE_RECIPIENT" == age1pq1* ]]; then
    fail "AGE_RECIPIENT is a post-quantum key, which needs age 1.3 or later (installed: $age_ver). See s3-backup/README.md step 4."
  fi
  fail "age cannot encrypt to AGE_RECIPIENT (age $age_ver): ${age_err//$'\n'/ }"
fi

[[ -d "$SOURCE_DIR" ]] || fail "SOURCE_DIR $SOURCE_DIR does not exist (is the disk mounted?)"
[[ -r "$SOURCE_DIR" && -x "$SOURCE_DIR" ]] || fail "SOURCE_DIR $SOURCE_DIR is not readable"
if [[ -z "$(ls -A "$SOURCE_DIR")" ]]; then
  fail "SOURCE_DIR $SOURCE_DIR is empty - refusing to back up nothing (is the disk mounted?)"
fi

write_status "running" "Backup started $START_ISO"

# Remove leftovers from a run that was killed (we hold the lock, so safe).
rm -rf "${WORK_DIR:?}"/run.* 2>/dev/null || true
RUN_DIR=$(mktemp -d "$WORK_DIR/run.XXXXXX")

src_parent=$(dirname "$SOURCE_DIR")
src_name=$(basename "$SOURCE_DIR")
ts=$(date -u +%Y%m%dT%H%M%SZ)
base="backups/${HOST_LABEL}/${ts}_${src_name}"
archive_key="${base}.tar.zst.age"
manifest_key="${base}.manifest.json"
manifest="$RUN_DIR/manifest.json"

# Keep the AWS CLI's memory small and predictable. An upload from stdin holds
# at most 10 parts of multipart_chunksize in memory (10 x 8 MB = 80 MB), with
# S3_MAX_CONCURRENT_REQUESTS of them in flight. 8 MB parts allow archives up
# to ~80 GB (S3's 10,000-part limit). The classic transfer client is used
# because the CRT one sizes its buffers for large EC2 instances.
if [[ -z "${AWS_CONFIG_FILE:-}" ]]; then
  section="profile ${AWS_PROFILE:-}"
  [[ -z "${AWS_PROFILE:-}" ]] && section="default"
  cat > "$RUN_DIR/aws-config" <<EOF
[$section]
s3 =
  max_concurrent_requests = $S3_MAX_CONCURRENT_REQUESTS
  max_queue_size = 10
  multipart_chunksize = 8MB
  preferred_transfer_client = classic
EOF
  export AWS_CONFIG_FILE="$RUN_DIR/aws-config"
fi

tar_args=(-C "$src_parent" -cf -)
for ex in "${EXCLUDES[@]}"; do tar_args+=("--exclude=$ex"); done
tar_args+=("$src_name")

# The end of the pipeline: S3, or nowhere for a dry run.
sink() {
  if (( DRY_RUN )); then cat > /dev/null; return; fi
  aws s3 cp - "s3://$BUCKET/$archive_key" --storage-class "$STORAGE_CLASS" \
    --only-show-errors --no-progress
}

# One pass, nothing written to disk:
#   tar | zstd | tee(->check) | age | tee(->sha256, ->size) | aws s3 cp -
# The check decompresses the exact compressed bytes being encrypted and lists
# every entry. zstd runs single-threaded to keep its memory to ~40 MB.
run_pipeline() {
  rm -f "${RUN_DIR:?}"/*.fifo "${RUN_DIR:?}"/*.out "${RUN_DIR:?}"/verify.*
  mkfifo "$RUN_DIR/verify.fifo" "$RUN_DIR/hash.fifo" "$RUN_DIR/size.fifo"
  # These subshells inherit the traps; they must only report, never run
  # on_error/cleanup themselves (that would delete RUN_DIR mid-run).
  ( trap - ERR EXIT TERM INT HUP; set +e
    zstd -dc < "$RUN_DIR/verify.fifo" | tar -tf - | wc -l | tr -d ' ' > "$RUN_DIR/verify.count"
    echo "${PIPESTATUS[0]} ${PIPESTATUS[1]}" > "$RUN_DIR/verify.rc" ) &
  local p1=$!
  ( trap - ERR EXIT TERM INT HUP
    sha256sum < "$RUN_DIR/hash.fifo" | awk '{print $1}' > "$RUN_DIR/sha.out" ) &
  local p2=$!
  ( trap - ERR EXIT TERM INT HUP
    wc -c < "$RUN_DIR/size.fifo" | tr -d ' ' > "$RUN_DIR/size.out" ) &
  local p3=$!

  tar "${tar_args[@]}" | zstd -q -T1 "-$ZSTD_LEVEL" -c | tee "$RUN_DIR/verify.fifo" \
    | age -r "$AGE_RECIPIENT" | tee "$RUN_DIR/hash.fifo" "$RUN_DIR/size.fifo" | sink
  rcs=("${PIPESTATUS[@]}")
  wait "$p1" "$p2" "$p3" || true
}

# ------------------------------------------------------------- archive ----
if (( DRY_RUN )); then
  log "DRY RUN: archiving $SOURCE_DIR (excluding ${#EXCLUDES[@]} pattern(s)); output is discarded"
else
  log "streaming $SOURCE_DIR (excluding ${#EXCLUDES[@]} pattern(s)) to s3://$BUCKET/$archive_key as $STORAGE_CLASS"
fi

# Run without the ERR trap so we can judge each exit code: GNU tar exits 1
# when a file changed while being read - a warning, not fatal.
attempt=1
while :; do
  trap - ERR
  set +e
  run_pipeline 9>&-   # children don't inherit the lock: only this script holds it
  set -e
  trap 'on_error "$LINENO" "$BASH_COMMAND" "$?"' ERR
  tar_rc=${rcs[0]} zstd_rc=${rcs[1]} tee_rc=${rcs[2]} age_rc=${rcs[3]} tee2_rc=${rcs[4]} up_rc=${rcs[5]}
  (( up_rc == 0 )) && break
  # If the upload dies, everything before it dies of a broken pipe, so this
  # is checked first. A retry re-makes the whole stream (nothing is kept on
  # disk). The failed multipart upload is aborted by the CLI, or by the
  # bucket's lifecycle rule after 7 days.
  log "upload failed (aws exit $up_rc, attempt $attempt/$UPLOAD_ATTEMPTS)"
  (( attempt < UPLOAD_ATTEMPTS )) \
    || fail "upload of archive failed (aws exit $up_rc) after $UPLOAD_ATTEMPTS attempt(s); see journalctl -u s3-backup"
  sleep $(( attempt * ${S3_BACKUP_RETRY_DELAY:-300} ))
  attempt=$(( attempt + 1 ))
done

# From here on the archive object is already in S3. If a check below fails,
# no manifest is uploaded, so s3-restore.sh treats it as incomplete and
# skips it; the lifecycle rule expires it like any other backup.
read -r vzstd_rc vtar_rc < "$RUN_DIR/verify.rc" || fail "archive check did not run"
file_count=$(cat "$RUN_DIR/verify.count" 2>/dev/null || echo 0)
sha=$(cat "$RUN_DIR/sha.out" 2>/dev/null || true)
size=$(cat "$RUN_DIR/size.out" 2>/dev/null || true)

(( age_rc == 0 )) || fail "age failed (exit $age_rc)"
# Check the archive result before zstd/tee: if the checker rejects the stream,
# they then die of a broken pipe, which would hide the real cause.
(( vzstd_rc == 0 && vtar_rc == 0 )) \
  || fail "archive check failed: the compressed stream did not read back (check: zstd $vzstd_rc, tar $vtar_rc; writer: zstd $zstd_rc)"
(( zstd_rc == 0 )) || fail "zstd failed (exit $zstd_rc)"
(( tee_rc == 0 && tee2_rc == 0 )) || fail "tee failed (exit $tee_rc / $tee2_rc)"
[[ "$sha" =~ ^[0-9a-f]{64}$ ]] || fail "could not compute the archive's SHA-256"
[[ "$size" =~ ^[0-9]+$ ]] || fail "could not measure the archive's size"
WARNINGS=()
case "$tar_rc" in
  0) ;;
  1) WARNINGS+=("some files changed while being archived") ; log "WARNING: tar reported files changed during read" ;;
  *) fail "tar failed (exit $tar_rc)" ;;
esac

(( file_count > 0 )) || fail "archive check found no entries"
log "archive checked: $file_count entries, $size bytes, sha256 $sha"
if [[ "$LAST_FILE_COUNT" =~ ^[0-9]+$ ]] && (( LAST_FILE_COUNT > 0 )) && (( file_count * 2 < LAST_FILE_COUNT )); then
  WARNINGS+=("file count dropped from $LAST_FILE_COUNT to $file_count - check for data loss")
  log "WARNING: file count dropped from $LAST_FILE_COUNT to $file_count"
fi

{
  printf '{\n'
  printf '  "format": 1,\n'
  printf '  "host": %s,\n' "$(jstr "$HOST_LABEL")"
  printf '  "source_dir": %s,\n' "$(jstr "$SOURCE_DIR")"
  printf '  "created": %s,\n' "$(jstr "$START_ISO")"
  printf '  "archive_key": %s,\n' "$(jstr "$archive_key")"
  printf '  "archive_sha256": %s,\n' "$(jstr "$sha")"
  printf '  "archive_size_bytes": %s,\n' "$size"
  printf '  "file_count": %s,\n' "$file_count"
  printf '  "storage_class": %s,\n' "$(jstr "$STORAGE_CLASS")"
  printf '  "pipeline": "tar | zstd | age (streamed)",\n'
  printf '  "age_recipient": %s,\n' "$(jstr "$AGE_RECIPIENT")"
  printf '  "warnings": %s\n' "$(jstr "${WARNINGS[*]:-}")"
  printf '}\n'
} > "$manifest"

# ------------------------------------------------------- upload manifest ----
upload() {  # upload FILE KEY STORAGE_CLASS [extra aws args...]
  local file=$1 key=$2 class=$3; shift 3
  local attempt
  for attempt in 1 2 3; do
    if aws s3 cp "$file" "s3://$BUCKET/$key" \
         --storage-class "$class" --only-show-errors --no-progress "$@"; then
      return 0
    fi
    log "upload of $key failed (attempt $attempt/3)"
    (( attempt < 3 )) && sleep $(( attempt * ${S3_BACKUP_RETRY_DELAY:-60} ))
  done
  return 1
}

if (( DRY_RUN )); then
  log "DRY RUN: would upload s3://$BUCKET/$archive_key ($size bytes, sha256 $sha)"
else
  # The manifest is tiny; keep it in STANDARD so a restore can read it
  # without waiting for a Glacier thaw. Uploaded last = completion marker.
  upload "$manifest" "$manifest_key" STANDARD --content-type application/json \
    || fail "upload of manifest failed after 3 attempts"
fi

# ---------------------------------------------------------------- record ----
end_epoch=$(date +%s)
duration=$(( end_epoch - START_EPOCH ))

if (( DRY_RUN )); then
  log "dry run complete in ${duration}s; status not updated"
  write_status "dry-run" "Dry run OK at $(date -u +%FT%TZ) (no upload)"
  exit 0
fi

LAST_SUCCESS_ISO=$(date -u +%FT%TZ) LAST_SUCCESS_EPOCH=$end_epoch
LAST_SIZE=$size LAST_DURATION=$duration LAST_KEY=$archive_key LAST_FILE_COUNT=$file_count
state_tmp=$(mktemp "$STATE_DIR/.state.XXXXXX")
{
  echo "LAST_SUCCESS_ISO=$LAST_SUCCESS_ISO"
  echo "LAST_SUCCESS_EPOCH=$LAST_SUCCESS_EPOCH"
  echo "LAST_SIZE=$LAST_SIZE"
  echo "LAST_DURATION=$LAST_DURATION"
  echo "LAST_KEY=$LAST_KEY"
  echo "LAST_FILE_COUNT=$LAST_FILE_COUNT"
} > "$state_tmp"
mv -f "$state_tmp" "$STATE_FILE"

if (( ${#WARNINGS[@]} )); then
  write_status "warning" "Uploaded with warnings: $(IFS='; '; echo "${WARNINGS[*]}")"
else
  write_status "ok" "Uploaded $file_count files in ${duration}s"
fi
log "done: $archive_key ($size bytes, $file_count entries, ${duration}s)"
