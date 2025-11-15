#!/usr/bin/env bash
# .github/scripts/autorebase_all.sh
# Auto-rebase selected remote branches onto a target branch (e.g. main).
# - Designed to be run inside GitHub Actions (or any CI) with GITHUB_TOKEN available.
# - Pushes using --force-with-lease (unless DRY_RUN=true).
# - On rebase or push failure, creates a GitHub Issue to notify the branch owner.
#
# Required env (set by workflow):
#   GITHUB_TOKEN      -> token with repo and issues scope (in Actions use secrets.GITHUB_TOKEN)
#   GITHUB_REPO       -> owner/repo (e.g. my-org/my-repo) (in Actions use github.repository)
#
# Optional env (defaults shown):
#   GIT_REMOTE                -> origin
#   TARGET_BRANCH             -> main
#   BRANCH_WHITELIST_REGEX    -> ^test/|^automerge/
#   DRY_RUN                   -> true
#   GIT_AUTHOR_NAME           -> ci-rebase-bot
#   GIT_AUTHOR_EMAIL          -> ci-rebase-bot@example.com
#   USE_SSH                   -> false   # set true to keep origin as SSH (requires runner SSH setup)
#
set -euo pipefail

REMOTE="${GIT_REMOTE:-origin}"
TARGET="${TARGET_BRANCH:-master}"
WHITELIST_REGEX="${BRANCH_WHITELIST_REGEX:-^test/|^automerge/}"
DRY_RUN="${DRY_RUN:-true}"
GIT_AUTHOR_NAME="${GIT_AUTHOR_NAME:-ci-rebase-bot}"
GIT_AUTHOR_EMAIL="${GIT_AUTHOR_EMAIL:-ci-rebase-bot@example.com}"
GITHUB_TOKEN="${GITHUB_TOKEN:-}"
GITHUB_REPO="${GITHUB_REPO:-}"
USE_SSH="${USE_SSH:-false}"

# Basic validation
if [ -z "$GITHUB_TOKEN" ] || [ -z "$GITHUB_REPO" ]; then
  echo "ERROR: GITHUB_TOKEN and GITHUB_REPO must be set in environment"
  exit 1
fi

# Configure git author
git config user.name "$GIT_AUTHOR_NAME"
git config user.email "$GIT_AUTHOR_EMAIL"

# If not using SSH, set origin to HTTPS using token for pushes & API calls.
if [ "$USE_SSH" != "true" ]; then
  # Overwrite remote URL to use token-based HTTPS. This avoids SSH key setup on runners.
  git remote set-url "$REMOTE" "https://x-access-token:${GITHUB_TOKEN}@github.com/${GITHUB_REPO}.git"
fi

echo "Fetching remote refs..."
git fetch "$REMOTE" --prune
git fetch "$REMOTE" "$TARGET":"refs/remotes/$REMOTE/$TARGET"

# Build list of remote branches (exclude target)
BRANCHES=$(git for-each-ref --format='%(refname:short)' refs/remotes/"$REMOTE" | \
  grep -v "^$REMOTE/$TARGET$" | sed "s|^$REMOTE/||" | sort -u || true)

if [ -z "$BRANCHES" ]; then
  echo "No remote branches found. Exiting."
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
  # create the issue
  curl -s -X POST "https://api.github.com/repos/${GITHUB_REPO}/issues" \
    -H "Authorization: Bearer ${GITHUB_TOKEN}" \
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

  # Create/replace local branch
  if git show-ref --verify --quiet "refs/heads/$branch"; then
    git branch -D "$branch"
  fi
  git checkout -b "$branch" "$REMOTE/$branch"

  # Attempt non-interactive rebase
  if git rebase "refs/remotes/$REMOTE/$TARGET"; then
    echo "Rebase successful for $branch"

    if [ "$DRY_RUN" = "true" ]; then
      echo "DRY RUN: skipping push for $branch"
      git checkout - >/dev/null || true
      continue
    fi

    # Push with lease to avoid clobbering concurrent pushes
    if git push "$REMOTE" "HEAD:$branch" --force-with-lease; then
      echo "Pushed rebased $branch"
    else
      echo "Push failed for $branch — possible remote race. Notifying owner."
      tip_sha=$(git rev-parse HEAD)
      create_github_issue "$branch" "$tip_sha"
    fi

    git checkout - >/dev/null || true

  else
    echo "Rebase conflict for $branch — aborting and notifying owner"
    conflict_sha=$(git rev-parse HEAD)
    git rebase --abort || true
    git checkout - >/dev/null || true
    create_github_issue "$branch" "$conflict_sha"
  fi
done

echo -e "\nAll branches processed."
