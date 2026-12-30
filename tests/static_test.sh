#!/usr/bin/env bash

set -uo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.." || exit

failures=0
include_untracked=false

case "${1-}" in
  '')
    ;;
  --include-untracked)
    include_untracked=true
    ;;
  *)
    printf 'Usage: %s [--include-untracked]\n' "$0" >&2
    exit 2
    ;;
esac

fail() {
  printf 'FAIL: %s\n' "$1"
  failures=$((failures + 1))
}

pass() {
  printf 'PASS: %s\n' "$1"
}

require_file() {
  if [[ -f "$1" ]]; then
    pass "$1 exists"
  else
    fail "$1 is missing"
  fi
}

require_heading() {
  local heading=$1

  if grep -Fqx "$heading" AGENTS.md 2>/dev/null; then
    pass "AGENTS.md contains $heading"
  else
    fail "AGENTS.md is missing $heading"
  fi
}

require_ignored_path() {
  local ignored_path=$1
  local status

  if git -c core.excludesFile=/dev/null check-ignore -q --no-index -- "$ignored_path"; then
    pass "$ignored_path is ignored"
  else
    status=$?
    if ((status == 1)); then
      fail "$ignored_path must be ignored"
    else
      fail "could not verify ignore rules for $ignored_path"
    fi
  fi
}

require_no_match() {
  local failure_message=$1
  local pass_message=$2
  local status
  shift 2

  if "$@" >/dev/null 2>&1; then
    fail "$failure_message"
  else
    status=$?
    if ((status == 1)); then
      pass "$pass_message"
    else
      fail "$failure_message because the scan exited with status $status"
    fi
  fi
}

git_remote_host() {
  local remote=$1
  local host

  if [[ $remote =~ ^(ssh|git)://([^/@[:space:]]+@)?([^/:[:space:]]+) ]]; then
    host=${BASH_REMATCH[3]}
  elif [[ $remote =~ ^https?://([^/@[:space:]]+@)?([^/:[:space:]]+) ]]; then
    host=${BASH_REMATCH[2]}
  elif [[ $remote =~ ^[[:alnum:]_.-]+@([^:[:space:]]+): ]]; then
    host=${BASH_REMATCH[1]}
  else
    return 1
  fi

  printf '%s' "$host" | LC_ALL=C tr '[:upper:]' '[:lower:]'
}

is_public_git_host() {
  case "$1" in
    github.com|gist.github.com|gitlab.com|bitbucket.org|codeberg.org|git.sr.ht|anthropic.com|code.claude.com|developers.openai.com|docs.github.com|127.0.0.1|localhost)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

require_public_git_hosts() {
  local git_remote_pattern
  local matches
  local public_file
  local remote
  local host
  local status

  git_remote_pattern="(ssh|git)://([^/@[:space:]]+@)?[[:alnum:].-]+(:[[:digit:]]+)?/[^[:space:]<>\"']+|https?://([^/@[:space:]]+@)?[[:alnum:].-]+(:[[:digit:]]+)?/[^[:space:]<>\"']+|[[:alnum:]_.-]+@[[:alnum:].-]+:[^[:space:]<>\"']+"

  for public_file in "${public_files[@]}"; do
    if matches=$(LC_ALL=C grep -IEo "$git_remote_pattern" -- "$public_file"); then
      while IFS= read -r remote; do
        if ! host=$(git_remote_host "$remote"); then
          fail "could not parse a Git remote in $public_file"
          return
        fi
        if ! is_public_git_host "$host"; then
          fail "public files contain a non-public Git host"
          return
        fi
      done <<< "$matches"
    else
      status=$?
      if ((status != 1)); then
        fail "could not scan $public_file for Git remotes"
        return
      fi
    fi
  done

  pass "public files contain only allowlisted public hosts"
}

required_files=(
  .gitignore
  .github/workflows/ci.yml
  LICENSE
  README.md
  SECURITY.md
  dependencies.env
  AGENTS.md
  CLAUDE.md
  docs/multi-repo.md
  docs/removal.md
  docs/tools.md
  docs/workflow.md
  docs/validation.md
  prompts/README.md
  prompts/discovery.md
  prompts/finish.md
  prompts/implementation.md
  prompts/multi-repo.md
  prompts/review.md
  scripts/check.sh
  scripts/validate-live.sh
  scripts/install-full-runtime.sh
  scripts/ensure-cli-tools.sh
  scripts/verify-runtimes.cjs
  tests/cli_tools_test.sh
  tests/runtime_protocol.test.cjs
  tests/live_validation_test.sh
  tests/restore_test.sh
  tests/static_test.sh
)

for required_file in "${required_files[@]}"; do
  require_file "$required_file"
done

required_executables=(
  install.sh
  scripts/check.sh
  scripts/validate-live.sh
  scripts/restore.sh
  tests/install_test.sh
  tests/restore_test.sh
  tests/static_test.sh
  tests/live_validation_test.sh
)

for required_executable in "${required_executables[@]}"; do
  if [[ -x $required_executable ]]; then
    pass "$required_executable is executable"
  else
    fail "$required_executable is not executable"
  fi
done

if [[ -f CLAUDE.md ]] && grep -Fqx '@AGENTS.md' CLAUDE.md; then
  pass "CLAUDE.md imports AGENTS.md"
else
  fail "CLAUDE.md must contain an @AGENTS.md import"
fi

required_readme_text=(
  './install.sh'
  './install.sh --full'
  './install.sh --dry-run'
  './scripts/restore.sh latest'
  'https://github.com/doyled-it/doyled-it-skills'
  'https://github.com/obra/superpowers'
  'https://github.com/colbymchenry/codegraph'
  'docs/workflow.md'
  'docs/multi-repo.md'
  'prompts/README.md'
)

for required_text in "${required_readme_text[@]}"; do
  if [[ -f README.md ]] && grep -Fq -- "$required_text" README.md; then
    pass "README.md contains $required_text"
  else
    fail "README.md is missing $required_text"
  fi
done

required_headings=(
  '## Repository state'
  '## Programs and roadmaps'
  '## CodeGraph'
  '## Development workflow'
  '## Test-driven development'
  '## Cross-repository changes'
  '## Git workflow'
  '## Verification'
  '## Instruction maintenance'
  '## Human decisions'
  '## Writing'
)

for required_heading in "${required_headings[@]}"; do
  require_heading "$required_heading"
done

if grep -Fq 'roadmap:roadmap' AGENTS.md; then
  pass 'canonical instructions name the native roadmap skill'
else
  fail 'canonical instructions must route program work to roadmap:roadmap'
fi

index_policy_files=(
  AGENTS.md
  README.md
  SECURITY.md
  docs/workflow.md
  docs/tools.md
  prompts/discovery.md
  prompts/implementation.md
)

for policy_file in "${index_policy_files[@]}"; do
  if grep -Eiq 'mandatory[^.]*index|index[^.]*mandatory' -- "$policy_file"; then
    pass "$policy_file makes indexing mandatory"
  else
    fail "$policy_file does not make indexing mandatory"
  fi
  if grep -Eiq 'clos(e|es|ing) (missing-index |index )gaps|overrides (automatic indexing|that default)|development default' -- "$policy_file"; then
    fail "$policy_file still treats indexing as an overridable default"
  else
    pass "$policy_file avoids default-indexing wording"
  fi
done

required_index_policy=(
  'without asking'
  'after pulls, branch switches, and structural changes'
  'prohibition on all writes'
  'is tool guidance, not an operator restriction'
  'A source-read-only task still creates and syncs the index'
  'with no behavior change does not need an index'
)

for required_policy in "${required_index_policy[@]}"; do
  if grep -Fq -- "$required_policy" AGENTS.md; then
    pass "AGENTS.md index policy contains: $required_policy"
  else
    fail "AGENTS.md index policy is missing: $required_policy"
  fi
done

# shellcheck disable=SC2016  # literal backticks are the text being pinned
required_orchestration_policy=(
  "roadmap skill's levels reference"
  'needs roadmap 1.2.0 or newer'
  'one level 1 owner per program'
  'a level 2 lead per active epic'
  'model and effort per level and the parallel epic cap'
  "tiers the user's instructions already pin"
  'reuse it in every later session, brief, and handoff'
  'Only level 1 asks the user.'
  'consequential decisions to level 1 with a recommendation'
  'scope or dependency changes, cross-epic interfaces'
  'permission prompt with a reason'
  'with the exact command and a recommendation'
  'Fit ceremony to risk.'
  'security, credentials, data migrations, user-facing UI, cross-epic interfaces'
  'every gate still passes on its own evidence'
  'Run targeted tests per task and the full check once per issue, before its review gate and before any completion claim'
  'Refactor only while the focused tests for the change remain green'
  'the relevant full suite once per issue'
  'only as one `env -i HOME=<scratch>` command'
  'throwaway HOME'
  'prints HOME first'
  'by mtime'
  'against file times'
  'merge steward under level 1'
  'two or more epics or streams land on one base branch'
  'only under authority level 1 recorded'
  'stays off with one active epic'
)

for required_policy in "${required_orchestration_policy[@]}"; do
  if grep -Fq -- "$required_policy" AGENTS.md; then
    pass "AGENTS.md orchestration policy contains: $required_policy"
  else
    fail "AGENTS.md orchestration policy is missing: $required_policy"
  fi
done

# The sandbox rule lives under Verification, not in the development workflow sequence.
if awk '/^## /{sec=$0} /env -i HOME=<scratch>/{print sec}' AGENTS.md | grep -Fxq '## Verification'; then
  pass 'AGENTS.md sandbox rule sits under Verification'
else
  fail 'AGENTS.md sandbox rule must sit under Verification'
fi

# Policy text names no model: no Claude or GPT ids, bare tier names, or other vendor ids.
if grep -Eiq 'claude-|gpt-[0-9]|gemini-|codex-[a-z0-9]|\b(fable|opus|sonnet|haiku)\b|\bo[0-9]\b' AGENTS.md; then
  fail 'AGENTS.md must state orchestration policy without model ids or tier names'
else
  pass 'AGENTS.md states orchestration policy without model ids or tier names'
fi

orchestration_doc_text=(
  'docs/workflow.md|follow the levels reference in the roadmap skill'
  'docs/workflow.md|needs roadmap 1.2.0 or newer'
  'docs/workflow.md|Only level 1 asks the user.'
  'docs/workflow.md|Fit ceremony to risk.'
  'docs/workflow.md|env -i HOME=<scratch>'
  'docs/workflow.md|level 1 adds a merge steward'
  'docs/workflow.md|full suite once per issue'
  'docs/tools.md|needs roadmap 1.2.0 or newer'
  'docs/tools.md|Roadmap 1.2.0 shipped in doyled-it/doyled-it-skills#16.'
  'README.md|orchestration levels'
  'README.md|roadmap 1.2.0 or newer'
)

for doc_entry in "${orchestration_doc_text[@]}"; do
  doc_file=${doc_entry%%|*}
  doc_text=${doc_entry#*|}
  if grep -Fq -- "$doc_text" "$doc_file"; then
    pass "$doc_file documents: $doc_text"
  else
    fail "$doc_file does not document: $doc_text"
  fi
done

required_ignored_paths=(
  .env
  nested/.env.production
  nested/signing.key
  nested/private.pem
  nested/service-account.json
  nested/.claude/state.json
  nested/.codex/state.json
  nested/.agents/state.json
  nested/.aws/credentials
)

for required_ignored_path in "${required_ignored_paths[@]}"; do
  require_ignored_path "$required_ignored_path"
done

public_files=()
file_list=$(mktemp "${TMPDIR:-/tmp}/agentic-dev-static.XXXXXX") || {
  fail "could not create the temporary file list"
  file_list=''
}

if [[ -n $file_list ]]; then
  trap 'rm -f -- "$file_list"' EXIT

  if $include_untracked; then
    if ! git ls-files -z --cached --others --exclude-standard -- >"$file_list"; then
      fail "could not enumerate tracked and untracked files"
    fi
  elif ! git ls-files -z --cached -- >"$file_list"; then
    fail "could not enumerate tracked files"
  fi

  while IFS= read -r -d '' public_file; do
    public_files+=("$public_file")
  done <"$file_list"
fi

for public_file in "${public_files[@]}"; do
  public_basename=${public_file##*/}
  case "$public_basename" in
    design.md|*-design.md|plan.md|*-plan.md)
      fail "$public_file is not safe to publish"
      ;;
  esac
  case "/$public_file" in
    *transcript*|*.jsonl|*/.claude/*|*/.codex/*|*/.agents/*|*/.aws/*)
      fail "$public_file is not safe to publish"
      ;;
  esac
done

if ((${#public_files[@]} > 0)); then
  em_dash=$(printf '\342\200\224')
  absolute_home_pattern='/'"Users/"'|/'"home/"'[[:alnum:]_.-]+/'
  credential_pattern='g'"h[pousr]_[[:alnum:]]{20,}"'|github_pat_[[:alnum:]_]{20,}|glp'"at-[[:alnum:]_-]{20,}"'|sk-'"[[:alnum:]_-]{20,}"'|api[_-]?key[[:space:]]*=[[:space:]]*[^[:space:]]+|A(KIA|SIA)[A-Z0-9]{16}|-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----'

  require_no_match \
    "public files contain an em dash" \
    "public files contain no em dash" \
    env LC_ALL=C grep -IFn "$em_dash" -- "${public_files[@]}"

  require_no_match \
    "public files contain an absolute home path" \
    "public files contain no absolute home paths" \
    env LC_ALL=C grep -IEn "$absolute_home_pattern" -- "${public_files[@]}"

  require_no_match \
    "public files contain a credential-like value" \
    "public files contain no credential-like values" \
    env LC_ALL=C grep -IEn "$credential_pattern" -- "${public_files[@]}"

  require_public_git_hosts
else
  fail "no files were available for public-safety scanning"
fi

if ((failures > 0)); then
  printf '\n%d static check(s) failed\n' "$failures"
  exit 1
fi

printf '\nAll static checks passed\n'
