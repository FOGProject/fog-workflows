#!/bin/bash
# See action.yml. Writes `key` in a pull_request run, and `skip=true` in a
# merge_group run that has full proof. Any doubt ends without an output.
set -uo pipefail

no() { echo "No proof: $1. Everything runs."; exit 0; }

# tree, base commit, and a hash of the outside versions when there are any
key_of() {
  local commit=$1 key repo ref out all=
  key=$(printf '%s' "$commit" | jq -r '.commit.tree.sha + "-" + .parents[0].sha') || return 1
  printf '%s\n' "$key" | grep -E '^[0-9a-f]{40}-[0-9a-f]{40}$' >/dev/null || return 1
  while read -r repo ref; do
    [ -n "$repo" ] || continue
    out=$(git ls-remote "https://github.com/$repo.git" "$ref") || return 1
    [ -n "$out" ] || return 1
    all+="$repo $out"$'\n'
  done <<< "$ALSO"
  [ -z "$all" ] || key+="-$(printf '%s' "$all" | sha256sum | cut -c1-16)"
  printf '%s\n' "$key"
}

case "$EVENT" in pull_request | merge_group) ;; *) no "the event is $EVENT" ;; esac
commit=$(gh api "repos/$REPO/commits/$GITHUB_SHA") || no "no answer about the commit"
key=$(key_of "$commit") || no "no complete record of what this run tests"

if [ "$EVENT" = pull_request ]; then
  # GITHUB_SHA is the merge of the pull request into its base.
  echo "$key" > tested-tree.txt
  echo "key=$key" >> "$GITHUB_OUTPUT"
  exit 0
fi

# A change of the workflow can change what "passed" means, so it always runs
# again. The API lists at most 300 files.
files=$(gh api "repos/$REPO/compare/$MG_BASE...$GITHUB_SHA" \
  --jq '.files[] | .filename, (.previous_filename // empty)') || no "no list of changed files"
n=$(printf '%s\n' "$files" | sed '/^$/d' | wc -l)
if [ "$n" -eq 0 ] || [ "$n" -ge 300 ]; then no "$n changed files"; fi
if printf '%s\n' "$files" | grep '^\.github/' >/dev/null; then no "the change touches .github/"; fi

# The head of the pull request: the second parent of a merge commit. A squash
# commit has one parent, so there the number in the queue branch names it
# (gh-readonly-queue/<base>/pr-<number>-<sha>). Without this, a record that
# another pull request made up would count.
prhead=$(printf '%s' "$commit" | jq -r 'if (.parents | length) == 2 then .parents[1].sha else empty end')
if [ -z "$prhead" ]; then
  pr=$(printf '%s\n' "$MG_REF" | sed -nE 's#^refs/heads/gh-readonly-queue/.*/pr-([0-9]+)-[0-9a-f]{40}$#\1#p')
  [ -n "$pr" ] || no "no pull request number in $MG_REF"
  prhead=$(gh api "repos/$REPO/pulls/$pr" --jq '.head.sha // empty') || no "no answer about pull request $pr"
fi
[ -n "$prhead" ] || no "no head of the pull request"

# The called workflows, at the commit that GitHub took for this run. The run of
# the pull request must have used the same ones.
called=$(gh api "repos/$REPO/actions/runs/$GITHUB_RUN_ID" \
  --jq '[.referenced_workflows[]? | [.path, .sha]] | sort | tojson') || no "no answer about this run"
[ -n "$called" ] || no "no answer about this run"

path=${WORKFLOW_REF%%@*}
path=${path#"$REPO"/}
runs=$(gh api "repos/$REPO/actions/artifacts?name=tested-tree-$key&per_page=100" \
  | PRHEAD="$prhead" jq -r '.artifacts[] | select(.expired | not) | .workflow_run | select(.head_sha == $ENV.PRHEAD) | .id') \
  || no "no answer about the records"
for run in $(printf '%s\n' "$runs" | sort -u); do
  gh api "repos/$REPO/actions/runs/$run" | PRHEAD="$prhead" WFPATH="$path" CALLED="$called" jq -e '
    .event == "pull_request" and .head_sha == $ENV.PRHEAD
    and (.path | split("@")[0]) == $ENV.WFPATH
    and ([.referenced_workflows[]? | [.path, .sha]] | sort | tojson) == $ENV.CALLED' >/dev/null || continue
  # Every job has ended, none failed, and each named job really ran.
  if gh api "repos/$REPO/actions/runs/$run/jobs?per_page=100" | jq -e '
      .jobs as $jobs
      | ($ENV.JOBS | split("\n") | map(gsub("^\\s+|\\s+$"; "")) | map(select(. != ""))) as $names
      | .total_count == ($jobs | length)
      and ($names | length) > 0
      and all($jobs[]; .status == "completed" and (.conclusion == "success" or .conclusion == "skipped"))
      and all($names[]; . as $n | any($jobs[]; .name == $n and .conclusion == "success"))' >/dev/null; then
    echo "Run $run of the pull request passed with the same files ($key). The tests do not run again."
    echo "skip=true" >> "$GITHUB_OUTPUT"
    exit 0
  fi
done
no "no passed run of the pull request with the same files"
