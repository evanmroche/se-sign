#!/bin/bash
# Says for each job of ci.yml if HEAD can give it another result than a run that passed.
#   .github/scripts/jobs-to-run.sh <base>      prints one line for each job: <job>=same or <job>=changed
# "same" means that no file which the job reads differs from the files of a green job. That job ran
#   - for <base>, which is main: each commit got there with a green "check", or
#   - in an earlier run for a pull request of this repo that the owner started: that job passed, also when the run did
#     not. Its job "changes" kept the ID of the tested files as the name of an artifact, for 7 days.
# reads() has the list of files that a job does not read. A new file or folder is not on the list, so it counts as a
# change for every job, and so does each file in .github. Without a clear answer it prints "changed", and the job runs.
# The second form needs gh with a token that reads actions, GITHUB_REPOSITORY, and jq. Without them it does not count.
set -euo pipefail
base=${1:?usage: jobs-to-run.sh <base>}
cd "$(git rev-parse --show-toplevel)"
jobs="go lint fuzz shell e2e updater containers macos apps ui"
tries=${AGENT_SIGN_CI_RUNS:-15} # the most earlier runs to look at. They take some seconds together.

# reads <job> <path>: true when the job can read this file.
reads() {
  case "$2" in
    .github/*) return 0 ;;
    # No job reads the pictures of the guides. guides_test.sh reads the guides, and the job "changes" always runs it.
    docs/images/*.png|docs/images/*.svg|docs/brand/*.png|docs/brand/*.svg) return 1 ;;
    # These two build a release, and its archives have the license.
    LICENSE) case "$1" in shell|containers) return 0 ;; esac; return 1 ;;
    # make_release_test.sh runs the steps of this guide.
    CONTRIBUTING.md) case "$1" in shell|apps) return 0 ;; esac; return 1 ;;
    # The updater test puts the whole relay into a git repo of its own.
    relay/deploy/gateway/README.md) [ "$1" = updater ]; return ;;
    # A test of "agent-sign connect" compares its settings with this guide, and another one runs the git setup.
    docs/agents.md) case "$1" in go|macos) return 0 ;; esac; return 1 ;;
    relay/deploy/agent-sign-git-setup) [ "$1" != go ] || return 0 ;;
    AGENTS.md|CLAUDE.md|CHANGELOG.md|README.md|SECURITY.md|docs/*.md|app/README.md|relay/README.md|contrib/README.md) return 1 ;;
  esac
  case "$1" in
    go|fuzz)
      case "$2" in
        # Tests load the example settings.
        e2e/phone/*|e2e/config.json|relay/deploy/config.example.json|relay/deploy/macos/config.example.json) return 0 ;;
        app/*|contrib/*|e2e/*|relay/deploy/*|install.sh|allowed_signers) return 1 ;;
      esac ;;
    lint)
      # It reads each Go file and each script, and looks for scripts in all files.
      case "$2" in app/*.swift|allowed_signers) return 1 ;; esac ;;
    e2e)
      case "$2" in app/*|contrib/tests/*|relay/deploy/*|install.sh|allowed_signers) return 1 ;; esac ;;
    updater)
      case "$2" in app/*|contrib/*|e2e/*|install.sh|allowed_signers) return 1 ;; esac ;;
    containers)
      case "$2" in
        # The test of the one command, and its phone.
        e2e/onboarding.sh|e2e/onboarding/*|e2e/phone/*) return 0 ;;
        app/*|e2e/*|install.sh|allowed_signers) return 1 ;;
      esac ;;
    shell)
      case "$2" in
        # Tests of the CI scripts read these two.
        app/AgentSignCore/Package.swift|app/AgentSignCore/Sources/AgentSignCore/Samples/SampleState.swift) return 0 ;;
        app/*.swift) return 1 ;;
      esac ;;
    macos)
      case "$2" in
        # Tests of the desk app read these.
        e2e/config.json|relay/deploy/config.example.json|relay/deploy/macos/config.example.json) return 0 ;;
        relay/deploy/agent-sign-update|relay/deploy/version.sh) return 0 ;;
        app/tests/*|contrib/*|e2e/*|relay/deploy/*) return 1 ;;
      esac ;;
    apps)
      case "$2" in e2e/*|app/AgentSignCore/Tests/*) return 1 ;; esac ;;
    ui)
      case "$2" in
        # app/build.sh takes the version of the app from this script.
        relay/deploy/version.sh) return 0 ;;
        relay/*|contrib/*|e2e/*|install.sh|allowed_signers) return 1 ;;
        # The Mac app, and the tests of other jobs. The iPhone app links only the target AgentSignCore.
        app/desk/*|app/tests/*|app/AgentSignCore/Tests/*) return 1 ;;
        app/AgentSignCore/Sources/AgentSignDeskUI/*|app/AgentSignCore/Sources/agent-sign-desk/*) return 1 ;;
      esac ;;
  esac
  return 0
}

left=$jobs
# answer: prints the line of each job that has none yet, and ends.
answer() {
  local job
  for job in $left; do echo "$job=changed"; done
  exit 0
}
# compare <file with NUL after each changed path> <what passed> <jobs>: prints "same" for the jobs that read none of them.
compare() {
  local path job still="" fresh=" $3 "
  while IFS= read -r -d '' path; do
    for job in $fresh; do
      if reads "$job" "$path"; then fresh=${fresh/ $job / }; fi
    done
  done <"$1"
  for job in $left; do
    if [[ "$fresh" == *" $job "* ]]; then
      echo "$job=same"
      echo "$job: $2 passed with the same files" >&2
    else
      still="$still $job"
    fi
  done
  left=$still
}

# The subject of a release changes the version in each build. HEAD can be a merge that GitHub made, with the release
# below it.
subjects=$(git log --no-show-signature --format=%s "$base..HEAD" 2>/dev/null) || { echo "git cannot compare HEAD with $base" >&2; answer; }
if grep -q '^Agent Sign release: ' <<<"$subjects"; then
  echo "HEAD has a new release" >&2
  answer
fi

T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
git diff --name-only -z --no-renames --no-ext-diff --ignore-submodules=none "$base^{commit}" HEAD -- >"$T/changed" || answer
compare "$T/changed" "$base" "$jobs"
[ -n "$left" ] || exit 0

# Earlier runs. Each question to GitHub that gets no good answer only leaves that run out.
if [ -z "${GITHUB_REPOSITORY:-}" ] || ! command -v gh >/dev/null || ! command -v jq >/dev/null; then answer; fi
api="repos/$GITHUB_REPOSITORY"
# The workflow of an earlier run said which files it tested. So it counts only when its .github is the one of HEAD, or the
# one of the branch that HEAD merges.
github=$(git rev-parse --verify -q HEAD:.github) || answer
github="$github $(git rev-parse --verify -q 'HEAD^2:.github' || true)"
# A run from before the newest release had the version before it.
release=$(git log -1 --no-show-signature --format=%ct --grep='^Agent Sign release: ' HEAD) || answer
# How many parts each job has in ci.yml, as {"fuzz": 5, "ui": 3}. The run has the same file.
parts=$(awk '/^  [a-z0-9-]+:$/ {job = $1; sub(":", "", job); list = 0}
  /^    env:|^    steps:/ {list = 0}
  /^        part: \[.*\]$/ {print job, gsub(",", "") + 1}
  /^        screens:$/ {list = 1}
  list && /^ +- "/ {n[job]++}
  END {for (job in n) print job, n[job]}' .github/workflows/ci.yml |
  jq -Rn '[inputs | split(" ") | {key: .[0], value: (.[1] | tonumber)}] | from_entries') || answer
gh api "$api/actions/workflows/ci.yml/runs?event=pull_request&per_page=100" >"$T/runs" || answer
jq -r --arg r "$GITHUB_REPOSITORY" --arg me "${GITHUB_RUN_ID:-}" --argjson n "$tries" --argjson release "${release:-0}" '($r | split("/")[0]) as $owner
  | [.workflow_runs[]? | select(.event == "pull_request" and .head_repository.full_name == $r
    and .actor.login == $owner and .triggering_actor.login == $owner and (.id | tostring) != $me
    and (.created_at | fromdate) > $release)][:$n][]
  | "\(.id) \(.head_commit.tree_id)"' <"$T/runs" >"$T/ids" || answer
git ls-tree -r -z HEAD | tr '\0\n' '\n\001' | LC_ALL=C sort >"$T/head"
# look <run> <tree of its head commit>: writes the files that it tested, and the jobs that passed, to $T/<run>.
look() {
  local its tested passed t=$T/$1
  mkdir "$t"
  [[ "$2" =~ ^[0-9a-f]{40}$ ]] || return 0
  gh api "$api/git/trees/$2" >"$t/top" || return 0
  its=$(jq -r '.tree[]? | select(.path == ".github") | .sha' <"$t/top") || return 0
  if [ -z "$its" ] || [[ " $github " != *" $its "* ]]; then return 0; fi
  gh api "$api/actions/runs/$1/artifacts?per_page=100" >"$t/kept" || return 0
  # Two runs of all jobs can have tested two trees. Then it is not clear which one a job had.
  tested=$(jq -r '[.artifacts[]? | select(.expired == false) | .name | select(test("^tree-[0-9a-f]{40}$"))[5:]]
    | if length == 1 then .[0] else "" end' <"$t/kept") || return 0
  [ -n "$tested" ] || return 0
  gh api "$api/actions/runs/$1/jobs?filter=latest&per_page=100" >"$t/jobs" || return 0
  # A job in parts has one job for each part, as "fuzz (3)". They count together, and only when each part is there and
  # passed. GitHub calls a job in parts that did not run "fuzz". "ui" needs its build too.
  passed=$(jq -r --argjson parts "$parts" --arg jobs "$jobs" '[.jobs[]?] as $all
    | def ok(f): [$all[] | select(.name | f)] | length > 0 and all(.[]; .conclusion == "success");
    def each($j): ok(startswith($j + " ("))
      and ([$all[].name | select(startswith($j + " ("))] | unique | length) == $parts[$j];
    [$jobs | split(" ")[] | . as $j
      | select(if $parts[$j] then each($j) else ok(. == $j) end)
      | select($j != "ui" or ok(. == "ui-build"))] | join(" ")' <"$t/jobs") || return 0
  [ -n "$passed" ] || return 0
  gh api "$api/git/trees/$tested?recursive=1" >"$t/tree" || return 0
  jq -e '.truncated == false and (.tree | length > 0)' <"$t/tree" >/dev/null || return 0
  # The same lines as from git ls-tree. A path with a line feed has \001 there, as in the list of HEAD.
  jq -r '.tree[] | select(.type != "tree") | "\(.mode) \(.type) \(.sha)\t\(.path | gsub("\n"; "\u0001"))"' <"$t/tree" >"$t/files" || return 0
  LC_ALL=C sort "$t/files" >"$t/then" || return 0
  LC_ALL=C comm -3 "$T/head" "$t/then" | sed "s/^$(printf '\t')//" | cut -f2- | tr '\n\001' '\0\n' >"$t/changed" || return 0
  echo "$passed" >"$t/passed"
}
# All at the same time: each one waits for some answers of GitHub.
while read -r id tree; do look "$id" "$tree" 2>/dev/null & done <"$T/ids"
wait
while read -r id tree; do
  [ -n "$left" ] || break
  [ ! -s "$T/$id/passed" ] || compare "$T/$id/changed" "run $id" "$(cat "$T/$id/passed")"
done <"$T/ids"
answer
