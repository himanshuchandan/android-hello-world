#!/usr/bin/env bash
# .github/scripts/autorebase_all.sh
# Auto-rebase using per-branch git worktrees to avoid modifying the runner's primary checkout.
# Defaults:
#   TARGET_BRANCH -> master
#   Token variable -> GIT_TOKEN
#
# Required env:
#   GIT_TOKEN       -> token with repo & issues scope (in Actions set to secrets.GIT_TOKEN)
#   GITHUB_REPO     -> owner/repo (e.g. my-org/my-repo) (in Actions use github.repository)
#
# Optional env (defaults shown):
#   GIT_REMOTE                -> origin
#   TARGET_BRANCH             -> master
#   BRANCH_WHITELIST_REGEX    -> ^test/|^automerge/
#   DRY_RUN                   -> true
#   GIT_AUTHOR_NAME           -> ci-rebase-bot
#   GIT_AUTHOR_EMAIL          -> ci-rebase-bot@example.com
#   USE_SSH                   -> false
set -euo pipefail

REMOTE="${GIT_REMOTE:-origin}"
TARGET="${TARGET_BRANCH:-master}"
WHITELIST_REGEX="${BRANCH_WHITELIST_REGEX:-^test/|^automerge/}"
DRY_RUN="${DRY_RUN:-true}"
GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-ci-rebase-bot}"
GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-ci-rebase-bot@example.com}"
GIT_TOKEN="${GIT_TOKEN:-}"
GITHUB_REPO="${GITHUB_REPO:-}"
USE_SSH="${USE_SSH:-false}"

# Basic validation
if [ -z "$GIT_TOKEN" ] || [ -z "$GITHUB_REPO" ]; then
  echo "ERROR: GIT_TOKEN and GITHUB_REPO must be set in environment"
  exit 1
fi

# Create temporary workspace for the repo clone
TMP_DIR="$(mktemp -d /tmp/rebase-repo-XXXXXX)"
WT_BASE="$TMP_DIR/worktrees"
mkdir -p "$WT_BASE"

echo "Cloning repo into temporary workspace: $TMP_DIR"

# Use token-based HTTPS so pushes and API calls work inside CI without SSH setup.
CLONE_URL="https://x-access-token:${GIT_TOKEN}@github.com/${GITHUB_REPO}.git"
git clone --no-tags --no-single-branch "$CLONE_URL" "$TMP_DIR"
cd "$TMP_DIR"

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
  cd / && rm -rf "$TMP_DIR"
  exit 0
fi

echo "Found remote branches:"
echo "$BRANCHES"

# Helper: create GitHub issue to notify owner
create_github_issue() {
  local branch="$1"
  local tip_sha="$2"
  local title="Auto-rebase conflict on branch: ${branch}"
  local body="Auto-rebase attempted for branch **${branch}** onto **${TARGET}** and encountered conflicts or failed to push.\n\n"
  body+="**Branch tip commit:** ${tip_sha}\n\n"
  body+="Please resolve the conflicts locally and push the updated branch. The workflow aborted the rebase to avoid rewriting in-flight work.\n\n"
  body+="_This issue was created automatically by the rebase workflow._"

  payload=$(jq -n --arg t "$title" --arg b "$body" '{title: $t, body: $b}')
  # create the issue via GitHub API using the GIT_TOKEN
  curl -s -X POST "https://api.github.com/repos/${GITHUB_REPO}/issues" \
    -H "Authorization: Bearer ${GIT_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -d "$payload" >/dev/null

  echo "Created GitHub issue for branch ${branch}"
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
  # delete any existing local branch with the same name in the clone
  if git show-ref --verify --quiet "refs/heads/$branch"; then
    git branch -D "$branch" || true
  fi

  # Create a worktree with a local branch pointing to the remote branch
  git worktree add -b "$branch" "$WT_DIR" "$REMOTE/$branch"

  # enter the worktree and ensure the target is fresh
  pushd "$WT_DIR" >/dev/null

  # Ensure target ref in this clone is up-to-date
  git fetch "$REMOTE" "$TARGET":"refs/remotes/$REMOTE/$TARGET" || true

  # Attempt non-interactive rebase onto origin/master (default)
  if git rebase "refs/remotes/$REMOTE/$TARGET"; then
    echo "Rebase successful for $branch"

    if [ "$DRY_RUN" = "true" ]; then
      echo "DRY RUN: skipping push for $branch"
      # cleanup: return and remove the worktree
      popd >/dev/null
      git worktree remove --force "$WT_DIR" >/dev/null 2>&1 || true
      git branch -D "$branch" >/dev/null 2>&1 || true
      continue
    fi

    # Attempt to push with lease
    if git push "$REMOTE" "HEAD:$branch" --force-with-lease; then
      echo "Pushed rebased $branch"
    else
      echo "Push failed for $branch — possible remote race. Notifying owner."
      tip_sha=$(git rev-parse HEAD)
      create_github_issue "$branch" "$tip_sha"
    fi

    # cleanup
    popd >/dev/null
    git worktree remove --force "$WT_DIR" >/dev/null 2>&1 || true
    git branch -D "$branch" >/dev/null 2>&1 || true

  else
    echo "Rebase conflict for $branch — aborting and notifying owner"
    conflict_sha=$(git rev-parse HEAD || git rev-parse --verify HEAD || echo "unknown")
    # Attempt to abort rebase inside worktree (may or may not be necessary)
    git rebase --abort || true

    popd >/dev/null
    # cleanup worktree and branch
    git worktree remove --force "$WT_DIR" >/dev/null 2>&1 || true
    git branch -D "$branch" >/dev/null 2>&1 || true

    create_github_issue "$branch" "$conflict_sha"
  fi
done

# Final cleanup of the cloned repo
cd / || true
rm -rf "$TMP_DIR"

echo -e "\nAll branches processed. Temporary workspace removed."
