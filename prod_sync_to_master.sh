#!/usr/bin/env bash
# Production -> master sync, part of the GitLab Production setup (runbook v3, Step 7).
# READ-ONLY for Production: it only lists and retrieves metadata. Nothing is committed or pushed.
#
#   bash ~/Downloads/prod_sync_to_master.sh [org alias, default hmk-production] [since YYYY-MM-DD]
#
# 1. Lists EVERY metadata component in Production changed on/after <since> (all types, including child types
#    such as fields and validation rules, any author, any tool: Gearset, Setup, change sets, packages excluded).
#    Default <since> = date of the first commit on master (when master was imported from Production).
# 2. Creates a review branch hotfix/sync-prod-to-master-<today> from origin/master in a separate folder
#    (your own working folder is not touched) and retrieves those components into it (source format).
# 3. Writes a report: what changed in Production, which files now differ from master, and what must be
#    reviewed by hand. You review, then commit and push from the review folder (runbook Step 7).
#
# Not retrieved automatically (listed in review-manually.txt):
#   Profile, PermissionSet  - Salesforce returns them only partially when retrieved alone; overwriting the
#                             complete file in Git would lose permissions.
#   Folder types (Report, Dashboard, Document, EmailTemplate) - need folders; usually not kept in Git.
set -uo pipefail
ORG="${1:-hmk-production}"
SINCE="${2:-}"
BATCH="${BATCH:-150}"
ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "Run this from inside the repository."; exit 2; }
command -v sf >/dev/null || { echo "sf CLI not found"; exit 2; }
command -v python3 >/dev/null || { echo "python3 not found"; exit 2; }
ulimit -n "$(sysctl -n kern.maxfilesperproc 2>/dev/null || echo 65536)" 2>/dev/null || true
export SF_DISABLE_TELEMETRY=true

git -C "$ROOT" fetch -q origin master || { echo "git fetch failed"; exit 2; }
[ -n "$SINCE" ] || SINCE="$(git -C "$ROOT" log --reverse --format=%cs origin/master | head -1)"
TODAY="$(date +%Y%m%d)"
OUT="$HOME/Documents/prod-sync-$TODAY"
WT="$OUT/repo"
BR="hotfix/sync-prod-to-master-$TODAY"
mkdir -p "$OUT/logs"

echo "== Production org =="
sf data query -o "$ORG" -q "SELECT Id, Name, IsSandbox FROM Organization" --json > "$OUT/org.json" 2>/dev/null \
  || { echo "Cannot query $ORG. Log in first: sf org login web --alias $ORG --instance-url https://login.salesforce.com"; exit 2; }
python3 - "$OUT/org.json" <<'PY' || exit 2
import json,sys
r=json.load(open(sys.argv[1]))['result']['records'][0]
print(f"{r['Name']} ({r['Id']}) IsSandbox={r['IsSandbox']}")
if r['IsSandbox']: print("NOTE: this is a sandbox, not Production.")
PY
echo "Changes since: $SINCE   (override: second argument YYYY-MM-DD)"

# ---- 1. inventory ---------------------------------------------------------------------------------
echo; echo "== 1. Listing metadata types =="
sf org list metadata-types -o "$ORG" --json > "$OUT/types.json" 2>"$OUT/logs/types.err" || { echo "describe failed"; exit 3; }
python3 - "$OUT/types.json" > "$OUT/types.txt" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); r=d.get('result') or {}
objs=r.get('metadataObjects', r if isinstance(r,list) else [])
names=set()
for o in objs:
    if o.get('inFolder'): print('FOLDER\t'+o['xmlName']); continue
    names.add(o['xmlName'])
    for c in (o.get('childXmlNames') or []): names.add(c)
for n in sorted(names): print('TYPE\t'+n)
PY
grep -c '^TYPE' "$OUT/types.txt" | xargs echo "types to check:"

echo; echo "== 2. Listing components changed since $SINCE (one call per type, about 10-20 minutes) =="
: > "$OUT/changes-since.tsv"; : > "$OUT/list-errors.txt"
n=0; total=$(grep -c '^TYPE' "$OUT/types.txt")
grep '^TYPE' "$OUT/types.txt" | cut -f2 | while IFS= read -r T; do
  n=$((n+1)); printf '\r  %4d/%d %-45s' "$n" "$total" "$T"
  if sf org list metadata -m "$T" -o "$ORG" --json > "$OUT/logs/list.json" 2>/dev/null; then
    python3 - "$OUT/logs/list.json" "$SINCE" "$T" >> "$OUT/changes-since.tsv" <<'PY'
import json,sys
d=json.load(open(sys.argv[1])); since=sys.argv[2]; T=sys.argv[3]
res=d.get('result') or []
if isinstance(res,dict): res=[res]
for m in res:
    if m.get('namespacePrefix') or m.get('manageableState') in ('installed','installedEditable','released','deprecated'):
        continue
    lm=(m.get('lastModifiedDate') or '')[:10]
    if lm and lm >= since and not lm.startswith('1970'):
        print('\t'.join([T, m.get('fullName',''), m.get('lastModifiedDate',''), m.get('lastModifiedByName','')]))
PY
  else
    echo "$T" >> "$OUT/list-errors.txt"
  fi
done
echo
sort -t$'\t' -k3,3r "$OUT/changes-since.tsv" -o "$OUT/changes-since.tsv"
echo "Components changed in Production since $SINCE: $(wc -l < "$OUT/changes-since.tsv" | tr -d ' ')"
cut -f1 "$OUT/changes-since.tsv" | sort | uniq -c | sort -rn | head -40

# ---- 2. review branch -----------------------------------------------------------------------------
echo; echo "== 3. Review branch $BR from origin/master in $WT =="
if [ -d "$WT" ]; then echo "STOP: $WT already exists (previous run today). Remove it with: git worktree remove --force \"$WT\""; exit 2; fi
git -C "$ROOT" worktree add -q -b "$BR" "$WT" origin/master || { echo "STOP: could not create the review branch (does $BR exist? git branch -D $BR)"; exit 2; }

{ printf 'TYPE\tNAME\tREASON\n'
  awk -F'\t' '$1=="Profile"||$1=="PermissionSet"{print $1"\t"$2"\tpartial when retrieved alone - compare by hand"}' "$OUT/changes-since.tsv"
  grep '^FOLDER' "$OUT/types.txt" | cut -f2 | while IFS= read -r F; do printf '%s\t(all)\tfolder type, not listed - check Gearset history if you keep it in Git\n' "$F"; done
} > "$OUT/review-manually.txt"

awk -F'\t' '$1!="Profile" && $1!="PermissionSet"' "$OUT/changes-since.tsv" > "$OUT/to-retrieve.tsv"
python3 - "$OUT/to-retrieve.tsv" "$OUT/logs" "$BATCH" <<'PY'
import sys,os
rows=[l.rstrip('\n').split('\t') for l in open(sys.argv[1]) if l.strip()]
out,size=sys.argv[2],int(sys.argv[3])
items={}
for r in rows: items.setdefault(r[0],[]).append(r[1])
flat=[(t,m) for t in sorted(items) for m in sorted(set(items[t]))]
for i in range(0,len(flat),size):
    b={}
    for t,m in flat[i:i+size]: b.setdefault(t,[]).append(m)
    L=['<?xml version="1.0" encoding="UTF-8"?>','<Package xmlns="http://soap.sforce.com/2006/04/metadata">']
    for t in sorted(b):
        L.append('    <types>')
        for m in b[t]: L.append('        <members>%s</members>'%m.replace('&','&amp;').replace('<','&lt;').replace('>','&gt;'))
        L.append('        <name>%s</name>'%t); L.append('    </types>')
    L+=['    <version>62.0</version>','</Package>']
    open(os.path.join(out,'retrieve-%03d.xml'%(i//size+1)),'w').write('\n'.join(L)+'\n')
PY

echo; echo "== 4. Retrieving the changed components from $ORG into the review branch (read-only) =="
: > "$OUT/retrieve-errors.txt"
for B in "$OUT"/logs/retrieve-*.xml; do
  [ -f "$B" ] || continue
  id="$(basename "$B" .xml)"; echo "  $id"
  ( cd "$WT" && sf project retrieve start --manifest "$B" -o "$ORG" --wait 60 --ignore-conflicts ) > "$OUT/logs/$id.log" 2>&1 \
    || echo "$id (see logs/$id.log)" >> "$OUT/retrieve-errors.txt"
done
# Bot files: keep the placeholder user that Git uses (real users live in GitLab variables).
if [ -f "$WT/tools/prepare_bots.py" ] && ls "$WT"/force-app/main/default/bots >/dev/null 2>&1; then
  ( cd "$WT" && python3 tools/prepare_bots.py ) > "$OUT/logs/prepare_bots.log" 2>&1 || echo "prepare_bots.py failed - see logs" >> "$OUT/retrieve-errors.txt"
fi
# CARE-3811 permission set: Production has the released file; take the complete version from the release zip.
REL="$HOME/Downloads/Prod-release-CARE-3811-3850.zip"
if [ -f "$REL" ] && grep -q "^PermissionSet"$'\t'"CEMS_Retry_Support"$'\t' "$OUT/changes-since.tsv"; then
  unzip -o -q "$REL" 'force-app/main/default/permissionsets/CEMS_Retry_Support.permissionset-meta.xml' -d "$WT" \
    && echo "  CEMS_Retry_Support permission set taken from the CARE-3811 release files."
fi

# ---- 3. report --------------------------------------------------------------------------------------
( cd "$WT" && git add -A -N force-app 2>/dev/null; git status --porcelain -- force-app ) > "$OUT/git-status.txt"
( cd "$WT" && git diff -- force-app ) > "$OUT/diff.patch"
( cd "$WT" && git diff --stat -- force-app | tail -1 ) > "$OUT/diff-stat.txt"
{
  echo "Production -> master sync report  $(date '+%Y-%m-%d %H:%M')"
  echo "Org: $ORG   Changes since: $SINCE   Review branch: $BR"
  echo
  echo "Changed in Production since $SINCE: $(wc -l < "$OUT/changes-since.tsv" | tr -d ' ') components (changes-since.tsv)"
  echo "Files now different from master:     $(wc -l < "$OUT/git-status.txt" | tr -d ' ') (git-status.txt, diff.patch)"
  echo "  modified: $(grep -cE '^( M|M)' "$OUT/git-status.txt")   new in Git: $(grep -cE '^( A|A|\?\?)' "$OUT/git-status.txt")"
  echo "Review by hand:                       $(($(wc -l < "$OUT/review-manually.txt")-1)) lines (review-manually.txt)"
  echo "Types that could not be listed:       $(wc -l < "$OUT/list-errors.txt" | tr -d ' ') (list-errors.txt; usually types not used)"
  echo "Retrieve problems:                    $(wc -l < "$OUT/retrieve-errors.txt" | tr -d ' ') (retrieve-errors.txt)"
  echo
  echo "Who changed what (top):"
  cut -f4 "$OUT/changes-since.tsv" | sort | uniq -c | sort -rn | head -10
} > "$OUT/REPORT.txt"
cat "$OUT/REPORT.txt"
echo
echo "Review folder (branch $BR): $WT"
echo "Nothing was committed or pushed. Next: runbook Step 7 (review, then commit and push from $WT)."
