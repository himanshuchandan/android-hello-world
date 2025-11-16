#!/usr/bin/env bash
# .github/scripts/autorebase_all.sh
# Auto-rebase using per-branch git worktrees; robust temp workspace creation + cleanup.
#comment in master branch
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

if [ -z "$GIT_TOKEN" ] || [ -z "$GITHUB_REPO" ]; then
  echo "ERROR: GIT_TOKEN and GITHUB_REPO must be set in environment"
  exit 1
fi

# Create a unique temp workspace and ensure it's cleaned up on exit
BASE_TMP="$(mktemp -d)"
TMP_REPO="$BASE_TMP/repo"
WT_BASE="$BASE_TMP/worktrees"

cleanup() {
  rc=$?
  # only attempt removal if BASE_TMP is defined and exists
  if [ -n "${BASE_TMP:-}" ] && [ -d "${BASE_TMP}" ]; then
    rm -rf "${BASE_TMP}" || true
  fi
  # exit with original return code
  exit "$rc"
}
trap cleanup EXIT

mkdir -p "$TMP_REPO"
mkdir -p "$WT_BASE"

echo "Cloning repo into isolated workspace: $TMP_REPO"

# Use HTTPS-token based clone so CI can push & call API without SSH keys
CLONE_URL="https://x-access-token:${GIT_TOKEN}@github.com/${GITHUB_REPO}.git"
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
  # cleanup will run via trap
  exit 0
fi

echo "Found remote branches:"
echo "$BRANCHES"

# Helper: create GitHub issue to notify owner (attempt assignment, fallback to mention)
create_github_issue() {
  local branch="$1"
  local tip_sha="$2"
  local title="Auto-rebase conflict on branch: ${branch}"

  # Compose base body with real newlines using a heredoc
  read -r -d '' body_base <<EOF || true
Auto-rebase attempted for branch **${branch}** onto **${TARGET}** and encountered conflicts or failed to push.

**Branch tip commit:** ${tip_sha}

Please resolve the conflicts locally and push the updated branch. The workflow aborted the rebase to avoid rewriting in-flight work.

_This issue was created automatically by the rebase workflow._
EOF

  echo "Looking up commit author for ${tip_sha}..."
  commit_resp=$(curl -sS -H "Authorization: Bearer ${GIT_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/${GITHUB_REPO}/commits/${tip_sha}") || {
      echo "Warning: failed to fetch commit info; will create issue without assignee."
      commit_resp=""
  }

  # Extract author login if present (.author.login). Fall back to committer name/email if not present.
  author_login=$(echo "$commit_resp" | jq -r '.author.login // empty' 2>/dev/null || true)
  author_name=$(echo "$commit_resp" | jq -r '.commit.author.name // empty' 2>/dev/null || true)
  author_email=$(echo "$commit_resp" | jq -r '.commit.author.email // empty' 2>/dev/null || true)

  if [ -n "$author_login" ]; then
    echo "Detected GitHub user: ${author_login}"
  else
    echo "No GitHub login found for commit author; will not attempt assignment. Using commit author info: ${author_name} <${author_email}>"
  fi

  # Try creating the issue — prefer to assign if we have author_login
  if [ -n "$author_login" ]; then
    # Build payload with assignees correctly (use --arg and create array inside jq)
    payload_with_assignee=$(jq -n --arg t "$title" --arg b "$body_base" --arg a "$author_login" \
      '{title: $t, body: $b, assignees: [$a]}')

    echo "Attempting to create issue with assignee ${author_login}..."
    resp=$(curl -w "%{http_code}" -sS -X POST "https://api.github.com/repos/${GITHUB_REPO}/issues" \
      -H "Authorization: Bearer ${GIT_TOKEN}" \
      -H "Accept: application/vnd.github+json" \
      -d "$payload_with_assignee") || {
        echo "curl failed while attempting to create issue with assignee; will retry without assignee."
        resp=""
    }

    http_status="${resp: -3}"
    body_content="${resp:: -3}"

    echo "Create-with-assignee status: ${http_status}"
    if [ -n "$body_content" ]; then
      echo "Response body: $body_content"
    fi

    # 201 => created successfully with assignee
    if [ "$http_status" = "201" ]; then
      echo "Issue created and assigned to ${author_login}."
      return 0
    fi

    # 422 likely means validation error (user not assignable)
    if [ "$http_status" = "422" ]; then
      echo "Assignment rejected (user may not be assignable). Will retry without assignees and mention the author."
      # fallthrough to create without assignees below
    else
      echo "Unexpected response when creating issue with assignee (status ${http_status}). Will retry without assignee."
      # fallthrough to create without assignees
    fi
  fi

  # Create body that mentions the author if we have their login, otherwise plain body
  if [ -n "$author_login" ]; then
    # Compose mention body with heredoc to preserve formatting
    read -r -d '' body_mention <<EOF || true
@${author_login} — ${body_base}
EOF
  else
    body_mention="$body_base"
  fi

  payload_no_assignee=$(jq -n --arg t "$title" --arg b "$body_mention" '{title: $t, body: $b}')

  echo "Creating issue without assignees (mentioning author if available)..."
  resp2=$(curl -w "%{http_code}" -sS -X POST "https://api.github.com/repos/${GITHUB_REPO}/issues" \
    -H "Authorization: Bearer ${GIT_TOKEN}" \
    -H "Accept: application/vnd.github+json" \
    -d "$payload_no_assignee") || {
      echo "curl failed while attempting to create issue without assignee."
      resp2=""
  }

  http_status2="${resp2: -3}"
  body_content2="${resp2:: -3}"

  echo "Create-without-assignee status: ${http_status2}"
  if [ -n "$body_content2" ]; then
    echo "Response body: $body_content2"
  fi

  if [ "$http_status2" = "201" ]; then
    echo "Issue created successfully (without assignee)."
    return 0
  fi

  # On other failures log and continue (do not fail entire script)
  echo "Failed to create issue (status ${http_status2}). See response above."
  return 0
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

  # Attempt non-interactive rebase onto target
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

echo -e "\nAll branches processed. Temporary workspace will be removed by cleanup."
# exit normally (trap will cleanup)
exit 0
