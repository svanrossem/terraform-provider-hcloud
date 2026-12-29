#!/usr/bin/env bash
# Cuts a fork release for a given upstream tag: merges the fork's feature
# branch ($FEATURE_BRANCH) onto that tag and pushes the result as a tag
# with the SAME name as the upstream tag, e.g. upstream v1.69.0 -> fork
# v1.69.0. The two are different commits in different repos (this fork
# vs. upstream) published under different Terraform Registry provider
# addresses, so there's no collision - see MAINTAINING.md for the
# reasoning and trade-offs.
#
# The merge commit is also pushed to a rolling branch ($RELEASE_BRANCH
# below, default "fork-release") so it's inspectable on GitHub, but that
# branch is reset (force-pushed) on every run - only the tags are
# permanent history.
#
# Pushing the tag triggers .github/workflows/release.yml (GoReleaser),
# which builds and publishes it exactly like an upstream release, just
# with the fork's feature merged in.
#
# On a merge conflict, cuts nothing. Instead it pushes the upstream tag
# as a "base/<tag>" branch, starts a "resolve/<tag>" branch from that same
# tag, merges $FEATURE_BRANCH INTO it and commits that merge with the
# conflict markers still in it - so the history is a real two-parent
# merge no matter who fixes the files - opens a PR for it against
# base/<tag> and asks GitHub Copilot coding agent (@copilot) to resolve
# the markers. .github/workflows/copilot-autopilot.yml then drives that PR
# to a merge without a human and reruns this workflow, which now builds
# on base/<tag> (the resolved merge) instead of the bare upstream tag, so
# the merge is clean and the release is cut. $FEATURE_BRANCH itself is
# never touched: it keeps its own history and never absorbs upstream, so
# the same conflicts may come back on the next release.
# GH_TOKEN must be a real user PAT with Copilot coding agent access:
# Copilot ignores @copilot mentions from bots and GitHub App tokens.
#
# Idempotent: safe to rerun - does nothing if the tag already
# exists (re-cutting one, e.g. after resolving a conflict by hand,
# requires explicitly deleting/force-pushing it first - see
# MAINTAINING.md).
#
# Usage: scripts/cut-fork-tag.sh <upstream-tag>
#
# Requires: git identity configured, GH_TOKEN/gh auth set up, run from the
# repo root with <upstream-tag> and $FEATURE_BRANCH already fetched
# locally (as refs/upstream-tags/<upstream-tag> - see cut-fork-release.yml
# for why upstream tags can't go into refs/tags).
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "usage: $0 <upstream-tag>" >&2
  exit 1
fi

upstream_tag=$1
: "${FEATURE_BRANCH:?FEATURE_BRANCH env var must be set}"
release_branch=${RELEASE_BRANCH:-fork-release}
fork_tag=$upstream_tag

if [[ ! "$upstream_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: $upstream_tag doesn't look like a plain vX.Y.Z tag" >&2
  exit 1
fi

# Upstream tags must live in refs/upstream-tags/*: the fork tag has the
# same name, so a plain refs/tags/$upstream_tag can't be told apart from
# an already-cut fork release (and would be skipped below anyway).
base_ref="refs/upstream-tags/$upstream_tag"
if ! git rev-parse -q --verify "$base_ref" > /dev/null; then
  echo "error: $base_ref not found - fetch upstream tags with:" >&2
  echo "  git fetch upstream '+refs/tags/*:refs/upstream-tags/*' --no-tags" >&2
  exit 1
fi

if git rev-parse -q --verify "refs/tags/$fork_tag" > /dev/null; then
  echo "$fork_tag already exists, skipping."
  exit 0
fi

# Once a resolve PR has landed, base/<tag> holds the resolved merge:
# build on that instead of the bare upstream tag. Merging $FEATURE_BRANCH
# again is then a no-op, or just picks up commits added since.
base_branch="base/$upstream_tag"
if git fetch origin "+refs/heads/$base_branch:refs/remotes/origin/$base_branch" --quiet 2> /dev/null; then
  start_ref="refs/remotes/origin/$base_branch"
  if ! git merge-base --is-ancestor "$base_ref" "$start_ref"; then
    echo "error: $base_branch doesn't contain upstream $upstream_tag" >&2
    exit 1
  fi
else
  start_ref=$base_ref
fi

git checkout -B "$release_branch" "$start_ref"

if ! git merge "origin/$FEATURE_BRANCH" --no-edit; then
  git merge --abort

  resolve_branch="resolve/$upstream_tag"
  existing_pr=$(gh pr list --state open --head "$resolve_branch" --json number --jq 'length')
  if [[ "$existing_pr" != "0" ]]; then
    echo "A resolve PR is already open for $upstream_tag, skipping."
    exit 0
  fi

  # The PR's base: the upstream tag as a branch in this fork, unless an
  # earlier resolve PR already created (and landed on) it.
  if [[ "$start_ref" == "$base_ref" ]]; then
    git push origin "$base_ref^{commit}:refs/heads/$base_branch"
  fi

  # Merge the feature branch INTO the upstream tag - the same direction as
  # the cut above, so once this lands on base/<tag> the cut is clean.
  # Expected to conflict - that's why we're here.
  git checkout -B "$resolve_branch" "$start_ref"
  git merge --no-ff --no-commit "origin/$FEATURE_BRANCH" || true
  conflicted=$(git diff --name-only --diff-filter=U)
  git add -u  # not -A: the workflow leaves candidates.txt in the worktree
  git commit --no-verify \
    -m "Merge $FEATURE_BRANCH into upstream $upstream_tag" \
    -m "Committed with unresolved conflict markers, to be resolved in the PR."
  git push origin "$resolve_branch" --force

  body_file=$(mktemp)
  {
    echo "Cutting the fork release for upstream \`$upstream_tag\` conflicted with \`$FEATURE_BRANCH\`."
    echo
<<<<<<< HEAD
    echo 'Please resolve and cut the release manually:'
    echo '```sh'
    echo "git fetch upstream '+refs/tags/*:refs/upstream-tags/*' --no-tags && git fetch origin $FEATURE_BRANCH"
    echo "git checkout -B $release_branch refs/upstream-tags/$upstream_tag"
    echo "git merge origin/$FEATURE_BRANCH"
    echo '# resolve conflicts, then:'
    echo "git push origin $release_branch --force-with-lease"
    echo "git tag -a ${fork_tag} -m \"Fork release of upstream ${upstream_tag}, includes ${FEATURE_BRANCH}\""
    echo "git push origin ${fork_tag}"
    echo '```'
=======
    echo "This branch is a real merge of \`$FEATURE_BRANCH\` into upstream \`$upstream_tag\`, committed with the conflict markers still in it. Once they're resolved and this PR is merged into \`$base_branch\`, \`cut-fork-release.yml\` cuts the release from it. \`$FEATURE_BRANCH\` itself is left untouched."
    echo
    echo 'Conflicted files:'
    echo
    while IFS= read -r file; do echo "- \`$file\`"; done <<< "$conflicted"
    echo
    echo "Driven to merge without a human by \`.github/workflows/copilot-autopilot.yml\`."
>>>>>>> origin/allow-rebuilding-with-image-or-user-data
  } > "$body_file"

  pr_url=$(gh pr create \
    --base "$base_branch" \
    --head "$resolve_branch" \
    --title "Resolve conflicts: merge $FEATURE_BRANCH into upstream $upstream_tag" \
    --body-file "$body_file")

  # Must be posted with a user PAT - Copilot ignores mentions from bots.
  # The marker lets copilot-autopilot.yml count its nudges.
  nudge_file=$(mktemp)
  {
    echo '<!-- copilot-autopilot -->'
    echo "@copilot Resolve every merge conflict marker in this branch by editing the files. Keep upstream's changes AND this fork's feature (the server rebuild action). Do not rebase, squash, reset or force-push: the existing merge commit must stay in the history. Make sure \`go build ./...\` and \`go test ./...\` pass."
  } > "$nudge_file"
  gh pr comment "$pr_url" --body-file "$nudge_file"
  exit 0
fi

git push origin "$release_branch" --force-with-lease
git tag -a "$fork_tag" -m "Fork release of upstream $upstream_tag, includes $FEATURE_BRANCH"
git push origin "$fork_tag"

echo "Cut fork release $fork_tag."
