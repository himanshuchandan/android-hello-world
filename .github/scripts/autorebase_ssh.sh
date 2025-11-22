#!/usr/bin/env bash
# .github/scripts/autorebase_all.sh
# Auto-rebase using per-branch git worktrees; SSH-only git operations; Slack alerts on failures.
# - IMPORTANT: This script expects SSH access to GitHub to be configured on the runner
#   (deploy key / machine user key loaded into ~/.ssh or ssh-agent).
# - Slack webhook is used for notifications (SLACK_WEBHOOK env).
#
# Required env:
#   GITHUB_REPO     -> owner/repo (e.g. my-org/my-repo)
#   SLACK_WEBHOOK   -> incoming Slack webhook URL (secure)
#
# Optional env (defaults shown):
#   GIT_REMOTE                -> origin
#   TARGET_BRANCH             -> master
#   BRANCH_WHITELIST_REGEX    -> ^test/|^automerge/
#   DRY_RUN                   -> true
#   GIT_AUTHOR_NAME           -> ci-rebase-bot
#   GIT_AUTHOR_EMAIL          -> ci-rebase-bot@example.com
#
set -euo pipefail

REMOTE="${GIT_REMOTE:-origin}"
TARGET="${TARGET_BRANCH:-master}"
WHITELIST_REGEX="${BRANCH_WHITELIST_REGEX:-^newww/|^automerge/}"
DRY_RUN="${DRY_RUN:-true}"
GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-ci-rebase-bot}"
GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-ci-rebase-bot@example.com}"
GITHUB_REPO="${GITHUB_REPO:-}"
SLACK_WEBHOOK="${SLACK_WEBHOOK:-}"

# Preconditions
if [ -z "$GITHUB_REPO" ]; then
  echo "ERROR: GITHUB_REPO must be set (owner/repo)"
  exit 1
fi

if [ -z "$SLACK_WEBHOOK" ]; then
  echo "ERROR: SLACK_WEBHOOK must be set"
  exit 1
fi

if ! command -v jq >/dev/null 2>&1; then
  echo "ERROR: 'jq' is required by this script to format Slack payloads. Please install jq on the runner."
  exit 1
fi

# Create a unique temp workspace and ensure it's cleaned up on exit
BASE_TMP="$(mktemp -d)"
TMP_REPO="$BASE_TMP/repo"
WT_BASE="$BASE_TMP/worktrees"

cleanup() {
  rc=$?
  if [ -n "${BASE_TMP:-}" ] && [ -d "${BASE_TMP}" ]; then
    rm -rf "${BASE_TMP}" || true
  fi
  exit "$rc"
}
trap cleanup EXIT

mkdir -p "$TMP_REPO"
mkdir -p "$WT_BASE"

echo "Cloning repo into isolated workspace: $TMP_REPO"

# SSH clone URL (requires SSH key on runner)
CLONE_URL="git@github.com:${GITHUB_REPO}.git"
git clone --no-tags --no-single-branch "$CLONE_URL" "$TMP_REPO"
cd "$TMP_REPO"

# Ensure we have all refs needed for rebase
git fetch "$REMOTE" --prune
git fetch "$REMOTE" "$TARGET":"refs/remotes/$REMOTE/$TARGET" || true

# Configure git author in the clone
git config user.name "$GIT_AUTHOR_NAME"
git config user.email "$GIT_AUTHOR_EMAIL"

# Build list of remote branches (exclude the target branch)
BRANCHES=$(git for-each-ref --format='%(refname:short)' refs/remotes/"$REMOTE" | \
  grep -v "^$REMOTE/$TARGET$" | sed "s|^$REMOTE/||" | sort -u || true)

if [ -z "$BRANCHES" ]; then
  echo "No remote branches found. Cleaning up and exiting."
  exit 0
fi

echo "Found remote branches:"
echo "$BRANCHES"

# Slack notifier (uses jq to safely build JSON)
send_slack_notification() {
  local title="$1"
  local text="$2"

  payload=$(jq -n --arg t "$title" --arg b "$text" '{text: ("\u2B07 " + $t + "\n\n" + $b)}')
  echo "Sending Slack notification: $title"
  curl -sS -X POST "$SLACK_WEBHOOK" -H "Content-type: application/json" -d "$payload" >/dev/null || {
    echo "Warning: Slack webhook POST failed (non-fatal)."
  }
}

# Iterate branches
for branch in $BRANCHES; do
  # Skip branches not matching whitelist
  if ! echo "$branch" | grep -E "$WHITELIST_REGEX" >/dev/null; then
    echo "Skipping $branch (not in whitelist)"
    continue
  fi

  echo -e "\n=== Processing branch: $branch ==="

  WT_DIR="${WT_BASE}/${branch}"

  # remove any existing local branch with the same name in this clone
  if git show-ref --verify --quiet "refs/heads/$branch"; then
    git branch -D "$branch" || true
  fi

  # Create a worktree with a local branch pointing to the remote branch
  git worktree add -b "$branch" "$WT_DIR" "$REMOTE/$branch"

  pushd "$WT_DIR" >/dev/null

  # Ensure target ref in this clone is up-to-date
  git fetch "$REMOTE" "$TARGET":"refs/remotes/$REMOTE/$TARGET" || true

  # Attempt non-interactive rebase onto target
  if git rebase "refs/remotes/$REMOTE/$TARGET"; then
    echo "Rebase successful for $branch"

    if [ "$DRY_RUN" = "true" ]; then
      echo "DRY RUN: skipping push for $branch"
      popd >/dev/null
      git worktree remove --force "$WT_DIR" >/dev/null 2>&1 || true
      git branch -D "$branch" >/dev/null 2>&1 || true
      continue
    fi

    # Attempt to push with lease (SSH push)
    if git push "$REMOTE" "HEAD:$branch" --force-with-lease; then
      echo "Pushed rebased $branch"
    else
      echo "Push failed for $branch — possible remote race. Sending Slack alert."
      tip_sha=$(git rev-parse HEAD)
      title="Auto-rebase push failed: ${branch}"
      text="Repository: ${GITHUB_REPO}\nBranch: ${branch}\nCommit: ${tip_sha}\n\nPush with --force-with-lease failed (possible remote update). Please check and resolve."
      # send slack (only when not dry-run; we are here only when not dry-run)
      send_slack_notification "$title" "$text"
    fi

    popd >/dev/null
    git worktree remove --force "$WT_DIR" >/dev/null 2>&1 || true
    git branch -D "$branch" >/dev/null 2>&1 || true

  else
    echo "Rebase conflict for $branch — aborting and sending Slack alert"
    conflict_sha=$(git rev-parse HEAD || git rev-parse --verify HEAD || echo "unknown")
    git rebase --abort || true

    popd >/dev/null
    git worktree remove --force "$WT_DIR" >/dev/null 2>&1 || true
    git branch -D "$branch" >/dev/null 2>&1 || true

    # Slack message describing conflict; include link to branch and commit
    title="Auto-rebase conflict: ${branch}"
    branch_url="https://github.com/${GITHUB_REPO}/tree/${branch}"
    commit_url="https://github.com/${GITHUB_REPO}/commit/${conflict_sha}"
    text="Repository: ${GITHUB_REPO}\nBranch: ${branch}\nBranch URL: ${branch_url}\nConflicting commit: ${conflict_sha}\nCommit URL: ${commit_url}\n\nA rebase onto ${TARGET} encountered conflicts and was aborted. Please resolve the conflicts locally and push the updated branch."
    # Only send notification if not in dry-run mode
    if [ "$DRY_RUN" = "true" ]; then
      echo "DRY_RUN is enabled; skipping Slack alert for conflict."
    else
      send_slack_notification "$title" "$text"
    fi
  fi
done

echo -e "\nAll branches processed. Temporary workspace will be removed by cleanup."
exit 0
