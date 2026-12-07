#!/usr/bin/env bash

set -euo pipefail

VALIDATION_MSG="Environment variable must be set"

: "${GITHUB_WORKSPACE:?$VALIDATION_MSG}"
: "${GITHUB_BASE_REF:?$VALIDATION_MSG}"
: "${GITHUB_HEAD_REF:?$VALIDATION_MSG}"
: "${PR_NUMBER:?$VALIDATION_MSG}"
: "${APPROVER_LOGIN:?$VALIDATION_MSG}"
: "${GITHUB_EVENT_PATH:?$VALIDATION_MSG}"

# Only Renovate's dependency bumps are approved automatically; everything else needs a human review.
ALLOWED_AUTHOR="renovate[bot]"
# Changes to CI, its trust policy, Renovate's config or secrets need a human review even with no rendered diff.
PROTECTED_PATHS='^(\.github/|renovate\.)|\.sops\.ya?ml$'

function gh_api() {
  gh api \
    --header "Accept: application/vnd.github+json" \
    --header "X-GitHub-Api-Version: 2022-11-28" \
    "$@"
}

# An App installation token cannot call `gh api user`, so the approver is matched by login.
function get_approval_id() {
  gh_api "/repos/{owner}/{repo}/pulls/$PR_NUMBER/reviews" \
    --jq ".[] | select(.user.login == \"$APPROVER_LOGIN\" and .state == \"APPROVED\") | .id"
}

# On refusal, sets REASON for the log and the dismissal message.
function decide() {
  OK=🟢
  NO=🔴

  if [[ $PR_AUTHOR != "$ALLOWED_AUTHOR" ]]; then
    REASON="Pull request is authored by $PR_AUTHOR, not $ALLOWED_AUTHOR"
    echo "::notice::$NO $REASON"
    return 1
  fi
  echo "::notice::$OK Pull request is authored by $ALLOWED_AUTHOR"

  # Read live, not from the event payload: a run can start from an event older than the pull request's current state.
  local state is_draft mergeable
  read -r state is_draft mergeable < <(
    gh pr view "$PR_NUMBER" --json state,isDraft,mergeable --jq '"\(.state) \(.isDraft) \(.mergeable)"'
  )

  if [[ $state != OPEN ]]; then
    REASON="Pull request is ${state,,}"
    echo "::notice::$NO $REASON"
    return 1
  fi
  echo "::notice::$OK Pull request is open"

  if [[ $is_draft == true ]]; then
    REASON="Pull request is a draft"
    echo "::notice::$NO $REASON"
    return 1
  fi
  echo "::notice::$OK Pull request is not a draft"

  # UNKNOWN means GitHub has not computed it yet; only a known conflict refuses.
  if [[ $mergeable == CONFLICTING ]]; then
    REASON="Pull request is not mergeable"
    echo "::notice::$NO $REASON"
    return 1
  fi
  echo "::notice::$OK Pull request is mergeable"

  export GIT_CONFIG_SYSTEM="$GITHUB_WORKSPACE/hack/git/gitconfig"
  gh pr checkout "$PR_NUMBER"
  local range="origin/$GITHUB_BASE_REF...origin/$GITHUB_HEAD_REF"

  local protected
  protected=$(git diff --name-only "$range" | grep -E "$PROTECTED_PATHS" || true)
  if [[ -n $protected ]]; then
    echo "::group::Protected paths"
    echo "$protected"
    echo "::endgroup::"
    REASON="Pull request changes CI, Renovate or secrets files"
    echo "::notice::$NO $REASON"
    return 1
  fi
  echo "::notice::$OK No changes to CI, Renovate or secrets files"

  # `git diff --exit-code` returns 1 even if the command returns no output. This is why changes are detected
  # by checking its output instead of its exit code.
  DIFF=$(git diff "$range" -- rendered)
  if [[ -n $DIFF ]]; then
    echo "::group::Diff"
    echo "$DIFF"
    echo "::endgroup::"
    REASON="Significant changes in rendered manifests"
    echo "::notice::$NO $REASON"
    return 1
  fi
  echo "::notice::$OK No significant changes in rendered manifests"

  return 0
}

# GitHub refuses a review from the pull request's own author, and that author cannot hold an approval to dismiss.
PR_AUTHOR=$(jq -r .pull_request.user.login "$GITHUB_EVENT_PATH")
if [[ $PR_AUTHOR == "$APPROVER_LOGIN" ]]; then
  echo "::notice::Pull request is authored by $APPROVER_LOGIN, which cannot approve it; skipping"
  exit 0
fi

APPROVAL_ID=$(get_approval_id)

if decide; then
  echo "::notice::Approving the pull request..."
  if [[ -n $APPROVAL_ID ]]; then
    echo "::notice::Approval already exists, nothing to do"
  else
    gh pr review --approve --body "LGTM"
    echo "::notice::Approved!"
  fi
else
  echo "::notice::Dismissing the approval..."
  if [[ -n $APPROVAL_ID ]]; then
    gh_api --method PUT \
      "/repos/{owner}/{repo}/pulls/$PR_NUMBER/reviews/$APPROVAL_ID/dismissals" \
      --raw-field message="Auto-approval withdrawn: $REASON"
    echo "::notice::Dismissed!"
  else
    echo "::notice::No approval to dismiss"
  fi
fi
