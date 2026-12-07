#!/usr/bin/env bash
# print-key-qr.sh - make a printable paper backup of an age private key.
#
#   print-key-qr.sh [--label TEXT] [--out FILE.html] [--no-open] KEYFILE
#
# Builds a one-page HTML sheet with:
#   - a QR code of the AGE-SECRET-KEY line (high error correction), which is
#     decoded again and compared with the key before the page is written;
#   - the same key as text in groups of four, for typing in if the QR is damaged;
#   - a short fingerprint of the public key, so you can tell which key it is;
#   - restore instructions.
# Only the secret line is encoded: the public key is re-derived from it with
# `age-keygen -y`.
#
# By default the sheet goes in a private temp folder, opens in your browser for
# printing, and is deleted when you press Enter. With --out it is kept where
# you say (your responsibility to delete it).
#
# Needs: age-keygen, qrencode, zbarimg (brew install age qrencode zbar).

set -Eeuo pipefail
umask 077

LABEL="s3-backup disaster-recovery key"
OUT=""
OPEN=1
KEYFILE=""

usage() { sed -n '2,19p' "$0" | sed 's/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --label) LABEL=${2:?--label needs text}; shift 2 ;;
    --out) OUT=${2:?--out needs a path}; shift 2 ;;
    --no-open) OPEN=0; shift ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) [[ -z "$KEYFILE" ]] || { echo "Only one key file" >&2; exit 2; }; KEYFILE=$1; shift ;;
  esac
done
[[ -n "$KEYFILE" ]] || { usage >&2; exit 2; }

die() { echo "ERROR: $*" >&2; exit 1; }

for c in age-keygen qrencode zbarimg base64; do
  command -v "$c" >/dev/null 2>&1 || die "$c not found (brew install age qrencode zbar)"
done
[[ -r "$KEYFILE" ]] || die "cannot read $KEYFILE"

# --------------------------------------------------------------- the key ----
count=$(grep -c '^AGE-SECRET-KEY-' "$KEYFILE" || true)
[[ "$count" == 1 ]] || die "$KEYFILE must contain exactly one AGE-SECRET-KEY line (found ${count:-0}). Passphrase-protected key files aren't supported."
SECRET=$(grep '^AGE-SECRET-KEY-' "$KEYFILE" | tr -d '\r\n')
# Bech32 is upper-case letters, digits and the HRP's hyphens: safe to put in HTML.
[[ "$SECRET" =~ ^AGE-SECRET-KEY-[A-Z0-9-]+$ ]] || die "the AGE-SECRET-KEY line contains unexpected characters"

if ! RECIPIENT=$(age-keygen -y "$KEYFILE" 2>/dev/null); then
  err=$(age-keygen -y "$KEYFILE" 2>&1 >/dev/null | grep -v 'report unexpected' | tr '\n' ' ' || true)
  hint=""
  [[ "$SECRET" == AGE-SECRET-KEY-PQ-* ]] && hint=" Post-quantum keys need age 1.3+ (you have $(age --version 2>/dev/null || echo unknown))."
  die "age-keygen can't read this key: ${err:-invalid key}.${hint} If the key was typed in, check for a typo."
fi
RECIPIENT=$(printf '%s' "$RECIPIENT" | head -n 1)
FINGERPRINT="${RECIPIENT:0:16}…${RECIPIENT: -8}"
case "$SECRET" in
  AGE-SECRET-KEY-PQ-*) KIND="post-quantum (needs age 1.3 or later)" ;;
  *) KIND="X25519 (any age version)" ;;
esac

# ---------------------------------------------------------- QR + verify ----
WORK=$(mktemp -d)
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

png="$WORK/qr.png"
# Key goes in on stdin, never on a command line (visible to other processes).
printf '%s' "$SECRET" | qrencode -l H -s 12 -m 4 -t PNG -o "$png"

decoded=$(zbarimg --raw -q "$png" 2>/dev/null | tr -d '\r\n') || true
[[ "$decoded" == "$SECRET" ]] || die "QR self-check failed: the code did not decode back to the key"

qr_b64=$(base64 < "$png" | tr -d '\n')

# Text copy: the fixed prefix (up to and including the Bech32 "1" separator)
# on its own line, then the random part in groups of 4, 5 groups per line.
prefix="${SECRET%%1*}1"
data="${SECRET#"$prefix"}"
groups=()
for (( i=0; i<${#data}; i+=4 )); do groups+=("${data:i:4}"); done
text_rows="<tr><td class=\"n\">1</td><td>${prefix}</td></tr>"
row=2
for (( i=0; i<${#groups[@]}; i+=5 )); do
  text_rows+="<tr><td class=\"n\">${row}</td><td>${groups[*]:i:5}</td></tr>"
  row=$(( row + 1 ))
done

html_escape() {
  local s=$1
  s=${s//&/&amp;}; s=${s//</&lt;}; s=${s//>/&gt;}; s=${s//\"/&quot;}
  printf '%s' "$s"
}
label_html=$(html_escape "$LABEL")
created=$(date '+%Y-%m-%d')
key_created=$(sed -n 's/^# created: //p' "$KEYFILE" | head -n 1 | cut -c1-10)
key_created_html=$(html_escape "${key_created:-unknown}")
nchars=${#SECRET}

# ---------------------------------------------------------- write sheet ----
if [[ -n "$OUT" ]]; then
  sheet=$OUT
  mkdir -p "$(dirname "$sheet")"
else
  sheet="$WORK/age-key-paper-backup.html"
fi

cat > "$sheet" <<HTML
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Key paper backup</title>
<style>
  :root { --ink:#111; --muted:#555; --rule:#bbb; --warn:#8a1c1c; --bg:#fff; }
  @page { size: A4; margin: 14mm; }
  * { box-sizing: border-box; }
  body { margin: 0 auto; max-width: 182mm; padding: 16px; background: var(--bg); color: var(--ink);
         font: 11pt/1.45 -apple-system, "Segoe UI", Helvetica, Arial, sans-serif; }
  h1 { font-size: 17pt; margin: 0 0 2px; }
  .sub { color: var(--muted); margin: 0 0 14px; }
  .warn { border: 2px solid var(--warn); color: var(--warn); padding: 8px 12px; font-weight: 600; margin: 0 0 16px; }
  .top { display: flex; gap: 20px; align-items: flex-start; flex-wrap: wrap; }
  .qr { width: 70mm; max-width: 100%; height: auto; image-rendering: pixelated; border: 1px solid var(--rule); }
  dl { margin: 0; display: grid; grid-template-columns: max-content 1fr; gap: 4px 12px; flex: 1; min-width: 220px; }
  dt { color: var(--muted); }
  dd { margin: 0; overflow-wrap: anywhere; }
  .mono, table.key { font-family: "SF Mono", Menlo, Consolas, "DejaVu Sans Mono", monospace; }
  h2 { font-size: 12pt; margin: 18px 0 6px; border-bottom: 1px solid var(--rule); padding-bottom: 3px; }
  table.key { border-collapse: collapse; font-size: 14pt; letter-spacing: .04em; }
  table.key td { padding: 3px 10px 3px 0; white-space: pre; }
  table.key td.n { color: var(--muted); font-size: 10pt; text-align: right; padding-right: 14px; }
  ol { margin: 0; padding-left: 20px; }
  li { margin: 3px 0; }
  code { font-family: "SF Mono", Menlo, Consolas, monospace; font-size: 9.5pt; background: #f2f2f2; padding: 0 3px; overflow-wrap: anywhere; }
  .check { margin-top: 18px; display: flex; gap: 28px; color: var(--muted); font-size: 10pt; flex-wrap: wrap; }
  .screen-only { background: #fff6d6; border: 1px solid #e0c060; padding: 8px 12px; margin-bottom: 14px; font-size: 10pt; }
  @media print { .screen-only { display: none; } body { padding: 0; } }
</style>
</head>
<body>
<p class="screen-only">Print this page (⌘P / Ctrl+P), then close this tab. The file is deleted when you press Enter in the terminal.</p>
<h1>${label_html}</h1>
<p class="sub">age private key: paper backup</p>
<p class="warn">SECRET. Anyone with this sheet can decrypt every backup. Store it like cash or a passport, never with the server.</p>

<div class="top">
  <img class="qr" alt="QR code of the age private key" src="data:image/png;base64,${qr_b64}">
  <dl>
    <dt>Key type</dt><dd>${KIND}</dd>
    <dt>Key created</dt><dd>${key_created_html}</dd>
    <dt>Printed</dt><dd>${created}</dd>
    <dt>Public key</dt><dd class="mono">${FINGERPRINT}</dd>
    <dt>Length</dt><dd>${nchars} characters, one line</dd>
    <dt>QR check</dt><dd>Decoded and matched before printing</dd>
  </dl>
</div>

<h2>Key as text (if the QR code won't scan)</h2>
<table class="key">${text_rows}</table>
<p class="sub">Type it as <b>one line with no spaces</b>, starting <span class="mono">AGE-SECRET-KEY-</span>. Only upper-case letters, digits and hyphens; there is no letter B, I or O and no digit 1 after the first "1". A typo is caught by the key's built-in checksum.</p>

<h2>To restore</h2>
<ol>
  <li>On a trusted, offline-if-possible computer, scan the QR code into a file. A laptop with zbar: take a photo, then <code>zbarimg --raw -q photo.jpg &gt; key.txt</code>. Avoid phone apps that sync to the cloud. Or type the text above into <code>key.txt</code>.</li>
  <li><code>chmod 600 key.txt</code>, then check it: <code>age-keygen -y key.txt</code> must start and end like the public key above.</li>
  <li>Use it as the identity: <code>s3-restore.sh restore --latest --identity key.txt ...</code> (see <code>s3-backup/README.md</code>, Disaster recovery). Post-quantum keys need age 1.3 or later.</li>
  <li>Delete <code>key.txt</code> when finished.</li>
</ol>

<div class="check">
  <span>Stored at: ____________________________</span>
  <span>Test-restored on: ______________</span>
</div>
</body>
</html>
HTML
chmod 600 "$sheet"

echo "Key:         $KIND"
echo "Public key:  $FINGERPRINT"
echo "QR check:    OK (decoded and matched the key)"

if [[ -n "$OUT" ]]; then
  echo "Sheet:       $sheet"
  echo "This file contains your private key. Delete it after printing."
  trap - EXIT; cleanup
  if (( OPEN )); then
    if command -v open >/dev/null 2>&1; then open "$sheet"; else xdg-open "$sheet" >/dev/null 2>&1 || true; fi
  fi
  exit 0
fi

if (( ! OPEN )); then
  echo "--no-open without --out: nothing to show, sheet discarded."
  exit 0
fi

if command -v open >/dev/null 2>&1; then open "$sheet"; else xdg-open "$sheet" >/dev/null 2>&1 || true; fi
echo
echo "The sheet is open in your browser. Print it, close the tab, then press Enter"
echo "here to delete it. (Printer queues can keep a copy: use a printer you trust.)"
read -r _ || true
echo "Deleted."
