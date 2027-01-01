#!/bin/sh
# Runs tested-tree.sh with a `gh` and a `git` that answer from files.
# Nothing runs this in CI: run it after a change here.  sh test.sh
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)" || exit 1
trap 'rm -rf "$WORK"' EXIT
FAILS=0
N=0
c() { printf "%040d" 0 | tr 0 "$1"; }
TREE=$(c a) BASE=$(c b) HEAD=$(c c)
mkdir "$WORK/bin"
cat > "$WORK/bin/gh" <<'EOF'
#!/bin/sh
case "$2" in
    */compare/*) f=compare ;;
    */commits/*) f=commit ;;
    */pulls/117) f=pull ;;
    */artifacts\?name=*) n=${2#*name=}; [ "${n%%&*}" = "$(cat "$FIX/recorded")" ] || { echo '{"artifacts":[]}'; exit 0; }; f=artifacts ;;
    */jobs*) f=jobs ;;
    */actions/runs/99) f=queue ;;
    */actions/runs/*) f=run ;;
    *) exit 1 ;;
esac
[ -f "$FIX/$f" ] || exit 1
if [ "$3" = --jq ]; then jq -r "$4" "$FIX/$f"; else cat "$FIX/$f"; fi
EOF
cat > "$WORK/bin/git" <<'EOF'
#!/bin/sh
[ "$1" = ls-remote ] && cat "$FIX/remote"
EOF
chmod +x "$WORK/bin/gh" "$WORK/bin/git"

run() {
    : > "$WORK/out"
    (cd "$WORK" && PATH="$WORK/bin:$PATH" FIX="$WORK/fix" REPO=o/r EVENT="$1" GITHUB_RUN_ID=99 GITHUB_SHA=QUEUE ALSO="$ALSO" \
        WORKFLOW_REF='o/r/.github/workflows/tests.yml@refs/heads/x' MG_BASE="$BASE" \
        MG_REF="refs/heads/gh-readonly-queue/main/pr-117-$BASE" JOBS="$(printf 'suite / tests\nbuild\n')" \
        GITHUB_OUTPUT="$WORK/out" bash "$HERE/tested-tree.sh" > "$WORK/log" 2>&1)
}
fixtures() {
    rm -rf "$WORK/fix"; mkdir "$WORK/fix"
    ALSO=
    echo '{"files":[{"filename":"src/a.c"}]}' > "$WORK/fix/compare"
    echo '{"commit":{"tree":{"sha":"'$TREE'"}},"parents":[{"sha":"'$BASE'"},{"sha":"'$HEAD'"}]}' > "$WORK/fix/commit"
    echo '{"head":{"sha":"'$HEAD'"}}' > "$WORK/fix/pull"
    echo '{"artifacts":[{"expired":false,"workflow_run":{"id":7,"head_sha":"'$HEAD'"}}]}' > "$WORK/fix/artifacts"
    echo '{"event":"pull_request","head_sha":"'$HEAD'","path":".github/workflows/tests.yml","referenced_workflows":[{"path":"o/w/t.yml@main","sha":"W0"}]}' > "$WORK/fix/run"
    cp "$WORK/fix/run" "$WORK/fix/queue"
    echo '{"total_count":3,"jobs":[{"name":"suite / tests","status":"completed","conclusion":"success"},{"name":"build","status":"completed","conclusion":"success"},{"name":"other","status":"completed","conclusion":"skipped"}]}' > "$WORK/fix/jobs"
    printf 'sha1\trefs/heads/main\n' > "$WORK/fix/remote"
    echo "tested-tree-$TREE-$BASE" > "$WORK/fix/recorded"
}
edit() { jq "$2" "$WORK/fix/$1" > "$WORK/new" && mv "$WORK/new" "$WORK/fix/$1"; }
# expect WHAT SKIP [EVENT]
expect() {
    N=$((N + 1))
    run "${3:-merge_group}"
    got="$(sed -n 's/^skip=//p' "$WORK/out")"
    [ "$got" = "$2" ] || { echo "FAIL: $1: skip='$got', expected '$2'"; sed 's/^/    /' "$WORK/log"; FAILS=$((FAILS + 1)); }
}
# The record of a pull request run, as the queue run then looks for it
record() { run pull_request; echo "tested-tree-$(sed -n 's/^key=//p' "$WORK/out")" > "$WORK/fix/recorded"; }

fixtures; expect "the pull request passed with these files" true
fixtures; expect "a run of the pull request" '' pull_request
grep "^key=$TREE-$BASE\$" "$WORK/out" >/dev/null || { echo "FAIL: no record"; FAILS=$((FAILS + 1)); }
fixtures; expect "a push" '' push
fixtures; edit commit '.parents = [.parents[0]]'; expect "a squash commit" true
fixtures; edit commit '.parents = [.parents[0]]'; edit pull '.head.sha = "NEWER"'; expect "a squash commit, another head" ''
fixtures; edit commit '.parents = [.parents[0]]'; rm "$WORK/fix/pull"; expect "a squash commit, no answer" ''
fixtures; edit commit '.commit.tree.sha = "'"$(c d)"'"'; expect "something merged in between" ''
fixtures; edit commit '.parents[0].sha = "'"$(c d)"'"'; expect "another base" ''
fixtures; edit commit '.parents[1].sha = "NEWER"'; expect "the record is of another head" ''
fixtures; edit compare '.files[0].filename = ".github/workflows/tests.yml"'; expect "a change of the workflow" ''
fixtures; edit compare '.files[0].previous_filename = ".github/x"'; expect "a file moved out of .github" ''
fixtures; edit compare '.files = []'; expect "no changed files" ''
fixtures; edit compare '.files = [range(300) | {filename: "f\(.)"}]'; expect "the list of files is cut" ''
fixtures; edit artifacts '.artifacts[0].expired = true'; expect "the record expired" ''
fixtures; edit run '.event = "push"'; expect "the record is of another event" ''
fixtures; edit run '.path = ".github/workflows/other.yml"'; expect "the record is of another workflow" ''
fixtures; edit jobs '.jobs[0].conclusion = "failure"'; expect "a job failed" ''
fixtures; edit jobs '.jobs[1].conclusion = "skipped"'; expect "a named job did not run" ''
fixtures; edit jobs '.jobs[2] += {"status":"in_progress","conclusion":null}'; expect "a job still runs" ''
fixtures; edit jobs '.total_count = 101'; expect "the list of jobs is cut" ''
fixtures; edit queue '.referenced_workflows[0].sha = "W1"'; expect "a newer called workflow" ''
fixtures; edit run 'del(.referenced_workflows)'; expect "the called workflows are not known" ''
fixtures; edit run '.referenced_workflows = []'; edit queue '.referenced_workflows = []'; expect "no called workflow" true
for f in commit compare artifacts run queue jobs; do fixtures; rm "$WORK/fix/$f"; expect "no answer about: $f" ''; done
fixtures; ALSO='o/core refs/heads/*'; record; expect "the same outside version" true
fixtures; ALSO='o/core refs/heads/*'; record; echo 'sha2 refs/heads/main' > "$WORK/fix/remote"; expect "a newer outside version" ''
fixtures; ALSO='o/core refs/heads/*'; record; : > "$WORK/fix/remote"; expect "no outside version" ''

[ "$FAILS" -eq 0 ] || { echo "$FAILS of $N checks failed"; exit 1; }
echo "ok  $N checks passed"
