#!/usr/bin/env bash
# Restore QA to Git: finds Apex classes/triggers in the org that differ from the current Git branch (qa)
# and redeploys Git's version. Optional: deletes classes that are no longer in Git (--delete).
#
#   bash ~/Downloads/qa_restore_from_git.sh hmk-qa                     # step 1: report only (read-only)
#   bash ~/Downloads/qa_restore_from_git.sh hmk-qa --validate          # step 2: check-only deploy + tests (changes nothing)
#   bash ~/Downloads/qa_restore_from_git.sh hmk-qa --deploy            # step 3: real deploy (asks you to type a confirmation)
#   add  --delete KH_DemoDataProvider,KH_DemoDataProviderTest  to also delete classes that are no longer in Git
#   add  --since 2026-12-01                                     to look further back (default 2026-12-14)
#
# Safety: runs only on branch qa, clean and equal to origin/qa; never touches files in Git;
# deletes only classes you name AND that are not in Git; backs up the org's current versions first.
set -uo pipefail
ORG="${1:-}"; shift || true
MODE=report; SINCE=2026-12-14; DELETE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --validate) MODE=validate ;;
    --deploy) MODE=deploy ;;
    --since) SINCE="$2"; shift ;;
    --delete) DELETE="$2"; shift ;;
    *) echo "Unknown option $1"; exit 2 ;;
  esac; shift
done
[ -n "$ORG" ] || { echo "Usage: $0 <alias> [--validate|--deploy] [--delete A,B] [--since YYYY-MM-DD]"; exit 2; }
[ -f sfdx-project.json ] || { echo "Run from the repo root (hmk-care-tools)."; exit 2; }
ulimit -n 92160 2>/dev/null || true
export SF_DISABLE_TELEMETRY=true
CL=force-app/main/default/classes; TR=force-app/main/default/triggers

# ---- Git checks
git fetch -q origin qa
BR=$(git rev-parse --abbrev-ref HEAD)
[ "$BR" = qa ] || { echo "STOP: switch to qa first (git checkout qa && git pull)."; exit 2; }
[ -z "$(git status --porcelain force-app)" ] || { echo "STOP: local changes in force-app. Commit or remove them first."; exit 2; }
[ "$(git rev-parse HEAD)" = "$(git rev-parse origin/qa)" ] || { echo "STOP: local qa differs from origin/qa. Run: git pull"; exit 2; }
echo "Git: qa @ $(git rev-parse --short HEAD)   Org: $ORG   Changed since: $SINCE"

W=$(mktemp -d /tmp/qa-restore.XXXX); echo "Work folder: $W"

# ---- 1. What changed in the org since $SINCE
q() { sf data query -o "$ORG" -r csv -q "$1" 2>>"$W/errors.log" | tail -n +2 | tr -d '\r'; }
q "SELECT Name FROM ApexClass WHERE NamespacePrefix = null AND LastModifiedDate >= ${SINCE}T00:00:00Z" > "$W/classes.txt"
q "SELECT Name FROM ApexTrigger WHERE NamespacePrefix = null AND LastModifiedDate >= ${SINCE}T00:00:00Z" > "$W/triggers.txt"
for n in CEMS_Consumer_Page_Component_Controller HPlusInfoWrapper; do grep -qx "$n" "$W/classes.txt" || echo "$n" >> "$W/classes.txt"; done
q "SELECT LastModifiedBy.Name, Name, LastModifiedDate FROM ApexClass WHERE NamespacePrefix = null AND LastModifiedDate >= ${SINCE}T00:00:00Z ORDER BY LastModifiedDate DESC" > "$W/who.csv"
echo; echo "== Classes changed in $ORG since $SINCE (who, class, when) =="; sed 's/^/  /' "$W/who.csv"

# ---- 2. Backup the org's current versions (read-only retrieve)
args=(); while read -r n; do [ -n "$n" ] && args+=(-m "ApexClass:$n"); done < "$W/classes.txt"
while read -r n; do [ -n "$n" ] && args+=(-m "ApexTrigger:$n"); done < "$W/triggers.txt"
echo; echo "Backing up the org's current versions to $W/backup ..."
sf project retrieve start -o "$ORG" --target-metadata-dir "$W/backup" --unzip "${args[@]}" > "$W/retrieve.log" 2>&1 \
  || { echo "Retrieve failed - see $W/retrieve.log"; exit 3; }

# ---- 3. Compare with Git
: > "$W/restore.txt"; : > "$W/orgonly.txt"
echo; echo "== Org vs Git =="
cmpone() { # type name gitpath ext
  local o; o=$(find "$W/backup" -name "$2.$4" -type f | head -1)
  if [ ! -f "$3" ]; then echo "  ORG-ONLY  $1 $2 (not in Git)"; echo "$1:$2" >> "$W/orgonly.txt"
  elif [ -z "$o" ]; then echo "  MISSING   $1 $2 (in Git, not in org)"; echo "$1:$2" >> "$W/restore.txt"
  elif diff -q -w "$3" "$o" >/dev/null; then echo "  same      $1 $2"
  else echo "  DIFFERENT $1 $2  ($(diff -w "$3" "$o" | grep -c '^[<>]') lines)"; echo "$1:$2" >> "$W/restore.txt"; fi
}
while read -r n; do [ -n "$n" ] && cmpone ApexClass "$n" "$CL/$n.cls" cls; done < "$W/classes.txt"
while read -r n; do [ -n "$n" ] && cmpone ApexTrigger "$n" "$TR/$n.trigger" trigger; done < "$W/triggers.txt"

# ---- 4. Deletions (only named classes that are NOT in Git)
: > "$W/delete.txt"
if [ -n "$DELETE" ]; then
  IFS=',' read -ra DL <<< "$DELETE"
  for n in "${DL[@]}"; do
    if [ -f "$CL/$n.cls" ]; then echo "STOP: $n is still in Git; delete it in Git (merge request) first."; exit 2; fi
    c=$(q "SELECT COUNT(Id) FROM ApexClass WHERE Name = '$n' AND NamespacePrefix = null")
    [ "${c:-0}" != 0 ] && echo "$n" >> "$W/delete.txt" || echo "  (already gone from org: $n)"
  done
fi

NR=$(grep -c . "$W/restore.txt" || true); ND=$(grep -c . "$W/delete.txt" || true)
echo; echo "Plan: restore $NR component(s) from Git, delete $ND class(es)."
[ -s "$W/orgonly.txt" ] && echo "Note: ORG-ONLY items are not touched unless named in --delete."
[ "$MODE" = report ] && { echo "Report only - nothing changed. Next: run again with --validate."; exit 0; }
[ "$NR" = 0 ] && [ "$ND" = 0 ] && { echo "Nothing to do: the org matches Git."; exit 0; }

# ---- 5. Build package.xml (+ destructiveChangesPost.xml) from Git
mkdir -p "$W/pkg"; V=$(grep -o '"sourceApiVersion": *"[0-9.]*"' sfdx-project.json | grep -o '[0-9.]*$'); V=${V:-59.0}
{ echo '<?xml version="1.0" encoding="UTF-8"?>'; echo '<Package xmlns="http://soap.sforce.com/2006/04/metadata">'
  for t in ApexClass ApexTrigger; do
    m=$(grep "^$t:" "$W/restore.txt" | cut -d: -f2)
    [ -n "$m" ] && { echo '  <types>'; for x in $m; do echo "    <members>$x</members>"; done; echo "    <name>$t</name>"; echo '  </types>'; }
  done
  echo "  <version>$V</version>"; echo '</Package>'; } > "$W/pkg/package.xml"
DEST=()
if [ "$ND" != 0 ]; then
  { echo '<?xml version="1.0" encoding="UTF-8"?>'; echo '<Package xmlns="http://soap.sforce.com/2006/04/metadata">'; echo '  <types>'
    while read -r x; do echo "    <members>$x</members>"; done < "$W/delete.txt"
    echo '    <name>ApexClass</name>'; echo '  </types>'; echo "  <version>$V</version>"; echo '</Package>'; } > "$W/pkg/destructiveChangesPost.xml"
  DEST=(--post-destructive-changes "$W/pkg/destructiveChangesPost.xml")
fi

# ---- 6. Tests: every Git test class that mentions a restored component, plus the known ones
: > "$W/tests.txt"
for x in $(cut -d: -f2 "$W/restore.txt"); do
  grep -lw "$x" $CL/*.cls 2>/dev/null | xargs grep -li "@isTest" 2>/dev/null | xargs -n1 basename 2>/dev/null | sed 's/\.cls$//' >> "$W/tests.txt"
done
for t in CEMS_Consumer_Page_Component_Test CEMS_Retry_Errors_Regression_Test CEMS_Retry_Errors_Batcher_Test CEMS_Connection_v2_Test; do
  [ -f "$CL/$t.cls" ] && echo "$t" >> "$W/tests.txt"; done
sort -u "$W/tests.txt" -o "$W/tests.txt"
TESTS=(); while read -r t; do [ -n "$t" ] && TESTS+=(--tests "$t"); done < "$W/tests.txt"
echo "Tests ($(wc -l < "$W/tests.txt" | tr -d ' ')): $(tr '\n' ' ' < "$W/tests.txt")"
echo "package.xml:"; sed 's/^/  /' "$W/pkg/package.xml"; [ "$ND" != 0 ] && { echo "destructiveChangesPost.xml:"; sed 's/^/  /' "$W/pkg/destructiveChangesPost.xml"; }

RUN=(sf project deploy start -o "$ORG" --manifest "$W/pkg/package.xml" "${DEST[@]}" --test-level RunSpecifiedTests "${TESTS[@]}" --wait 120)
if [ "$MODE" = validate ]; then
  echo; echo "Check-only deploy (changes nothing) ..."
  "${RUN[@]}" --dry-run 2>&1 | tee "$W/validate.log"; rc=${PIPESTATUS[0]}
  [ $rc = 0 ] && echo "VALIDATION PASSED. Next: run again with --deploy." || echo "VALIDATION FAILED - send $W/validate.log"
  exit $rc
fi
echo; read -r -p "Type  RESTORE $ORG  to deploy Git's version to $ORG: " ans
[ "$ans" = "RESTORE $ORG" ] || { echo "Cancelled - nothing changed."; exit 1; }
"${RUN[@]}" 2>&1 | tee "$W/deploy.log"; rc=${PIPESTATUS[0]}
[ $rc = 0 ] && echo "RESTORE DONE. Backup of the previous org versions: $W/backup" || echo "DEPLOY FAILED (nothing partial is kept) - send $W/deploy.log"
exit $rc
