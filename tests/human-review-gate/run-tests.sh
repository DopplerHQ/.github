#!/usr/bin/env bash
# Offline tests for .github/workflows/human-review-gate.yaml.
#
# Run from any directory:
#   bash tests/human-review-gate/run-tests.sh
#
# Needs bash 4.4 or later and jq. Uses no network.
#
# The test extracts the "run:" script and the literal "env:" values of the
# step with "id: gate" from the workflow file. It runs the script with a stub
# "gh" first on PATH. The stub serves the JSON files in fixtures/. If a
# fixture file does not exist, the stub fails like a 404 from the API.

set -euo pipefail

if [ "${BASH_VERSINFO[0]}" -lt 4 ] ||
  { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 4 ]; }; then
  echo "These tests need bash 4.4 or later. This is bash $BASH_VERSION." >&2
  exit 2
fi
command -v jq >/dev/null || { echo "These tests need jq." >&2; exit 2; }

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
workflow="$here/../../.github/workflows/human-review-gate.yaml"
fixtures="$here/fixtures"
head_sha=1111111111111111111111111111111111111111

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Print the body of the "run: |" block of the step with "id: gate".
awk '
  /^[[:space:]]*id: gate[[:space:]]*$/ { instep = 1; next }
  instep && !inrun && /^[[:space:]]*run: \|[[:space:]]*$/ {
    match($0, /^[[:space:]]*/); runind = RLENGTH; inrun = 1; next
  }
  inrun {
    if ($0 ~ /^[[:space:]]*$/) { print ""; next }
    match($0, /^[[:space:]]*/)
    if (RLENGTH <= runind) exit
    if (!bodyind) bodyind = RLENGTH
    print substr($0, bodyind + 1)
  }' "$workflow" >"$work/gate.sh"

# Print KEY=VALUE for each literal "env:" value of the step with "id: gate".
# Values with an expression come from the test case instead.
awk '
  /^[[:space:]]*id: gate[[:space:]]*$/ { instep = 1; next }
  instep && !inenv && /^[[:space:]]*env:[[:space:]]*$/ {
    match($0, /^[[:space:]]*/); envind = RLENGTH; inenv = 1; next
  }
  inenv {
    match($0, /^[[:space:]]*/)
    if (RLENGTH <= envind) exit
    line = substr($0, RLENGTH + 1)
    if (line ~ /\$\{\{/) next
    key = line; sub(/:.*/, "", key)
    val = line; sub(/^[^:]*:[[:space:]]*/, "", val)
    gsub(/^"|"$/, "", val)
    print key "=" val
  }' "$workflow" >"$work/env.txt"

if ! grep -q 'set -euo pipefail' "$work/gate.sh"; then
  echo "The test cannot extract the gate script from $workflow." >&2
  exit 2
fi
for key in LEVEL_PROPERTY GATED_AUTHOR REQUIRED_APPROVALS; do
  if ! grep -q "^$key=" "$work/env.txt"; then
    echo "The test cannot find env $key in $workflow." >&2
    exit 2
  fi
done

mkdir "$work/bin"
cat >"$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Stub for "gh api". It serves fixture files and ignores flags.
path=""
for arg in "$@"; do
  case "$arg" in
    api | -*) ;;
    *) path=$arg ;;
  esac
done
path=${path%%\?*}
case "$path" in
  repos/*/properties/values) file=$STUB_PROPERTIES ;;
  repos/*/pulls/*/reviews) file=$STUB_REVIEWS ;;
  repos/*/pulls/*) file=$STUB_PULL ;;
  repos/*/collaborators/*/permission)
    login=${path#*/collaborators/}
    file=$STUB_FIXTURES/permissions/${login%/permission}.json
    ;;
  *) file="" ;;
esac
if [ -z "$file" ] || [ ! -f "$file" ]; then
  echo "gh: Not Found (HTTP 404) for $path" >&2
  exit 1
fi
cat "$file"
STUB
chmod +x "$work/bin/gh"

pass=0
fail=0

# check NAME EXPECTED_EXIT PATTERN PROPERTIES PULL REVIEWS [EVENT] [EVENT_SHA]
# PROPERTIES, PULL and REVIEWS are fixture names without ".json".
check() {
  local name=$1 want=$2 pattern=$3 props=$4 pull=$5 reviews=$6
  local event=${7:-pull_request} event_sha=${8:-$head_sha}
  local out got=0
  out=$(
    set -a
    # shellcheck disable=SC1091
    . "$work/env.txt"
    set +a
    PATH="$work/bin:$PATH" \
      STUB_FIXTURES="$fixtures" \
      STUB_PROPERTIES="$fixtures/$props.json" \
      STUB_PULL="$fixtures/$pull.json" \
      STUB_REVIEWS="$fixtures/$reviews.json" \
      GITHUB_EVENT_NAME="$event" \
      GH_TOKEN=test-token \
      REPO=DopplerHQ/example \
      PR_NUMBER=7 \
      EVENT_HEAD_SHA="$event_sha" \
      bash "$work/gate.sh" 2>&1
  ) || got=$?
  if [ "$got" -eq "$want" ] && grep -qF -- "$pattern" <<<"$out"; then
    pass=$((pass + 1))
    echo "ok   $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name: exit $got (want $want), want output with: $pattern"
    while IFS= read -r line; do echo "     | $line"; done <<<"$out"
  fi
}

C="pull-claude"
W="properties-write"
AH="properties-any-human"

# Level from the custom property.
check "missing level fails" 1 'has no value for the "human-review-gate"' properties-missing $C reviews-two-approvals-two-pages
check "null level fails" 1 'has no value for the "human-review-gate"' properties-null $C reviews-two-approvals-two-pages
check "unknown level fails" 1 'unknown value "strict"' properties-unknown $C reviews-two-approvals-two-pages
check "failed property read fails" 1 'cannot read the custom properties' no-such-fixture $C reviews-two-approvals-two-pages
check "malformed property response fails" 1 'not in the expected format' properties-not-array $C reviews-two-approvals-two-pages
check "missing level fails for a human author too" 1 'has no value' properties-missing pull-human reviews-none
check "level off passes" 0 'off. Pass.' properties-off $C reviews-none

# Events and authors.
check "merge_group passes" 0 'merge_group event is not gated' properties-missing $C reviews-none merge_group ""
check "other event fails" 1 'supports only pull_request' $W $C reviews-none pull_request_target
check "human author passes" 0 'Author alice is not gated. Pass.' $W pull-human reviews-none
check "stale run fails" 1 'the head of the pull request is now' $W $C reviews-two-approvals-two-pages pull_request 2222222222222222222222222222222222222222

# Approvals at level write.
check "no reviews fails" 1 '0 of 2' $W $C reviews-none
check "one approval fails" 1 '1 of 2' $W $C reviews-one-approval
check "two approvals over two pages pass" 0 '2 of 2' $W $C reviews-two-approvals-two-pages
check "two approvals on an old commit fail" 1 '0 of 2' $W $C reviews-two-approvals-old-commit
check "approve then changes requested fails" 1 '1 of 2' $W $C reviews-approve-then-changes-requested
check "approve then comment passes" 0 '2 of 2' $W $C reviews-approve-then-comment
check "dismissed approval fails" 1 '1 of 2' $W $C reviews-dismissed-approval
check "changes requested then approve passes" 0 '2 of 2' $W $C reviews-changes-requested-then-approve
check "bot approval is ignored" 1 '1 of 2' $W $C reviews-bot-approval
check "author own approval is ignored" 1 '1 of 2' $W $C reviews-author-own-approval
check "same reviewer twice counts once" 1 '1 of 2' $W $C reviews-same-reviewer-twice
check "read-access approver ignored at write" 1 'Ignored the approval from carol (read)' $W $C reviews-read-access-approver
check "failed permission read is ignored" 1 'Ignored the approval from dave (unknown' $W $C reviews-permission-read-fails
check "error message says re-run" 1 'After the approvals, re-run this job.' $W $C reviews-one-approval

# Approvals at level any-human.
check "read-access approver counted at any-human" 0 '2 of 2' $AH $C reviews-read-access-approver
check "bot approval is ignored at any-human" 1 '1 of 2' $AH $C reviews-bot-approval
check "old commit fails at any-human" 1 '0 of 2' $AH $C reviews-two-approvals-old-commit

echo
echo "$pass passed, $fail failed."
[ "$fail" -eq 0 ]
