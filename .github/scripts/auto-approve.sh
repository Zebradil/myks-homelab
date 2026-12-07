#!/usr/bin/env bash

# Runs from the default branch's checkout: the pull request is only fetched and diffed, never executed.
# Any error exits non-zero before an approval is submitted or dismissed.

set -euo pipefail

VALIDATION_MSG="Environment variable must be set"

: "${GITHUB_WORKSPACE:?$VALIDATION_MSG}"
: "${PR_NUMBER:?$VALIDATION_MSG}"
: "${APPROVER_LOGIN:?$VALIDATION_MSG}"

# Only Renovate's dependency bumps are approved automatically; everything else needs a human review.
ALLOWED_AUTHOR="renovate[bot]"
# Changes to CI, its trust policy, Renovate's config or secrets need a human review even with no rendered diff.
PROTECTED_PATHSPECS=(
  ':(glob).github/**'
  ':(glob)renovate.*'
  ':(glob)**/*.sops.yaml'
  ':(glob)**/*.sops.yml'
)

function gh_api() {
  gh api \
    --header "Accept: application/vnd.github+json" \
    --header "X-GitHub-Api-Version: 2022-11-28" \
    "$@"
}

function fail() {
  echo "::error::$1"
  exit 1
}

function pass() {
  echo "::notice::🟢 $1"
}

# Sets REASON, which selects dismissal and becomes the dismissal message.
function refuse() {
  REASON=$1
  echo "::notice::🔴 $REASON"
}

# Read once and live, not from the event payload: a run can start from an event older than the pull request's
# current state. Every later check and the approval use this head SHA.
PR_JSON=$(gh_api "/repos/{owner}/{repo}/pulls/$PR_NUMBER")
PR_FIELDS=$(jq -r '
  def sha: type == "string" and test("^[0-9a-f]{40}$");
  if (.state | IN("open", "closed")) and (.draft | type == "boolean") and (.mergeable | IN(true, false, null))
    and (.head.sha | sha) and (.base.sha | sha) and (.user.login | type == "string")
  then [.state, .draft, (.mergeable | tostring), .head.sha, .base.sha, .user.login] | @tsv
  else error("unexpected pull request payload")
  end' <<<"$PR_JSON")
IFS=$'\t' read -r STATE IS_DRAFT MERGEABLE HEAD_SHA BASE_SHA PR_AUTHOR <<<"$PR_FIELDS"
echo "::notice::Checking pull request #$PR_NUMBER by $PR_AUTHOR at $HEAD_SHA"

# GitHub refuses a review from the pull request's own author, and that author cannot hold an approval to dismiss.
if [[ $PR_AUTHOR == "$APPROVER_LOGIN" ]]; then
  echo "::notice::Pull request is authored by $APPROVER_LOGIN, which cannot approve it; skipping"
  exit 0
fi

# An App installation token cannot call `gh api user`, so the approver is matched by login.
# One "<review id> <commit SHA>" line per approval.
APPROVALS=$(
  gh_api --paginate "/repos/{owner}/{repo}/pulls/$PR_NUMBER/reviews" \
    --jq ".[] | select(.user.login == \"$APPROVER_LOGIN\" and .state == \"APPROVED\") | \"\(.id) \(.commit_id)\""
)

function decide() {
  if [[ $PR_AUTHOR != "$ALLOWED_AUTHOR" ]]; then
    refuse "Pull request is authored by $PR_AUTHOR, not $ALLOWED_AUTHOR"
    return
  fi
  pass "Pull request is authored by $ALLOWED_AUTHOR"

  if [[ $STATE != open ]]; then
    refuse "Pull request is $STATE"
    return
  fi
  pass "Pull request is open"

  if [[ $IS_DRAFT == true ]]; then
    refuse "Pull request is a draft"
    return
  fi
  pass "Pull request is not a draft"

  # null means GitHub has not computed it yet; only a known conflict refuses.
  if [[ $MERGEABLE == false ]]; then
    refuse "Pull request is not mergeable"
    return
  fi
  pass "Pull request is mergeable"

  if ! git fetch --quiet --no-tags origin "$HEAD_SHA" "$BASE_SHA"; then
    fail "Cannot fetch $HEAD_SHA and $BASE_SHA"
  fi
  local range="$BASE_SHA...$HEAD_SHA"

  # --no-renames counts both sides of a rename. Exit code 1 means a protected path changed, above 1 an error.
  local status=0
  git diff --quiet --no-renames --no-textconv --no-ext-diff "$range" -- "${PROTECTED_PATHSPECS[@]}" || status=$?
  case $status in
    0) pass "No changes to CI, Renovate or secrets files" ;;
    1)
      echo "::group::Protected paths"
      git diff --no-renames --name-status "$range" -- "${PROTECTED_PATHSPECS[@]}" || fail "Cannot list protected paths"
      echo "::endgroup::"
      refuse "Pull request changes CI, Renovate or secrets files"
      return
      ;;
    *) fail "Cannot diff protected paths (git exit code $status)" ;;
  esac

  # The textconv filter blanks image, version and checksum changes, so a changed file can produce no output while
  # `git diff --exit-code` still returns 1 for it. Changes are detected by the output instead.
  local diff
  if ! diff=$(GIT_CONFIG_SYSTEM="$GITHUB_WORKSPACE/hack/git/gitconfig" git diff "$range" -- rendered); then
    fail "Cannot diff rendered manifests"
  fi
  if [[ -n $diff ]]; then
    echo "::group::Diff"
    echo "$diff"
    echo "::endgroup::"
    refuse "Significant changes in rendered manifests"
    return
  fi
  pass "No significant changes in rendered manifests"
}

# Called outside a condition so that errexit stays active inside it.
REASON=""
decide

if [[ -z $REASON ]]; then
  if grep -q " $HEAD_SHA\$" <<<"$APPROVALS"; then
    echo "::notice::Approval of $HEAD_SHA already exists, nothing to do"
  else
    echo "::notice::Approving $HEAD_SHA..."
    # Pinned to the checked commit: a push after the check does not inherit the approval.
    gh_api --method POST "/repos/{owner}/{repo}/pulls/$PR_NUMBER/reviews" \
      --raw-field commit_id="$HEAD_SHA" \
      --raw-field event=APPROVE \
      --raw-field body="LGTM" \
      --silent
    echo "::notice::Approved!"
  fi
else
  if [[ -z $APPROVALS ]]; then
    echo "::notice::No approval to dismiss"
  fi
  while read -r approval_id _; do
    [[ -n $approval_id ]] || continue
    echo "::notice::Dismissing approval $approval_id..."
    gh_api --method PUT \
      "/repos/{owner}/{repo}/pulls/$PR_NUMBER/reviews/$approval_id/dismissals" \
      --raw-field message="Auto-approval withdrawn: $REASON" \
      --silent
    echo "::notice::Dismissed!"
  done <<<"$APPROVALS"
fi
