#!/usr/bin/env bash
# READ-ONLY drift check, version 3: compares a sandbox with a Git branch for
# manifest/package.xml and manifest/agentforce.xml.
#
# Why v3: a single big retrieve into a source-format project hits "EMFILE: too many open files"
# on macOS even with a high ulimit. v3 never retrieves into the project:
#   - the manifests are split into small batches,
#   - each batch is retrieved in METADATA format into its own empty folder (--target-metadata-dir),
#   - the same batch is converted from Git (sf project convert source) into metadata format,
#   - the two metadata folders are compared with diff.
# Nothing is changed in the sandbox (retrieve only) and your working folder is not touched
# (Git is read from a temporary worktree that is deleted at the end).
#
# Usage, from the repository root, logged in to the sandbox with its alias:
#   bash ~/Downloads/sandbox_drift_v3.sh [org alias, default hmk-agentforce] [branch, default qa]
# Optional: BATCH=200 (members per batch, default 250)
# v4: "*" types are expanded to their members (small batches), and ONLY=Type1,Type2 limits the run to some types,
#     e.g. ONLY=Bot,BotVersion,CustomObject,GenAiPlannerBundle BATCH=40 bash sandbox_drift_v4.sh hmk-qa qa
#
# Result: folder drift-<alias>/ in the repository root (local only, never committed):
#   summary.txt        counts per folder (metadata type), plus failed batches if any
#   changed.txt        M = different in sandbox, ?? = only in sandbox, -- = only in Git
#   diff.patch         line-by-line differences of the changed files (sandbox vs Git)
#   only-in-sandbox/   copies of files that exist only in the sandbox
#   missing.txt        files in Git that the sandbox did not return
#   failed-batches.txt batches whose retrieve or convert failed (only if any)
#   logs/              one log per batch
set -uo pipefail
ulimit -n "$(sysctl -n kern.maxfilesperproc 2>/dev/null || echo 65536)" 2>/dev/null || ulimit -n 65536 2>/dev/null || true
echo "Open-file limit for this run: $(ulimit -n)"

ORG="${1:-hmk-agentforce}"
BRANCH="${2:-qa}"
BATCH="${BATCH:-250}"
ROOT="$(git rev-parse --show-toplevel)" || { echo "Run this from inside the repository."; exit 1; }
OUT="$ROOT/drift-$ORG${ONLY:+-only}"
command -v sf >/dev/null || { echo "sf CLI not found"; exit 1; }
command -v python3 >/dev/null || { echo "python3 not found"; exit 1; }

git -C "$ROOT" fetch -q origin "$BRANCH" || { echo "git fetch failed"; exit 1; }
TMP="$(mktemp -d)"
WT="$TMP/git"
git -C "$ROOT" worktree add -q --detach "$WT" "origin/$BRANCH" || { echo "git worktree failed"; exit 1; }
cleanup() { git -C "$ROOT" worktree remove --force "$WT" >/dev/null 2>&1 || true; rm -rf "$TMP"; }
trap cleanup EXIT

rm -rf "$OUT"; mkdir -p "$OUT/logs" "$OUT/only-in-sandbox"
EXC="$(git -C "$ROOT" rev-parse --git-path info/exclude)"
grep -qx 'drift-*/' "$EXC" 2>/dev/null || echo 'drift-*/' >> "$EXC"

# ---- 1. split the manifests into batches -------------------------------------------------
mkdir -p "$TMP/batches"
python3 - "$WT" "$TMP/batches" "$BATCH" "$ORG" "${ONLY:-}" <<'PY'
import sys, os, json, subprocess, xml.etree.ElementTree as ET
wt, outdir, size = sys.argv[1], sys.argv[2], int(sys.argv[3])
org, only = sys.argv[4], [t.strip() for t in sys.argv[5].split(',') if t.strip()]
NS = 'http://soap.sforce.com/2006/04/metadata'
items = {}   # type -> list of members (deduplicated, order kept)
version = '68.0'
for m in ('manifest/package.xml', 'manifest/agentforce.xml'):
    p = os.path.join(wt, m)
    if not os.path.exists(p):
        continue
    r = ET.parse(p).getroot()
    v = r.find('{%s}version' % NS)
    if v is not None: version = v.text
    for t in r.findall('{%s}types' % NS):
        name = t.find('{%s}name' % NS).text
        lst = items.setdefault(name, [])
        for mem in t.findall('{%s}members' % NS):
            if mem.text not in lst: lst.append(mem.text)
if only:
    items = {k: v for k, v in items.items() if k in only}
# v4: expand "*" into explicit members (listed from the org), so big types are retrieved in small batches.
# Large single retrieves take minutes and then fail on macOS with EMFILE while the CLI writes the zip.
for name in list(items):
    if '*' not in items[name]:
        continue
    try:
        out = subprocess.run(['sf', 'org', 'list', 'metadata', '-m', name, '-o', org, '--json'],
                             capture_output=True, text=True, timeout=600).stdout
        res = json.loads(out).get('result') or []
        if isinstance(res, dict): res = [res]
        mems = sorted({m['fullName'] for m in res
                       if not m.get('namespacePrefix') and m.get('manageableState') not in ('installed', 'installedEditable')})
        if name == 'CustomObject':      # "*" means custom objects only; standard ones are listed by name
            mems = [m for m in mems if '__' in m]
        explicit = [m for m in items[name] if m != '*']
        items[name] = sorted(set(mems) | set(explicit))
        print('  %s: "*" expanded to %d members' % (name, len(items[name])))
    except Exception as e:
        print('  %s: could not list members (%s); keeping "*"' % (name, e))
batches, cur, n = [], {}, 0
def flush():
    global cur, n
    if cur: batches.append(cur)
    cur, n = {}, 0
for name in sorted(items):
    mems = items[name]
    if '*' in mems:                 # wildcard: its own batch (size unknown)
        flush(); batches.append({name: ['*']}); continue
    for mem in mems:
        if n >= size: flush()
        cur.setdefault(name, []).append(mem); n += 1
flush()
for i, b in enumerate(batches, 1):
    lines = ['<?xml version="1.0" encoding="UTF-8"?>', '<Package xmlns="%s">' % NS]
    for name in sorted(b):
        lines.append('    <types>')
        for mem in b[name]:
            mem = mem.replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;')
            lines.append('        <members>%s</members>' % mem)
        lines.append('        <name>%s</name>' % name)
        lines.append('    </types>')
    lines += ['    <version>%s</version>' % version, '</Package>']
    with open(os.path.join(outdir, 'batch-%03d.xml' % i), 'w') as f:
        f.write('\n'.join(lines) + '\n')
print('%d batches' % len(batches))
PY
TOTAL=$(ls "$TMP/batches" | wc -l | tr -d ' ')
[ "$TOTAL" -gt 0 ] || { echo "No manifest found in origin/$BRANCH"; exit 1; }

# ---- 2. per batch: retrieve from the sandbox and convert from Git, both in metadata format --
mkdir -p "$TMP/sb" "$TMP/gitmd"
merge_into() {   # merge_into <dir that contains package.xml somewhere> <target>
  local pkg; pkg="$(find "$1" -maxdepth 3 -name package.xml -print -quit)"
  [ -n "$pkg" ] || return 1
  ( cd "$(dirname "$pkg")" && find . -type f ! -name package.xml ! -name '*.zip' -print0 | \
      while IFS= read -r -d '' f; do mkdir -p "$2/$(dirname "$f")"; cp "$f" "$2/$f"; done )
}
: > "$OUT/failed-batches.txt"
i=0
for B in "$TMP"/batches/batch-*.xml; do
  i=$((i+1)); id="$(basename "$B" .xml)"
  types="$(grep -o '<name>[^<]*</name>' "$B" | sed 's/<[^>]*>//g' | tr '\n' ' ')"
  printf '[%s/%s] %s\n' "$i" "$TOTAL" "$types"
  LOG="$OUT/logs/$id.log"
  if ( cd "$TMP" && sf project retrieve start --manifest "$B" --target-org "$ORG" \
        --target-metadata-dir "$TMP/r-$id" --unzip --wait 60 ) > "$LOG" 2>&1 \
     && merge_into "$TMP/r-$id" "$TMP/sb"; then :; else
    echo "$id retrieve: $types" >> "$OUT/failed-batches.txt"; echo "   retrieve FAILED (see logs/$id.log)"
  fi
  rm -rf "$TMP/r-$id"
  if ( cd "$WT" && sf project convert source --manifest "$B" --output-dir "$TMP/c-$id" ) >> "$LOG" 2>&1 \
     && merge_into "$TMP/c-$id" "$TMP/gitmd"; then :; else
    # an empty batch for Git (nothing of that type in Git) is not an error
    grep -qiE "No source-backed components|nothing to convert|No results found" "$LOG" || {
      echo "$id convert: $types" >> "$OUT/failed-batches.txt"; echo "   convert FAILED (see logs/$id.log)"; }
  fi
  rm -rf "$TMP/c-$id"
done

# ---- 3. normalise and compare ---------------------------------------------------------------
# Bot users differ per org by design (placeholder in Git): do not report them.
find "$TMP/sb" "$TMP/gitmd" -type f -name '*.bot' -print0 2>/dev/null | \
  xargs -0 -I{} sed -i '' -e 's#<botUser>[^<]*</botUser>#<botUser>BOT_USER</botUser>#' {} 2>/dev/null || \
find "$TMP/sb" "$TMP/gitmd" -type f -name '*.bot' -exec sed -i -e 's#<botUser>[^<]*</botUser>#<botUser>BOT_USER</botUser>#' {} +
find "$TMP/sb" "$TMP/gitmd" -name .DS_Store -delete 2>/dev/null

# v4: objects and labels - Salesforce and the Git conversion write the same XML in a different order.
# Sort repeated elements (fields, list views, labels, ...) before comparing, so only real differences remain.
# (Side effect: a pure re-ordering of picklist values is not reported.)
python3 - "$TMP/sb" "$TMP/gitmd" <<'PY'
import sys, os, xml.etree.ElementTree as ET
ET.register_namespace('', 'http://soap.sforce.com/2006/04/metadata')
ET.register_namespace('xsi', 'http://www.w3.org/2001/XMLSchema-instance')
def key(e):
    fn = e.find('{*}fullName')
    return (e.tag, (fn.text or '') if fn is not None else '', ET.tostring(e, encoding='unicode'))
def canon(e):
    e.text = (e.text or '').strip() or None
    e.tail = None
    kids = list(e)
    for k in kids: canon(k)
    kids.sort(key=key)
    e[:] = kids
for root in sys.argv[1:]:
    for d, _, files in os.walk(root):
        for f in files:
            if f.endswith(('.object', '.labels')):
                p = os.path.join(d, f)
                try:
                    t = ET.parse(p); canon(t.getroot()); ET.indent(t, space='    ')
                    t.write(p, encoding='unicode')
                except Exception as ex:
                    print('  (could not normalise %s: %s)' % (f, ex))
PY
( cd "$TMP/sb" && find . -type f | sed 's#^\./##' | sort ) > "$TMP/sb.list"
( cd "$TMP/gitmd" && find . -type f | sed 's#^\./##' | sort ) > "$TMP/git.list"
: > "$OUT/changed.txt"; : > "$OUT/diff.patch"
comm -12 "$TMP/sb.list" "$TMP/git.list" | while IFS= read -r f; do
  if ! cmp -s "$TMP/sb/$f" "$TMP/gitmd/$f"; then
    echo "M  $f" >> "$OUT/changed.txt"
    diff -u --label "git:$f" --label "sandbox:$f" "$TMP/gitmd/$f" "$TMP/sb/$f" >> "$OUT/diff.patch"
  fi
done
comm -23 "$TMP/sb.list" "$TMP/git.list" | while IFS= read -r f; do
  echo "?? $f" >> "$OUT/changed.txt"
  mkdir -p "$OUT/only-in-sandbox/$(dirname "$f")"; cp "$TMP/sb/$f" "$OUT/only-in-sandbox/$f"
done
comm -13 "$TMP/sb.list" "$TMP/git.list" | sed 's/^/-- /' | tee -a "$OUT/changed.txt" | cut -c4- > "$OUT/missing.txt"

# ---- 4. summary -----------------------------------------------------------------------------
{
  echo "Drift check v4${ONLY:+ (ONLY: $ONLY)}: sandbox $ORG vs origin/$BRANCH ($(git -C "$WT" rev-parse --short HEAD))  $(date '+%Y-%m-%d %H:%M')"
  echo "Compared in metadata format. Bot users are ignored (different per org by design)."
  echo
  printf '%-34s %8s %8s %10s %10s\n' "Folder (type)" "Same" "Changed" "Only-SB" "Only-Git"
  cat "$TMP/sb.list" "$TMP/git.list" | cut -d/ -f1 | sort -u | while IFS= read -r d; do
    same=$(comm -12 "$TMP/sb.list" "$TMP/git.list" | grep -c "^$d/" ); ch=$(grep -c "^M  $d/" "$OUT/changed.txt")
    osb=$(grep -c "^?? $d/" "$OUT/changed.txt"); og=$(grep -c "^-- $d/" "$OUT/changed.txt")
    printf '%-34s %8s %8s %10s %10s\n' "$d" "$((same-ch))" "$ch" "$osb" "$og"
  done
  echo
  echo "Totals: changed $(grep -c '^M ' "$OUT/changed.txt"), only in sandbox $(grep -c '^??' "$OUT/changed.txt"), only in Git $(grep -c '^--' "$OUT/changed.txt")"
  if [ -s "$OUT/failed-batches.txt" ]; then
    echo; echo "INCOMPLETE: $(wc -l < "$OUT/failed-batches.txt" | tr -d ' ') batch(es) failed - see failed-batches.txt and logs/."
  fi
} > "$OUT/summary.txt"
[ -s "$OUT/failed-batches.txt" ] || rm -f "$OUT/failed-batches.txt"
cat "$OUT/summary.txt"
echo; echo "Results in: $OUT"
[ ! -f "$OUT/failed-batches.txt" ]
