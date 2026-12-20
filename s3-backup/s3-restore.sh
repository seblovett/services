#!/usr/bin/env bash
# s3-restore.sh - list, test and restore backups made by s3-backup.sh.
#
#   s3-restore.sh list    [--prefix backups/]
#   s3-restore.sh verify  (--latest | --key KEY) --identity FILE
#   s3-restore.sh restore (--latest | --key KEY) --identity FILE --dest DIR
#
# Common options:
#   --bucket NAME       (or env S3_BACKUP_BUCKET)
#   --region REGION     (or env AWS_REGION, default eu-west-2)
#   --profile NAME      AWS profile holding the RESTORE user's keys
#                       (or env AWS_PROFILE / AWS_ACCESS_KEY_ID etc.)
#   --host LABEL        only consider backups from this HOST_LABEL
#   --work DIR          where to download the archive (default: a temp dir)
#   --tier TIER         Glacier retrieval tier: Bulk (default) or Standard
#   --wait              if the archive is in Glacier, keep polling until it
#                       is thawed instead of exiting (can take up to 48h)
#
# verify  downloads, checks the SHA-256, decrypts and reads every entry, but
#         writes nothing - use it to test your backups regularly.
# restore extracts into --dest, which must be empty or not exist yet. It never
#         overwrites live data: move the restored folder into place yourself.
#
# --identity is your age PRIVATE key file (from the password manager). It may
# be passphrase-protected; age will prompt. Delete it from disk afterwards.
#
# Exit codes: 0 ok, 1 error, 2 usage, 3 thaw requested / in progress (re-run later).

set -Eeuo pipefail
umask 077

log() { printf '%s [s3-restore] %s\n' "$(date -u +%FT%TZ)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }
usage() { sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'; }

[[ $# -ge 1 ]] || { usage >&2; exit 2; }
CMD=$1; shift
case "$CMD" in list|verify|restore) ;; -h|--help) usage; exit 0 ;; *) usage >&2; exit 2 ;; esac

BUCKET="${S3_BACKUP_BUCKET:-}"
REGION="${AWS_REGION:-eu-west-2}"
PREFIX="backups/"
HOST_FILTER=""
KEY=""
LATEST=0
IDENTITY=""
DEST=""
WORK=""
TIER="Bulk"
WAIT=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bucket) BUCKET=${2:?}; shift 2 ;;
    --region) REGION=${2:?}; shift 2 ;;
    --profile) export AWS_PROFILE=${2:?}; shift 2 ;;
    --prefix) PREFIX=${2:?}; shift 2 ;;
    --host) HOST_FILTER=${2:?}; shift 2 ;;
    --key) KEY=${2:?}; shift 2 ;;
    --latest) LATEST=1; shift ;;
    --identity) IDENTITY=${2:?}; shift 2 ;;
    --dest) DEST=${2:?}; shift 2 ;;
    --work) WORK=${2:?}; shift 2 ;;
    --tier) TIER=${2:?}; shift 2 ;;
    --wait) WAIT=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

[[ -n "$BUCKET" ]] || { echo "--bucket (or S3_BACKUP_BUCKET) is required" >&2; exit 2; }
export AWS_REGION="$REGION" AWS_DEFAULT_REGION="$REGION" AWS_PAGER=""
export AWS_RETRY_MODE="${AWS_RETRY_MODE:-adaptive}" AWS_MAX_ATTEMPTS="${AWS_MAX_ATTEMPTS:-10}"

need=(aws)
[[ "$CMD" != list ]] && need+=(age zstd tar)
for c in "${need[@]}"; do command -v "$c" >/dev/null 2>&1 || die "required command not found: $c"; done

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" | awk '{print $1}'; fi
}

# Prints "LastModified<TAB>Size<TAB>StorageClass<TAB>Key<TAB>complete|incomplete"
# for each archive, oldest first. An archive is complete when its manifest
# exists: s3-backup.sh uploads the manifest last, and only if every check
# passed. Archives are streamed straight to S3, so one whose run failed
# part-way can exist without a manifest; never pick it by default. (Archives
# outside backups/, e.g. the one-off archive/ uploads, have no manifest.)
list_archives() {
  local prefix=$PREFIX
  [[ -n "$HOST_FILTER" ]] && prefix="${PREFIX%/}/${HOST_FILTER}/"
  aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "$prefix" \
    --query "Contents[?ends_with(Key, '.tar.zst.age') || ends_with(Key, '.manifest.json')].[LastModified, Size, StorageClass, Key]" \
    --output text | grep -v '^None$' | awk -F'\t' '
      $4 ~ /\.manifest\.json$/ { m = $4; sub(/\.manifest\.json$/, "", m); has[m] = 1; next }
      { a[++n] = $0; k = $4; sub(/\.tar\.zst\.age$/, "", k); base[n] = k }
      END { for (i = 1; i <= n; i++) print a[i] "\t" (base[i] in has ? "complete" : "incomplete") }
    ' | sort || true
}

if [[ "$CMD" == list ]]; then
  out=$(list_archives)
  [[ -n "$out" ]] || { log "no archives found under s3://$BUCKET/$PREFIX"; exit 0; }
  printf '%-26s %12s  %-13s %-11s %s\n' "UPLOADED" "SIZE (MB)" "CLASS" "STATE" "KEY"
  while IFS=$'\t' read -r lm size class key state; do
    printf '%-26s %12s  %-13s %-11s %s\n' "$lm" "$(( size / 1048576 ))" "$class" "$state" "$key"
  done <<< "$out"
  if grep -q $'\tincomplete$' <<< "$out"; then
    log "'incomplete' = no manifest: that run failed after uploading (see its journal). --latest skips these."
  fi
  exit 0
fi

# --------------------------------------------------------------- choose key --
if (( LATEST )); then
  [[ -z "$KEY" ]] || { echo "use either --latest or --key, not both" >&2; exit 2; }
  KEY=$(list_archives | awk -F'\t' '$5 == "complete"' | tail -n 1 | cut -f4)
  [[ -n "$KEY" ]] || die "no complete archives (with a manifest) found under s3://$BUCKET/$PREFIX"
fi
[[ -n "$KEY" ]] || { echo "--latest or --key is required" >&2; exit 2; }
[[ -n "$IDENTITY" && -r "$IDENTITY" ]] || { echo "--identity must be a readable age key file" >&2; exit 2; }

# Check this age can read the key before downloading anything. Skipped for a
# passphrase-protected key file (age prompts for it later instead).
first_line=$(head -n 1 "$IDENTITY")
if [[ "$first_line" != age-encryption.org/* && "$first_line" != "-----BEGIN AGE ENCRYPTED FILE-----" ]] \
   && command -v age-keygen >/dev/null 2>&1; then
  if ! age-keygen -y "$IDENTITY" >/dev/null 2>&1; then
    die "age $(age --version 2>/dev/null || echo '(unknown version)') cannot read the key in $IDENTITY. A post-quantum key needs age 1.3 or later; otherwise check the file holds the full AGE-SECRET-KEY line."
  fi
fi
case "$TIER" in Bulk|Standard) ;; *) echo "--tier must be Bulk or Standard" >&2; exit 2 ;; esac

if [[ "$CMD" == restore ]]; then
  [[ -n "$DEST" ]] || { echo "--dest is required for restore" >&2; exit 2; }
  if [[ -e "$DEST" ]]; then
    [[ -d "$DEST" && -z "$(ls -A "$DEST")" ]] || die "--dest $DEST exists and is not empty; choose a new folder"
  fi
fi

log "selected s3://$BUCKET/$KEY"

# ------------------------------------------------------- thaw if in Glacier --
head_info() {
  aws s3api head-object --bucket "$BUCKET" --key "$KEY" \
    --query '[StorageClass, Restore, ContentLength, Metadata.sha256, Metadata.files]' --output text
}

while true; do
  info=$(head_info) || die "cannot read s3://$BUCKET/$KEY (wrong key, bucket or credentials?)"
  IFS=$'\t' read -r CLASS RESTORE SIZE EXPECTED_SHA EXPECTED_FILES <<< "$info"
  case "$CLASS" in
    GLACIER|DEEP_ARCHIVE)
      if [[ "$RESTORE" == *'ongoing-request="false"'* ]]; then
        log "archive is thawed and downloadable ($RESTORE)"
        break
      elif [[ "$RESTORE" == *'ongoing-request="true"'* ]]; then
        log "thaw in progress for this $CLASS object"
      else
        log "requesting $TIER thaw of $CLASS object (copy available for 7 days)"
        if ! err=$(aws s3api restore-object --bucket "$BUCKET" --key "$KEY" \
              --restore-request "{\"Days\":7,\"GlacierJobParameters\":{\"Tier\":\"$TIER\"}}" 2>&1); then
          [[ "$err" == *RestoreAlreadyInProgress* ]] || die "restore-object failed: $err"
        fi
        case "$CLASS:$TIER" in
          DEEP_ARCHIVE:Bulk) log "expect up to 48 hours" ;;
          DEEP_ARCHIVE:Standard) log "expect up to 12 hours" ;;
          GLACIER:Bulk) log "expect 5-12 hours" ;;
          GLACIER:Standard) log "expect 3-5 hours" ;;
        esac
      fi
      if (( ! WAIT )); then
        log "re-run this same command later (or add --wait to poll)"
        exit 3
      fi
      log "waiting 30 minutes before checking again"
      sleep 1800
      ;;
    *) break ;;  # STANDARD, STANDARD_IA, GLACIER_IR ("None" = STANDARD): readable now
  esac
done

# ----------------------------------------------------------------- download --
CLEAN_WORK=0
if [[ -z "$WORK" ]]; then WORK=$(mktemp -d); CLEAN_WORK=1; fi
mkdir -p "$WORK"
cleanup() { (( CLEAN_WORK )) && rm -rf "$WORK"; return 0; }
trap cleanup EXIT

file="$WORK/$(basename "$KEY")"
free_kb=$(df -Pk "$WORK" | awk 'NR==2 {print $4}')
(( free_kb * 1024 > SIZE )) || die "not enough space in $WORK for a $(( SIZE / 1048576 )) MB download"

log "downloading $(( SIZE / 1048576 )) MB to $WORK"
aws s3 cp "s3://$BUCKET/$KEY" "$file" --only-show-errors --no-progress

# ------------------------------------------------------------------- verify --
# Streamed archives carry no checksum in their metadata (it isn't known until
# the upload ends): the manifest has it, and the file count.
if [[ -z "$EXPECTED_SHA" || "$EXPECTED_SHA" == None ]]; then
  manifest_key="${KEY%.tar.zst.age}.manifest.json"
  log "reading checksum from $manifest_key"
  manifest_json=$(aws s3 cp "s3://$BUCKET/$manifest_key" - 2>/dev/null) \
    || die "no manifest for this archive: the backup run that made it did not finish its checks. Pick another (s3-restore.sh list)."
  EXPECTED_SHA=$(sed -n 's/.*"archive_sha256": *"\([0-9a-f]*\)".*/\1/p' <<< "$manifest_json")
  if [[ ! "$EXPECTED_FILES" =~ ^[0-9]+$ ]]; then
    EXPECTED_FILES=$(sed -n 's/.*"file_count": *\([0-9]*\).*/\1/p' <<< "$manifest_json")
  fi
fi
[[ "$EXPECTED_SHA" =~ ^[0-9a-f]{64}$ ]] || die "could not find the expected SHA-256 for this archive"
actual_sha=$(sha256_of "$file")
[[ "$actual_sha" == "$EXPECTED_SHA" ]] || die "SHA-256 mismatch: expected $EXPECTED_SHA, got $actual_sha"
log "SHA-256 OK ($actual_sha)"

# --------------------------------------------------- decrypt and extract ----
if [[ "$CMD" == verify ]]; then
  log "decrypting and reading every entry (nothing is written)"
  count=$(age -d -i "$IDENTITY" "$file" | zstd -dc | tar -tf - | wc -l | tr -d ' ')
else
  mkdir -p "$DEST"
  log "decrypting and extracting into $DEST"
  # --numeric-owner keeps the original UIDs/GIDs (container users) even on a
  # new machine whose /etc/passwd differs. Ownership is only kept when run as root.
  age -d -i "$IDENTITY" "$file" | zstd -dc | tar -xf - --numeric-owner -C "$DEST"
  count=$(find "$DEST" -mindepth 1 | wc -l | tr -d ' ')
fi

if [[ "$EXPECTED_FILES" =~ ^[0-9]+$ ]]; then
  if [[ "$CMD" == verify && "$count" != "$EXPECTED_FILES" ]]; then
    die "entry count $count does not match the $EXPECTED_FILES recorded at backup time"
  fi
  log "entries: $count (backup recorded $EXPECTED_FILES)"
else
  log "entries: $count"
fi

if [[ "$CMD" == verify ]]; then
  log "VERIFY OK: $KEY decrypts and reads back completely"
else
  log "RESTORE OK: $KEY extracted into $DEST"
  log "check the files, then stop the affected containers and move them into place"
fi
