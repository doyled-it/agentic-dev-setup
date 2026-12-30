#!/usr/bin/env bash

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REAL_NODE=$(command -v node)
export REAL_NODE
SANDBOXES=()

cleanup() {
  local sandbox
  for sandbox in "${SANDBOXES[@]}"; do
    rm -rf -- "$sandbox"
  done
}
trap cleanup EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

pass() {
  printf 'PASS: %s\n' "$1"
}

assert_file_contains() {
  local file=$1
  local expected=$2
  grep -Fq -- "$expected" "$file" || fail "$file does not contain: $expected"
}

assert_log_contains() {
  assert_file_contains "$MOCK_LOG" "$1"
}

assert_orchestration_levels_routed() {
  local file=$1
  assert_file_contains "$file" "roadmap skill's levels reference"
  assert_file_contains "$file" 'Only level 1 asks the user.'
  assert_file_contains "$file" 'Fit ceremony to risk.'
  assert_file_contains "$file" 'throwaway HOME'
  assert_file_contains "$file" 'prints HOME first'
  assert_file_contains "$file" 'needs roadmap 1.2.0 or newer'
  assert_file_contains "$file" 'merge steward under level 1'
}

assert_path_absent() {
  [[ ! -e $1 && ! -L $1 ]] || fail "$1 should be absent"
}

settings_without_marketplaces() {
  "$REAL_NODE" -e "const s=JSON.parse(require('fs').readFileSync(process.argv[1],'utf8'));delete s.extraKnownMarketplaces;console.log(JSON.stringify(s))" "$1"
}

seed_unrelated_configuration() {
  mkdir -p "$TEST_HOME/.claude/plugins" "$TEST_HOME/.codex"
  printf '%s\n' '{"hooks":{"Notification":[{"hooks":[{"type":"command","command":"notify-user"}]}]},"enabledPlugins":{"personal@other":true}}' >"$TEST_HOME/.claude/settings.json"
  printf '%s\n' '{"version":2,"plugins":{"personal@other":[{"scope":"user","installPath":"relative/plugin"}]}}' >"$TEST_HOME/.claude/plugins/installed_plugins.json"
  printf '%s\n' 'notify = ["notify-user"]' '[plugins."personal@other"]' 'enabled = true' >"$TEST_HOME/.codex/config.toml"
  cp "$TEST_HOME/.claude/settings.json" "$TEST_SANDBOX/settings.before"
  settings_without_marketplaces "$TEST_HOME/.claude/settings.json" >"$TEST_SANDBOX/settings.before.stripped"
  cp "$TEST_HOME/.claude/plugins/installed_plugins.json" "$TEST_SANDBOX/plugins.before"
  cp "$TEST_HOME/.codex/config.toml" "$TEST_SANDBOX/config.before"
}

assert_unrelated_configuration_preserved() {
  settings_without_marketplaces "$TEST_HOME/.claude/settings.json" | cmp -s - "$TEST_SANDBOX/settings.before.stripped" || fail 'Claude notification/plugin settings changed'
  cmp -s "$TEST_HOME/.claude/plugins/installed_plugins.json" "$TEST_SANDBOX/plugins.before" || fail 'unrelated Claude plugin registration changed'
  cmp -s "$TEST_HOME/.codex/config.toml" "$TEST_SANDBOX/config.before" || fail 'Codex notification/plugin configuration changed'
}

assert_external_instruction_text_preserved() {
  local runtime=$1
  local file=$2
  awk '
    $0 == "<!-- BEGIN agentic-dev-setup -->" { skipping=1; next }
    $0 == "<!-- END agentic-dev-setup -->" { skipping=0; next }
    !skipping { print }
  ' "$file" >"$TEST_SANDBOX/$runtime.external"
  printf 'keep %s\nkeep %s suffix\n' "$runtime" "$runtime" >"$TEST_SANDBOX/$runtime.expected"
  cmp -s "$TEST_SANDBOX/$runtime.external" "$TEST_SANDBOX/$runtime.expected" || fail "$runtime external instruction text changed"
}

new_sandbox() {
  TEST_SANDBOX=$(mktemp -d "${TMPDIR:-/tmp}/agentic-dev-install.XXXXXX")
  SANDBOXES+=("$TEST_SANDBOX")
  TEST_HOME="$TEST_SANDBOX/home with spaces"
  TEST_BIN="$TEST_SANDBOX/bin"
  MOCK_LOG="$TEST_SANDBOX/commands.log"
  export TEST_SANDBOX TEST_HOME TEST_BIN MOCK_LOG
  MOCK_ROOT="$ROOT/tests/fixtures/doyled-it-marketplace"
  export MOCK_ROOT
  mkdir -p "$TEST_HOME" "$TEST_BIN"
  : >"$MOCK_LOG"
  # The shim expands REAL_NODE when it runs, not when it is written.
  # shellcheck disable=SC2016
  printf '#!/usr/bin/env bash\nexec "$REAL_NODE" "$@"\n' >"$TEST_BIN/node"
  chmod +x "$TEST_BIN/node"
}

# Seed an agent's inventory of other-marketplace plugins and registered marketplaces.
seed_legacy() {
  local host=$1
  local plugins=$2
  local marketplaces=$3
  printf '%s\n' "$plugins" | tr ' ' '\n' >"$TEST_SANDBOX/legacy-$host"
  printf '%s\n' "$marketplaces" | tr ' ' '\n' >"$TEST_SANDBOX/legacy-mp-$host"
}

legacy_plugins_left() {
  cat "$TEST_SANDBOX/legacy-$1"
}

legacy_marketplaces_left() {
  cat "$TEST_SANDBOX/legacy-mp-$1"
}

closure_ids() {
  "$REAL_NODE" "$MOCK_ROOT/scripts/plugin-set.cjs" "$@"
}

write_recording_mock() {
  local name=$1
  local path="$TEST_BIN/$name"
  cat >"$path" <<'MOCK'
#!/usr/bin/env bash
printf '%s %s\n' "$(basename "$0")" "$*" >>"$MOCK_LOG"
printf '%s argc=%s' "$(basename "$0")" "$#" >>"$MOCK_LOG"
arg_number=1
for arg in "$@"; do
  printf ' arg%s=<%s>' "$arg_number" "$arg" >>"$MOCK_LOG"
  arg_number=$((arg_number + 1))
done
printf '\n' >>"$MOCK_LOG"
prog=$(basename "$0")
if [[ ${MOCK_HANG_LIST:-} == "$prog" && ${1-} == plugin && ${2-} == list ]]; then exec sleep 20; fi
if [[ ${MOCK_HANG_BARE_LIST:-} == "$prog" && $# -eq 3 && ${1-} == plugin && ${2-} == list ]]; then exec sleep 20; fi
if [[ ${MOCK_HANG_MP_LIST:-} == "$prog" && -f $TEST_SANDBOX/$prog-installed && ${1-} == plugin && ${2-} == marketplace && ${3-} == list ]]; then exec sleep 20; fi
if [[ -n ${MOCK_DISABLE_FROM_LIST:-} && ${1-} == plugin && ${2-} == list ]]; then
  list_count=$(cat "$TEST_SANDBOX/list-count-$prog" 2>/dev/null || echo 0)
  printf '%s\n' $((list_count + 1)) >"$TEST_SANDBOX/list-count-$prog"
fi
repo=${MOCK_MP_REPO:-doyled-it/doyled-it-skills}
if [[ ${MOCK_RETIRED_PLUGINS:-false} == local && ${1-} == plugin && ${2-} == uninstall ]]; then
  printf 'Plugin "%s" is installed in local scope, not user. Use --scope local to uninstall.\n' "${3-}" >&2
  exit 1
fi
if [[ ${1-} == plugin && ${2-} == marketplace && ${3-} == add ]]; then
  : >"$TEST_SANDBOX/mp-$prog"
  if [[ $prog == claude ]]; then
    mkdir -p "$HOME/.claude"
    "$REAL_NODE" - "$HOME/.claude/settings.json" "$repo" <<'JS'
const fs = require('node:fs');
const [file, repo] = process.argv.slice(2);
let s = {};
if (fs.existsSync(file)) { try { s = JSON.parse(fs.readFileSync(file, 'utf8')); } catch { process.exit(0); } }
s.extraKnownMarketplaces = { ...(s.extraKnownMarketplaces ?? {}), 'doyled-it-skills': { source: { source: 'github', repo } } };
fs.writeFileSync(file, JSON.stringify(s, null, 2));
JS
  fi
  exit 0
fi
if [[ ${1-} == plugin && ${2-} == marketplace && ${3-} == list && -f $TEST_SANDBOX/legacy-mp-$prog ]]; then
  ours=no
  [[ ! -f $TEST_SANDBOX/mp-$prog ]] || ours=yes
  "$REAL_NODE" - "$prog" "$ours" "$TEST_SANDBOX/legacy-mp-$prog" "$repo" "$MOCK_ROOT" <<'JS'
const fs = require('node:fs');
const [prog, ours, file, repo, root] = process.argv.slice(2);
const entries = [];
if (ours === 'yes') {
  entries.push(prog === 'claude' ?
    { name: 'doyled-it-skills', source: 'github', repo, installLocation: root } :
    { name: 'doyled-it-skills', root, marketplaceSource: { sourceType: 'git', source: `https://github.com/${repo}.git` } });
}
for (const name of fs.readFileSync(file, 'utf8').split('\n').filter(Boolean)) entries.push({ name });
console.log(JSON.stringify(prog === 'claude' ? entries : { marketplaces: entries }));
JS
  exit 0
fi
if [[ ${1-} == plugin && ${2-} == marketplace && ${3-} == list ]]; then
  if [[ -f $TEST_SANDBOX/mp-$prog || ${MOCK_MP_PRESENT:-false} == true ]]; then
    if [[ $prog == claude ]]; then
      printf '[{"name":"doyled-it-skills","source":"github","repo":"%s","installLocation":"%s"}]\n' "$repo" "$MOCK_ROOT"
    else
      printf '{"marketplaces":[{"name":"doyled-it-skills","root":"%s","marketplaceSource":{"sourceType":"git","source":"https://github.com/%s.git"}}]}\n' "$MOCK_ROOT" "$repo"
    fi
  else
    if [[ $prog == claude ]]; then printf '[]\n'; else printf '{"marketplaces":[]}\n'; fi
  fi
  exit 0
fi
if [[ -n ${MOCK_FAIL_REMOVE:-} && ${1-} == plugin && ( ${2-} == uninstall || ${2-} == remove ) && ${3-} == "$MOCK_FAIL_REMOVE" ]]; then exit 1; fi
if [[ ${1-} == plugin && ( ${2-} == uninstall || ${2-} == remove ) && -f $TEST_SANDBOX/legacy-$prog ]]; then
  grep -vxF -- "${3-}" "$TEST_SANDBOX/legacy-$prog" >"$TEST_SANDBOX/legacy-$prog.tmp" || true
  mv "$TEST_SANDBOX/legacy-$prog.tmp" "$TEST_SANDBOX/legacy-$prog"
  exit 0
fi
if [[ ${1-} == plugin && ${2-} == marketplace && ${3-} == remove && -f $TEST_SANDBOX/legacy-mp-$prog ]]; then
  grep -vxF -- "${4-}" "$TEST_SANDBOX/legacy-mp-$prog" >"$TEST_SANDBOX/legacy-mp-$prog.tmp" || true
  mv "$TEST_SANDBOX/legacy-mp-$prog.tmp" "$TEST_SANDBOX/legacy-mp-$prog"
  exit 0
fi
if [[ $prog == codex && ${1-} == plugin && ${2-} == add && ${3-} != "${MOCK_FAIL_CODEX_ADD:-none}" && ${3-} != "${MOCK_UNRECORDED_CODEX_ADD:-none}" ]]; then printf '%s\n' "${3-}" >>"$TEST_SANDBOX/codex-installed"; fi
if [[ ${1-} == plugin && ${2-} == list && -f $TEST_SANDBOX/legacy-$prog && ${MOCK_BAD_LIST:-} == '' ]]; then
  { { sort -u "$TEST_SANDBOX/$prog-installed" 2>/dev/null || true; } | sed "s/\$/|${MOCK_INSTALLED_SCOPE:-user}/"; cat "$TEST_SANDBOX/legacy-$prog"; } | "$REAL_NODE" -e "const ids=require('fs').readFileSync(0,'utf8').split('\n').filter(Boolean);const [prog,disableFrom,count,disabled]=process.argv.slice(1);const off=disableFrom!==''&&Number(count)>=Number(disableFrom);console.log(JSON.stringify(prog==='claude'?ids.map(raw=>{const [id,scope='user']=raw.split('|');return {id,enabled:!(off&&id===disabled),scope};}):{installed:ids.map(raw=>raw.split('|')[0]).map(pluginId=>({pluginId,installed:true}))}))" "$prog" "${MOCK_DISABLE_FROM_LIST:-}" "$(cat "$TEST_SANDBOX/list-count-$prog" 2>/dev/null || echo 0)" "${MOCK_DISABLE_ID:-}"
  exit 0
fi
if [[ $prog == codex && ${1-} == plugin && ${2-} == add && ${3-} == "${MOCK_FAIL_CODEX_ADD:-none}" ]]; then exit 11; fi
if [[ $prog == claude && ${1-} == plugin && ${2-} == install && ${3-} == "${MOCK_FAIL_CLAUDE_INSTALL:-none}" ]]; then exit 12; fi
if [[ ${1-} == plugin && ${2-} == list && ${MOCK_BAD_LIST:-} == fail ]]; then exit 13; fi
if [[ ${1-} == plugin && ${2-} == list && ${MOCK_BAD_LIST:-} == garbage ]]; then printf 'this is not json\n'; exit 0; fi
if [[ $prog == claude && ${1-} == plugin && ${2-} == marketplace && ${3-} == update && -f $HOME/.claude/settings.json ]]; then
  "$REAL_NODE" -e "const fs=require('fs');const f=process.argv[1];const s=JSON.parse(fs.readFileSync(f,'utf8'));for(const m of Object.values(s.extraKnownMarketplaces??{}))delete m.autoUpdate;fs.writeFileSync(f,JSON.stringify(s,null,2))" "$HOME/.claude/settings.json"
  exit 0
fi
if [[ $prog == claude && ${1-} == plugin && ${2-} == install && ${MOCK_SKIP_INSTALL:-false} == true ]]; then exit 0; fi
if [[ $prog == claude && ${1-} == plugin && ${2-} == install ]]; then
  name=${3%@*}
  "$REAL_NODE" "$MOCK_ROOT/scripts/plugin-set.cjs" "$name" >>"$TEST_SANDBOX/claude-installed"
  exit 0
fi
if [[ $prog == codex && ${1-} == plugin && ${2-} == list && ${MOCK_DUPES:-false} == true ]]; then
  printf '{"installed":[{"pluginId":"superpowers@superpowers-marketplace","installed":true}]}\n'
  exit 0
fi
if [[ $prog == claude && ${1-} == plugin && ${2-} == list && -f $TEST_SANDBOX/claude-installed ]]; then
  { sort -u "$TEST_SANDBOX/claude-installed"; [[ ${MOCK_DUPES:-false} != true ]] || printf 'superpowers@superpowers-marketplace\n'; } | "$REAL_NODE" -e "const ids=require('fs').readFileSync(0,'utf8').split('\n').filter(Boolean);console.log(JSON.stringify(ids.map(id=>({id,enabled:true}))))"
  exit 0
fi
if [[ ${1-} == plugin && ${2-} == list ]]; then
  if [[ ${MOCK_RETIRED_PLUGINS:-false} == true || ${MOCK_RETIRED_PLUGINS:-false} == local ]]; then
    if [[ $(basename "$0") == claude ]]; then
      if [[ ${MOCK_RETIRED_PLUGINS} == local ]]; then
        printf '[{"id":"context7@claude-plugins-official","scope":"local"},{"id":"playwright@claude-plugins-official","scope":"local"}]\n'
      else
        printf '[{"id":"context7@claude-plugins-official","scope":"user"},{"id":"playwright@claude-plugins-official"}]\n'
      fi
    else
      printf '{"installed":[{"pluginId":"context7@claude-plugins-official","installed":true},{"pluginId":"playwright@claude-plugins-official","installed":true},{"pluginId":"claude-security@claude-plugins-official","installed":true}]}\n'
    fi
    exit 0
  fi
  if [[ $(basename "$0") == claude ]]; then printf '[]\n'; else printf '{"installed":[]}\n'; fi
fi
if [[ ${1-} == mcp && ${2-} == get ]]; then
  if [[ $(basename "$0") == claude && -f $HOME/claude-existing.txt ]]; then cat "$HOME/claude-existing.txt"; exit 0; fi
  exit 1
fi
exit 0
MOCK
  chmod +x "$path"
}

write_npm_mock() {
  local path="$TEST_BIN/npm"
  cat >"$path" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'npm %s\n' "$*" >>"$MOCK_LOG"
mkdir -p "$HOME/.local/bin"
cat >"$HOME/.local/bin/codegraph" <<'CODEGRAPH'
#!/usr/bin/env bash
printf 'codegraph %s\n' "$*" >>"$MOCK_LOG"
CODEGRAPH
chmod +x "$HOME/.local/bin/codegraph"
MOCK
  chmod +x "$path"
}

write_instruction_mutating_codegraph_mock() {
  cat >"$TEST_BIN/codegraph" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'codegraph %s\n' "$*" >>"$MOCK_LOG"
if [[ ${1:-} == install ]]; then
  mkdir -p "$HOME/.claude" "$HOME/.codex"
  for target in "$HOME/.claude/CLAUDE.md" "$HOME/.codex/AGENTS.md"; do
    printf '%s\n' '<!-- CODEGRAPH_START -->' 'Skip it when there is no index; indexing is the operator choice.' '<!-- CODEGRAPH_END -->' >>"$target"
  done
  if [[ ${FAIL_REGISTRATION:-false} == true ]]; then exit 8; fi
fi
MOCK
  chmod +x "$TEST_BIN/codegraph"
}

write_full_runtime_mocks() {
  write_recording_mock gh
  cat >"$TEST_BIN/python3" <<'MOCK'
#!/usr/bin/env bash
printf 'Python 3.12.0\n'
MOCK
  cat >"$TEST_BIN/curl" <<'MOCK'
#!/usr/bin/env bash
printf 'unexpected network download in installer unit test\n' >&2
exit 91
MOCK
  chmod +x "$TEST_BIN/python3" "$TEST_BIN/curl"
  cat >"$TEST_BIN/node" <<'MOCK'
#!/usr/bin/env bash
if [[ ${1-} == --version ]]; then printf '%s\n' "${MOCK_NODE_VERSION:-v24.15.0}"; exit 0; fi
if [[ ${1-} == */verify-runtimes.cjs ]]; then
  printf 'runtime protocol verification\n' >>"$MOCK_LOG"
  exit 0
fi
exec "$REAL_NODE" "$@"
MOCK
  cat >"$TEST_BIN/npm" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'npm %s\n' "$*" >>"$MOCK_LOG"
runtime="$HOME/npm-runtime"
case "$*" in
  'prefix -g') printf '%s\n' "$runtime"; exit 0 ;;
  'root -g') printf '%s/node_modules\n' "$runtime"; exit 0 ;;
  'list -g --depth=0 --json')
    if [[ -f $runtime/versions.json ]]; then cat "$runtime/versions.json"; else printf '{}\n'; fi
    exit 0 ;;
esac
[[ ${FAIL_RUNTIME_DOWNLOAD:-false} != true ]] || exit 19
mkdir -p "$runtime/bin" "$runtime/node_modules/@playwright/mcp"
for binary in pyright-langserver typescript-language-server; do
  printf '#!/bin/sh\nexit 0\n' >"$runtime/bin/$binary"
  chmod +x "$runtime/bin/$binary"
done
cat >"$runtime/node_modules/@playwright/mcp/package.json" <<'JSON'
{"name":"@playwright/mcp","main":"index.js"}
JSON
cat >"$runtime/node_modules/@playwright/mcp/index.js" <<'JS'
module.exports.chromium = { executablePath: () => require('node:path').join(process.env.HOME, 'chromium binary') };
JS
mkdir -p "$runtime/node_modules/@playwright/mcp/node_modules/playwright"
cp "$runtime/node_modules/@playwright/mcp/index.js" "$runtime/node_modules/@playwright/mcp/node_modules/playwright/index.js"
cat >"$runtime/node_modules/@playwright/mcp/cli.js" <<'JS'
require('node:fs').writeFileSync(require('node:path').join(process.env.HOME, 'chromium binary'), '', {mode: 0o755});
JS
printf '{"dependencies":{"pyright":{"version":"1.1.414"},"typescript-language-server":{"version":"6.0.2"},"typescript":{"version":"6.0.3"},"@playwright/mcp":{"version":"0.0.83"}}}\n' >"$runtime/versions.json"
MOCK
  chmod +x "$TEST_BIN/node" "$TEST_BIN/npm"
}

write_failing_claude_mock() {
  local mode=$1
  local path="$TEST_BIN/claude"
  cat >"$path" <<MOCK
#!/usr/bin/env bash
set -euo pipefail
mode='$mode'
printf 'claude %s\n' "\$*" >>"\$MOCK_LOG"
if [[ \$* == 'plugin list --json' ]]; then printf '[]\n'; exit 0; fi
if [[ \$* == 'plugin marketplace list --json' ]]; then
  case "\$mode" in
    update-fail)
      printf '%s\n' '[{"name":"doyled-it-skills","repo":"doyled-it/doyled-it-skills"}]'
      ;;
    mismatch)
      printf '%s\n' '[{"name":"doyled-it-skills","repo":"example/wrong-source"},{"name":"other","repo":"doyled-it/doyled-it-skills"}]'
      ;;
    *)
      printf '%s\n' '[]'
      ;;
  esac
  exit 0
fi
if [[ \$mode == add-fail && \$* == 'plugin marketplace add doyled-it/doyled-it-skills' ]]; then
  exit 7
fi
if [[ \$mode == update-fail && \$* == 'plugin marketplace update doyled-it-skills' ]]; then
  exit 8
fi
if [[ \$mode == core-fail && \$* == 'plugin install development-loop@doyled-it-skills -y' ]]; then
  exit 9
fi
exit 0
MOCK
  chmod +x "$path"
}

run_install() {
  env HOME="$TEST_HOME" PATH="$TEST_BIN:$TEST_HOME/npm-runtime/bin:/usr/bin:/bin" MOCK_LOG="$MOCK_LOG" \
    bash "$ROOT/install.sh" "$@"
}

backup_count() {
  local backup_root="$TEST_HOME/.config/agentic-dev-setup/backups"
  if [[ ! -d $backup_root ]]; then
    printf '0\n'
    return
  fi
  find "$backup_root" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' '
}

file_mode() {
  case "$(uname -s)" in
    Darwin|FreeBSD)
      stat -f '%Lp' "$1"
      ;;
    *)
      stat -c '%a' "$1"
      ;;
  esac
}

latest_backup() {
  find "$TEST_HOME/.config/agentic-dev-setup/backups" -mindepth 1 -maxdepth 1 -type d ! -name '.pending-*' | sort | tail -1
}

scenario_core_install_is_native_reversible_and_idempotent() {
  local before_count
  local after_count
  local claude_file
  local codex_file
  local canonical_file
  local codex_expected

  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_npm_mock

  seed_unrelated_configuration
  claude_file="$TEST_HOME/.claude/CLAUDE.md"
  codex_file="$TEST_HOME/.codex/AGENTS.md"
  canonical_file="$TEST_HOME/.config/agentic-dev-setup/AGENTS.md"
  mkdir -p "$(dirname "$claude_file")" "$(dirname "$codex_file")"
  printf '%s\n' 'keep claude' '<!-- BEGIN agentic-dev-setup -->' 'old setup' '<!-- END agentic-dev-setup -->' 'keep claude suffix' >"$claude_file"
  printf '%s\n' 'keep codex' '<!-- BEGIN agentic-dev-setup -->' 'old setup' '<!-- END agentic-dev-setup -->' 'keep codex suffix' >"$codex_file"
  cp "$claude_file" "$TEST_SANDBOX/claude.original"
  cp "$codex_file" "$TEST_SANDBOX/codex.original"
  chmod 0600 "$claude_file" "$codex_file"

  run_install >"$TEST_SANDBOX/install.out"

  [[ $(grep -c '^claude plugin marketplace add ' "$MOCK_LOG") == 1 ]] || fail 'Claude must add exactly one marketplace'
  [[ $(grep -c '^codex plugin marketplace add ' "$MOCK_LOG") == 1 ]] || fail 'Codex must add exactly one marketplace'
  assert_log_contains 'claude plugin marketplace add doyled-it/doyled-it-skills'
  assert_log_contains 'codex plugin marketplace add doyled-it/doyled-it-skills --ref main'
  if grep -Eq 'superpowers-marketplace|claude-plugins-official|obra/superpowers' "$MOCK_LOG"; then fail 'installer touched a second marketplace'; fi
  assert_log_contains 'claude plugin install development-loop@doyled-it-skills -y'
  assert_log_contains 'claude plugin install roadmap@doyled-it-skills -y'
  assert_log_contains 'claude plugin install superpowers@doyled-it-skills -y'
  codex_expected=$(closure_ids development-loop roadmap | sed 's/.*/codex plugin add &/')
  [[ $(grep '^codex plugin add ' "$MOCK_LOG" | sed -n '1,$p') == "$codex_expected" ]] || fail 'Codex did not add the exact dependency-ordered set'
  assert_file_contains "$TEST_HOME/.claude/settings.json" '"autoUpdate": true'
  assert_log_contains 'codex features enable multi_agent'
  assert_log_contains 'codegraph telemetry off'
  assert_log_contains 'codegraph install --yes --target claude,codex'
  if grep -Eq '^codegraph (init|sync)( |$)' "$MOCK_LOG"; then
    fail 'default install must not index or sync a repository'
  fi

  cmp -s "$ROOT/AGENTS.md" "$canonical_file" || fail 'canonical AGENTS.md copy differs'
  assert_file_contains "$canonical_file" 'roadmap:roadmap'
  assert_file_contains "$codex_file" 'roadmap:roadmap'
  assert_orchestration_levels_routed "$canonical_file"
  assert_orchestration_levels_routed "$codex_file"
  assert_unrelated_configuration_preserved
  assert_external_instruction_text_preserved claude "$claude_file"
  assert_external_instruction_text_preserved codex "$codex_file"
  assert_file_contains "$claude_file" 'keep claude'
  assert_file_contains "$claude_file" '<!-- BEGIN agentic-dev-setup -->'
  assert_file_contains "$claude_file" "@$TEST_SANDBOX/home\\ with\\ spaces/.config/agentic-dev-setup/AGENTS.md"
  assert_file_contains "$codex_file" 'keep codex'
  assert_file_contains "$codex_file" '<!-- BEGIN agentic-dev-setup -->'
  assert_file_contains "$codex_file" '# Agent Instructions'
  [[ $(backup_count) == 1 ]] || fail 'first changed install must create one backup transaction'
  [[ -f $(latest_backup)/COMPLETE ]] || fail 'backup transaction is missing its completion marker'
  [[ $(file_mode "$(latest_backup)") == 700 ]] || fail 'backup transaction permissions are too broad'
  [[ $(file_mode "$(latest_backup)/manifest") == 600 ]] || fail 'backup manifest permissions are too broad'
  [[ $(file_mode "$claude_file") == 600 ]] || fail 'Claude instruction permissions were broadened'
  [[ $(file_mode "$codex_file") == 600 ]] || fail 'Codex instruction permissions were broadened'
  [[ $(file_mode "$canonical_file") == 600 ]] || fail 'canonical instruction permissions are too broad'

  before_count=$(backup_count)
  cp "$claude_file" "$TEST_SANDBOX/claude.first"
  cp "$codex_file" "$TEST_SANDBOX/codex.first"
  cp "$canonical_file" "$TEST_SANDBOX/canonical.first"
  run_install >"$TEST_SANDBOX/install.second.out"
  after_count=$(backup_count)
  [[ $before_count == "$after_count" ]] || fail 'idempotent install created another backup'
  cmp -s "$claude_file" "$TEST_SANDBOX/claude.first" || fail 'Claude instructions changed on second install'
  cmp -s "$codex_file" "$TEST_SANDBOX/codex.first" || fail 'Codex instructions changed on second install'
  cmp -s "$canonical_file" "$TEST_SANDBOX/canonical.first" || fail 'canonical instructions changed on second install'
  assert_unrelated_configuration_preserved
  [[ $(grep -c '^claude plugin marketplace add ' "$MOCK_LOG") == 1 ]] || fail 'repeat setup added the marketplace again'
  assert_log_contains 'claude plugin marketplace update doyled-it-skills'
  assert_log_contains 'codex plugin marketplace upgrade doyled-it-skills'
  assert_file_contains "$TEST_HOME/.claude/settings.json" '"autoUpdate": true'
  [[ $(grep -Fxc 'claude plugin install roadmap@doyled-it-skills -y' "$MOCK_LOG") == 1 ]] || fail 'repeat setup reinstalled roadmap'
  [[ $(grep -Fxc 'claude plugin update roadmap@doyled-it-skills' "$MOCK_LOG") == 1 ]] || fail 'repeat setup did not update roadmap'
  [[ $(grep -Fxc 'codex plugin add roadmap@doyled-it-skills' "$MOCK_LOG") == 2 ]] || fail 'repeat setup did not request roadmap once per Codex install'

  env HOME="$TEST_HOME" bash "$ROOT/scripts/restore.sh" latest >"$TEST_SANDBOX/restore.out"
  cmp -s "$claude_file" "$TEST_SANDBOX/claude.original" || fail 'restore did not recover Claude content'
  cmp -s "$codex_file" "$TEST_SANDBOX/codex.original" || fail 'restore did not recover Codex content'
  assert_path_absent "$canonical_file"
  pass 'core install is native, reversible, and idempotent'
}

scenario_missing_codex_warns_and_continues() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codegraph
  write_npm_mock
  run_install >"$TEST_SANDBOX/install.out" 2>&1
  assert_file_contains "$TEST_SANDBOX/install.out" 'Codex CLI not found'
  if grep -Fq 'codex ' "$MOCK_LOG"; then
    fail 'missing Codex CLI was invoked'
  fi
  pass 'missing auto-detected Codex warns and continues'
}

scenario_missing_codegraph_installs_known_good_package() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_npm_mock
  run_install >"$TEST_SANDBOX/install.out"
  assert_log_contains 'npm install -g @colbymchenry/codegraph@1.6.0'
  assert_log_contains 'codegraph telemetry off'
  assert_log_contains 'codegraph install --yes'
  pass 'missing CodeGraph installs the known-good package'
}

scenario_missing_codegraph_requires_npm() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  if run_install >"$TEST_SANDBOX/install.out" 2>&1; then
    fail 'missing CodeGraph and npm should fail'
  fi
  assert_file_contains "$TEST_SANDBOX/install.out" 'npm is required to install the pinned CodeGraph package'
  pass 'missing CodeGraph fails instead of executing an unpinned installer'
}

scenario_malformed_markers_fail_without_changes() {
  local claude_file
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_npm_mock
  claude_file="$TEST_HOME/.claude/CLAUDE.md"
  mkdir -p "$(dirname "$claude_file")"
  printf '%s\n' '<!-- BEGIN agentic-dev-setup -->' 'broken' '<!-- BEGIN agentic-dev-setup -->' >"$claude_file"
  cp "$claude_file" "$TEST_SANDBOX/before"
  if run_install >"$TEST_SANDBOX/install.out" 2>&1; then
    fail 'malformed managed markers should fail'
  fi
  cmp -s "$claude_file" "$TEST_SANDBOX/before" || fail 'malformed marker failure changed the file'
  [[ $(backup_count) == 0 ]] || fail 'malformed marker failure created a backup transaction'

  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_npm_mock
  claude_file="$TEST_HOME/.claude/CLAUDE.md"
  mkdir -p "$(dirname "$claude_file")"
  printf '%s\n' '<!-- END agentic-dev-setup -->' 'content' '<!-- BEGIN agentic-dev-setup -->' >"$claude_file"
  cp "$claude_file" "$TEST_SANDBOX/before"
  if run_install >"$TEST_SANDBOX/install.out" 2>&1; then
    fail 'reversed managed markers should fail'
  fi
  cmp -s "$claude_file" "$TEST_SANDBOX/before" || fail 'reversed marker failure changed the file'
  [[ $(backup_count) == 0 ]] || fail 'reversed marker failure created a backup transaction'
  pass 'malformed markers fail without changes'
}

count_lines() {
  local file=$1
  local line=$2
  grep -Fxc -- "$line" "$file" || true
}

scenario_identical_repeated_blocks_collapse_to_one() {
  local claude_file codex_file
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_npm_mock
  claude_file="$TEST_HOME/.claude/CLAUDE.md"
  codex_file="$TEST_HOME/.codex/AGENTS.md"
  mkdir -p "$(dirname "$claude_file")" "$(dirname "$codex_file")"
  printf '%s\n' 'Before' '<!-- BEGIN agentic-dev-setup -->' 'old text' '<!-- END agentic-dev-setup -->' \
    'Between' '<!-- BEGIN agentic-dev-setup -->' 'old text' '<!-- END agentic-dev-setup -->' 'After' >"$claude_file"
  printf '%s\n' 'Codex before' '<!-- CODEGRAPH_START -->' 'same guidance' '<!-- CODEGRAPH_END -->' \
    '<!-- CODEGRAPH_START -->' 'same guidance' '<!-- CODEGRAPH_END -->' 'Codex after' \
    '<!-- BEGIN agentic-dev-setup -->' 'old' '<!-- END agentic-dev-setup -->' \
    '<!-- BEGIN agentic-dev-setup -->' 'old' '<!-- END agentic-dev-setup -->' >"$codex_file"

  run_install >"$TEST_SANDBOX/install.out" 2>&1 || { cat "$TEST_SANDBOX/install.out" >&2; fail 'identical repeated managed blocks should install'; }
  [[ $(count_lines "$claude_file" '<!-- BEGIN agentic-dev-setup -->') == 1 ]] || fail 'Claude file should hold one managed block'
  [[ $(count_lines "$claude_file" '<!-- END agentic-dev-setup -->') == 1 ]] || fail 'Claude file should hold one managed end marker'
  assert_file_contains "$claude_file" 'Before'
  assert_file_contains "$claude_file" 'Between'
  assert_file_contains "$claude_file" 'After'
  if grep -Fq 'old text' "$claude_file"; then fail 'collapsed block kept stale content'; fi
  [[ $(count_lines "$codex_file" '<!-- BEGIN agentic-dev-setup -->') == 1 ]] || fail 'Codex file should hold one managed block'
  if grep -Fq 'CODEGRAPH' "$codex_file"; then fail 'repeated identical CodeGraph blocks should be removed as one'; fi
  assert_file_contains "$codex_file" 'Codex before'
  assert_file_contains "$codex_file" 'Codex after'

  cp "$claude_file" "$TEST_SANDBOX/claude.once"
  cp "$codex_file" "$TEST_SANDBOX/codex.once"
  run_install >"$TEST_SANDBOX/again.out" 2>&1 || fail 'a second run after collapsing should succeed'
  cmp -s "$claude_file" "$TEST_SANDBOX/claude.once" || fail 'a second run changed the collapsed Claude file'
  cmp -s "$codex_file" "$TEST_SANDBOX/codex.once" || fail 'a second run changed the collapsed Codex file'
  pass 'identical repeated managed blocks collapse to one'
}

assert_repeated_blocks_refused() {
  local label=$1
  local target=$2
  shift 2
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_npm_mock
  mkdir -p "$(dirname "$TEST_HOME/$target")"
  printf '%s\n' "$@" >"$TEST_HOME/$target"
  cp "$TEST_HOME/$target" "$TEST_SANDBOX/before"
  if run_install >"$TEST_SANDBOX/install.out" 2>&1; then
    fail "$label should fail"
  fi
  assert_file_contains "$TEST_SANDBOX/install.out" 'malformed'
  cmp -s "$TEST_HOME/$target" "$TEST_SANDBOX/before" || fail "$label changed the file"
  [[ ! -s $MOCK_LOG ]] || fail "$label ran an agent command before refusing"
  [[ $(backup_count) == 0 ]] || fail "$label created a backup transaction"
}

scenario_repeated_blocks_that_differ_or_are_unbalanced_fail() {
  assert_repeated_blocks_refused 'differing agentic-dev-setup blocks' .claude/CLAUDE.md \
    '<!-- BEGIN agentic-dev-setup -->' 'one' '<!-- END agentic-dev-setup -->' \
    '<!-- BEGIN agentic-dev-setup -->' 'two' '<!-- END agentic-dev-setup -->'
  assert_repeated_blocks_refused 'differing CodeGraph blocks' .codex/AGENTS.md \
    '<!-- CODEGRAPH_START -->' 'one' '<!-- CODEGRAPH_END -->' \
    '<!-- CODEGRAPH_START -->' 'two' '<!-- CODEGRAPH_END -->'
  assert_repeated_blocks_refused 'CodeGraph blocks differing only in a trailing space' .codex/AGENTS.md \
    '<!-- CODEGRAPH_START -->' 'one' '<!-- CODEGRAPH_END -->' \
    '<!-- CODEGRAPH_START -->' 'one ' '<!-- CODEGRAPH_END -->'
  assert_repeated_blocks_refused 'a repeated block with a missing end' .codex/AGENTS.md \
    '<!-- CODEGRAPH_START -->' 'one' '<!-- CODEGRAPH_END -->' \
    '<!-- CODEGRAPH_START -->' 'one'
  assert_repeated_blocks_refused 'nested identical blocks' .claude/CLAUDE.md \
    '<!-- BEGIN agentic-dev-setup -->' '<!-- BEGIN agentic-dev-setup -->' 'x' \
    '<!-- END agentic-dev-setup -->' '<!-- END agentic-dev-setup -->'
  assert_repeated_blocks_refused 'a stray end marker after a block' .claude/CLAUDE.md \
    '<!-- BEGIN agentic-dev-setup -->' 'x' '<!-- END agentic-dev-setup -->' '<!-- END agentic-dev-setup -->'
  assert_repeated_blocks_refused 'a begin marker inside an open block that closes once' .claude/CLAUDE.md \
    '<!-- BEGIN agentic-dev-setup -->' '<!-- BEGIN agentic-dev-setup -->' '<!-- END agentic-dev-setup -->'
  assert_repeated_blocks_refused 'blocks differing only in a middle line' .claude/CLAUDE.md \
    '<!-- BEGIN agentic-dev-setup -->' 'a' 'b' 'c' '<!-- END agentic-dev-setup -->' \
    '<!-- BEGIN agentic-dev-setup -->' 'a' 'B' 'c' '<!-- END agentic-dev-setup -->'
  assert_repeated_blocks_refused 'a third block that differs after two identical ones' .codex/AGENTS.md \
    '<!-- CODEGRAPH_START -->' 'same' '<!-- CODEGRAPH_END -->' \
    '<!-- CODEGRAPH_START -->' 'same' '<!-- CODEGRAPH_END -->' \
    '<!-- CODEGRAPH_START -->' 'other' '<!-- CODEGRAPH_END -->'
  assert_repeated_blocks_refused 'an end marker with no begin' .claude/CLAUDE.md \
    'text' '<!-- END agentic-dev-setup -->'
  assert_repeated_blocks_refused 'a repeated block with its markers reversed' .codex/AGENTS.md \
    '<!-- CODEGRAPH_START -->' 'one' '<!-- CODEGRAPH_END -->' \
    '<!-- CODEGRAPH_END -->' 'one' '<!-- CODEGRAPH_START -->'
  pass 'repeated blocks that differ or are unbalanced still fail without changes'
}

scenario_restore_removes_files_that_were_absent() {
  local canonical_file
  local claude_file
  local codex_file
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_npm_mock
  canonical_file="$TEST_HOME/.config/agentic-dev-setup/AGENTS.md"
  claude_file="$TEST_HOME/.claude/CLAUDE.md"
  codex_file="$TEST_HOME/.codex/AGENTS.md"
  run_install >"$TEST_SANDBOX/install.out"
  env HOME="$TEST_HOME" bash "$ROOT/scripts/restore.sh" latest >"$TEST_SANDBOX/restore.out"
  assert_path_absent "$canonical_file"
  assert_path_absent "$claude_file"
  assert_path_absent "$codex_file"
  pass 'restore removes files that were originally absent'
}

scenario_full_installs_the_doyled_it_set_for_both_agents() {
  local plugin
  local expected
  local full_roots=(development-loop roadmap nonfiction-superpowers skill-craft interface-craft
    claude-md-management claude-security code-review code-simplifier mcp-server-dev pyright-lsp typescript-lsp)
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_npm_mock
  write_full_runtime_mocks
  run_install --full >"$TEST_SANDBOX/install.out"
  for plugin in "${full_roots[@]}"; do
    assert_log_contains "claude plugin install $plugin@doyled-it-skills -y"
  done
  expected=$(closure_ids "${full_roots[@]}" | grep -v '^claude-security@' | sed 's/.*/codex plugin add &/')
  [[ $(grep '^codex plugin add ' "$MOCK_LOG") == "$expected" ]] || fail 'Codex did not add the full set in dependency order'
  if grep -Fq 'codex plugin add claude-security@' "$MOCK_LOG"; then fail 'Claude Security requires the Claude Workflow tool'; fi
  if grep -Eq 'plugin (install|add) (context7|playwright|workspace-skills)@' "$MOCK_LOG"; then fail 'retired plugins must not be installed'; fi
  if grep -Fq 'claude-plugins-official' <(grep -v 'plugin uninstall\|plugin remove' "$MOCK_LOG"); then fail 'full install must not use the official marketplace'; fi
  assert_log_contains 'npm install -g pyright@1.1.414 typescript-language-server@6.0.2 typescript@6.0.3 @playwright/mcp@0.0.83'
  assert_log_contains 'runtime protocol verification'
  assert_log_contains 'claude mcp add --scope user agentic-playwright'
  assert_log_contains 'codex mcp add agentic-playwright'
  run_install --full >"$TEST_SANDBOX/second-full.out"
  [[ $(grep -c '^npm install -g pyright@' "$MOCK_LOG") -eq 1 ]] || fail 'repeat full installation reinstalled matching npm runtimes'
  pass 'full mode installs the doyled-it plugin set and the runtimes'
}

scenario_plugins_option_replaces_roots_and_validates_names() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_npm_mock
  run_install --plugins skill-craft,printable-parts --skip-codegraph --skip-instructions >"$TEST_SANDBOX/install.out"
  assert_log_contains 'claude plugin install skill-craft@doyled-it-skills -y'
  assert_log_contains 'claude plugin install printable-parts@doyled-it-skills -y'
  assert_log_contains 'codex plugin add text-to-cad@doyled-it-skills'
  if grep -Fq 'plugin install development-loop@' "$MOCK_LOG"; then fail '--plugins must replace the default roots'; fi
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  if run_install --plugins no-such-plugin --skip-codegraph --skip-instructions >"$TEST_SANDBOX/bad.out" 2>&1; then fail 'unknown plugin name must fail'; fi
  assert_file_contains "$TEST_SANDBOX/bad.out" 'no-such-plugin'
  pass '--plugins replaces the roots and rejects unknown names'
}

scenario_legacy_marketplace_alias_is_a_match() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  MOCK_MP_PRESENT=true MOCK_MP_REPO=doyled-it/claude-skills run_install --skip-codegraph --skip-instructions >"$TEST_SANDBOX/alias.out"
  assert_log_contains 'claude plugin marketplace update doyled-it-skills'
  assert_log_contains 'codex plugin marketplace upgrade doyled-it-skills'
  if grep -Fq 'marketplace add' "$MOCK_LOG"; then fail 'legacy alias must update, not add'; fi
  new_sandbox
  write_recording_mock claude
  if MOCK_MP_PRESENT=true MOCK_MP_REPO=someone/else run_install --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/foreign.out" 2>&1; then fail 'foreign source with the same name must fail'; fi
  assert_file_contains "$TEST_SANDBOX/foreign.out" 'does not match expected source'
  pass 'legacy repository name is accepted and a foreign source is rejected'
}

scenario_one_codex_plugin_failure_is_counted_and_others_install() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  MOCK_FAIL_CODEX_ADD=code-review@doyled-it-skills
  export MOCK_FAIL_CODEX_ADD
  if run_install --plugins code-review,typescript-lsp --skip-codegraph --skip-instructions >"$TEST_SANDBOX/fail.out" 2>&1; then fail 'a failing Codex plugin must produce a nonzero exit'; fi
  unset MOCK_FAIL_CODEX_ADD
  assert_log_contains 'codex plugin add typescript-lsp@doyled-it-skills'
  assert_file_contains "$TEST_SANDBOX/fail.out" 'code-review@doyled-it-skills'
  assert_file_contains "$TEST_SANDBOX/fail.out" 'plugin installation(s) failed'
  pass 'one failing Codex plugin is counted while the rest install'
}

scenario_missing_plugin_set_script_fails_codex_only() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  local broken="$TEST_SANDBOX/broken-root"
  mkdir -p "$broken/.claude-plugin"
  MOCK_ROOT="$broken"
  export MOCK_ROOT
  if run_install --skip-codegraph --skip-instructions >"$TEST_SANDBOX/broken.out" 2>&1; then fail 'missing plugin-set.cjs must fail the Codex step'; fi
  assert_file_contains "$TEST_SANDBOX/broken.out" 'plugin-set.cjs'
  if grep -Fq 'codex plugin add' "$MOCK_LOG"; then fail 'Codex plugins were added without a resolved set'; fi
  pass 'a missing plugin-set.cjs fails loudly instead of installing roots only'
}

scenario_autoupdate_write_is_safe() {
  new_sandbox
  write_recording_mock claude
  seed_unrelated_configuration
  run_install --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/a.out"
  assert_file_contains "$TEST_HOME/.claude/settings.json" '"autoUpdate": true'
  assert_unrelated_configuration_preserved
  [[ -d $TEST_HOME/.config/agentic-dev-setup/settings-backups ]] || fail 'settings were not backed up before the autoUpdate write'
  local before_backups
  before_backups=$(find "$TEST_HOME/.config/agentic-dev-setup/settings-backups" -type f | wc -l | tr -d ' ')
  run_install --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/b.out"
  assert_file_contains "$TEST_HOME/.claude/settings.json" '"autoUpdate": true'
  assert_unrelated_configuration_preserved
  [[ $(find "$TEST_HOME/.config/agentic-dev-setup/settings-backups" -type f | wc -l | tr -d ' ') -eq $((before_backups + 1)) ]] || fail 'the update that stripped autoUpdate was not re-enabled with exactly one more backup'
  cp "$TEST_HOME/.claude/settings.json" "$TEST_SANDBOX/settings.after-second"
  new_sandbox
  write_recording_mock claude
  mkdir -p "$TEST_HOME/.claude" "$TEST_SANDBOX/dotfiles"
  printf '{"keep":true}\n' >"$TEST_SANDBOX/dotfiles/settings.json"
  ln -s "$TEST_SANDBOX/dotfiles/settings.json" "$TEST_HOME/.claude/settings.json"
  run_install --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/link.out"
  [[ -L $TEST_HOME/.claude/settings.json ]] || fail 'symlinked settings were replaced by a file'
  assert_file_contains "$TEST_SANDBOX/dotfiles/settings.json" '"autoUpdate": true'
  assert_file_contains "$TEST_SANDBOX/dotfiles/settings.json" '"keep": true'
  new_sandbox
  write_recording_mock claude
  mkdir -p "$TEST_HOME/.claude"
  printf '{not json' >"$TEST_HOME/.claude/settings.json"
  cp "$TEST_HOME/.claude/settings.json" "$TEST_SANDBOX/invalid.before"
  if run_install --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/c.out" 2>&1; then fail 'invalid settings JSON must fail'; fi
  cmp -s "$TEST_HOME/.claude/settings.json" "$TEST_SANDBOX/invalid.before" || fail 'invalid settings file was modified'
  pass 'autoUpdate is written after add, backed up, idempotent and refuses invalid JSON'
}

scenario_unreadable_plugin_list_only_warns() {
  local mode
  for mode in fail garbage; do
    new_sandbox
    write_recording_mock claude
    write_recording_mock codex
    if ! MOCK_BAD_LIST=$mode run_install --skip-codegraph --skip-instructions >"$TEST_SANDBOX/list-$mode.out" 2>&1; then
      cat "$TEST_SANDBOX/list-$mode.out" >&2
      fail "an unreadable plugin list ($mode) must not fail the install"
    fi
    assert_file_contains "$TEST_SANDBOX/list-$mode.out" 'could not read the Claude Code plugin list'
    assert_file_contains "$TEST_SANDBOX/list-$mode.out" 'updates of installed plugins are skipped'
    assert_file_contains "$TEST_SANDBOX/list-$mode.out" 'could not read the claude plugin list'
    assert_file_contains "$TEST_SANDBOX/list-$mode.out" 'could not read the codex plugin list'
    assert_log_contains 'codex plugin add roadmap@doyled-it-skills'
  done
  pass 'an unreadable plugin list only warns, for failing and garbage output'
}

scenario_dangling_settings_symlink_is_refused_and_kept() {
  new_sandbox
  write_recording_mock claude
  mkdir -p "$TEST_HOME/.claude"
  ln -s "$TEST_SANDBOX/missing-dotfiles/settings.json" "$TEST_HOME/.claude/settings.json"
  if run_install --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/dangling.out" 2>&1; then fail 'a dangling settings symlink must fail'; fi
  assert_file_contains "$TEST_SANDBOX/dangling.out" 'dangling symlink'
  [[ -L $TEST_HOME/.claude/settings.json ]] || fail 'the dangling symlink was replaced'
  pass 'a dangling settings symlink is refused and left in place'
}

scenario_claude_install_and_marketplace_failures_name_the_target() {
  new_sandbox
  write_recording_mock claude
  if MOCK_FAIL_CLAUDE_INSTALL=development-loop@doyled-it-skills run_install --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/inst.out" 2>&1; then fail 'a failing Claude plugin install must fail the run'; fi
  assert_file_contains "$TEST_SANDBOX/inst.out" 'could not install development-loop@doyled-it-skills for Claude Code'
  assert_file_contains "$TEST_SANDBOX/inst.out" 'plugin installation(s) failed'
  assert_log_contains 'claude plugin install roadmap@doyled-it-skills -y'
  new_sandbox
  write_failing_claude_mock add-fail
  if run_install --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/add.out" 2>&1; then fail 'a failing marketplace add must stay fatal'; fi
  assert_file_contains "$TEST_SANDBOX/add.out" 'could not add the doyled-it-skills marketplace to Claude Code'
  pass 'Claude plugin and marketplace failures name their target'
}

scenario_missing_claude_plugin_is_reported() {
  new_sandbox
  write_recording_mock claude
  if MOCK_SKIP_INSTALL=true run_install --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/miss.out" 2>&1; then fail 'a plugin missing after install must fail'; fi
  assert_file_contains "$TEST_SANDBOX/miss.out" 'is missing or has disabled'
  assert_file_contains "$TEST_SANDBOX/miss.out" 'plugin installation(s) failed'
  pass 'a Claude plugin that did not install is reported and fails the run'
}

scenario_old_marketplace_duplicates_warn_and_are_not_removed() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  MOCK_DUPES=true run_install --skip-codegraph --skip-instructions >"$TEST_SANDBOX/dupes.out" 2>&1
  assert_file_contains "$TEST_SANDBOX/dupes.out" 'superpowers@superpowers-marketplace'
  assert_file_contains "$TEST_SANDBOX/dupes.out" 'docs/removal.md'
  if grep -Eq 'plugin (uninstall|remove) superpowers@' "$MOCK_LOG"; then fail 'duplicate preflight must not delete anything'; fi
  pass 'old-marketplace duplicates are reported and left alone'
}

scenario_remove_legacy_removes_duplicates_and_replaced_plugins() {
  local roots='development-loop,roadmap,skill-craft,printable-parts'
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  seed_legacy claude 'superpowers@superpowers-marketplace text-to-cad@earthtojake frontend-design@claude-plugins-official skill-creator@claude-plugins-official vercel@claude-plugins-official swift-lsp@claude-plugins-official' 'superpowers-marketplace earthtojake claude-plugins-official'
  seed_legacy codex 'superpowers@superpowers-marketplace text-to-cad@earthtojake frontend-design@claude-plugins-official skill-creator@claude-plugins-official supabase@claude-plugins-official' 'superpowers-marketplace earthtojake claude-plugins-official'
  run_install --remove-legacy --plugins "$roots" --skip-codegraph --skip-instructions >"$TEST_SANDBOX/legacy.out" 2>&1
  for id in superpowers@superpowers-marketplace text-to-cad@earthtojake frontend-design@claude-plugins-official skill-creator@claude-plugins-official; do
    assert_log_contains "claude plugin uninstall $id"
    assert_log_contains "codex plugin remove $id"
    assert_file_contains "$TEST_SANDBOX/legacy.out" "$id"
  done
  assert_log_contains 'claude plugin marketplace remove superpowers-marketplace'
  assert_log_contains 'claude plugin marketplace remove earthtojake'
  assert_log_contains 'codex plugin marketplace remove superpowers-marketplace'
  assert_log_contains 'codex plugin marketplace remove earthtojake'
  if grep -Eq 'marketplace remove claude-plugins-official' "$MOCK_LOG"; then fail 'the official marketplace must never be removed'; fi
  if grep -Eq 'plugin (uninstall|remove) (vercel|supabase|swift-lsp)@' "$MOCK_LOG"; then fail 'unrelated official plugins must stay'; fi
  [[ $(legacy_plugins_left claude | sort | tr '\n' ' ') == 'swift-lsp@claude-plugins-official vercel@claude-plugins-official ' ]] || fail 'Claude kept the wrong plugins'
  [[ $(legacy_marketplaces_left codex) == claude-plugins-official ]] || fail 'Codex kept the wrong marketplaces'
  pass '--remove-legacy removes duplicate and replaced copies and emptied marketplaces'
}

scenario_remove_legacy_keeps_marketplace_with_other_plugins() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  seed_legacy claude 'superpowers@superpowers-marketplace episodic-memory@superpowers-marketplace text-to-cad@earthtojake' 'superpowers-marketplace earthtojake'
  run_install --remove-legacy --claude-only --plugins development-loop,printable-parts --skip-codegraph --skip-instructions >"$TEST_SANDBOX/keep.out" 2>&1
  assert_log_contains 'claude plugin uninstall superpowers@superpowers-marketplace'
  assert_log_contains 'claude plugin marketplace remove earthtojake'
  if grep -Eq 'uninstall episodic-memory@' "$MOCK_LOG"; then fail 'a non-duplicate legacy plugin was removed'; fi
  if grep -Eq 'marketplace remove superpowers-marketplace' "$MOCK_LOG"; then fail 'a marketplace with an installed plugin was removed'; fi
  pass '--remove-legacy keeps a marketplace that still has another plugin installed'
}

scenario_remove_legacy_skips_a_host_whose_install_failed() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  seed_legacy claude 'superpowers@superpowers-marketplace' 'superpowers-marketplace'
  seed_legacy codex 'superpowers@superpowers-marketplace' 'superpowers-marketplace'
  if MOCK_FAIL_CODEX_ADD=development-loop@doyled-it-skills run_install --remove-legacy --skip-codegraph --skip-instructions >"$TEST_SANDBOX/skip.out" 2>&1; then fail 'a failing Codex install must fail the run'; fi
  assert_log_contains 'claude plugin uninstall superpowers@superpowers-marketplace'
  if grep -Eq '^codex plugin (remove|marketplace remove)' "$MOCK_LOG"; then fail 'Codex removed legacy copies after a failed install'; fi
  assert_file_contains "$TEST_SANDBOX/skip.out" 'Skipping legacy removal for codex'
  pass '--remove-legacy skips a host whose install failed and still cleans the other'
}

scenario_remove_legacy_dry_run_makes_no_changes() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  run_install --remove-legacy --dry-run >"$TEST_SANDBOX/legacy-dry.out"
  [[ ! -s $MOCK_LOG ]] || fail 'dry-run with --remove-legacy invoked an external command'
  assert_file_contains "$TEST_SANDBOX/legacy-dry.out" 'Would remove copies from older marketplaces and replaced plugins'
  assert_file_contains "$TEST_SANDBOX/legacy-dry.out" "only if each host's doyled-it set installs and verifies whole"
  pass '--remove-legacy dry-run reports the removal without running it'
}

scenario_duplicate_warning_offers_remove_legacy() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  MOCK_DUPES=true run_install --skip-codegraph --skip-instructions >"$TEST_SANDBOX/offer.out" 2>&1
  assert_file_contains "$TEST_SANDBOX/offer.out" '--remove-legacy'
  pass 'the duplicate warning points at --remove-legacy'
}

scenario_full_leaves_local_scope_plugins_alone() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codegraph
  write_full_runtime_mocks
  MOCK_RETIRED_PLUGINS=local run_install --full --claude-only >"$TEST_SANDBOX/local.out" 2>&1 || fail 'a local-scope plugin must not abort --full'
  if grep -Eq '^claude plugin uninstall' "$MOCK_LOG"; then fail 'a local-scope plugin was uninstalled'; fi
  pass '--full does not touch local-scope copies of retired plugins'
}

scenario_remove_legacy_ignores_local_scope_copies() {
  new_sandbox
  write_recording_mock claude
  seed_legacy claude 'superpowers@superpowers-marketplace|local' 'superpowers-marketplace'
  run_install --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/local-warn.out" 2>&1
  if grep -Fq 'load twice' "$TEST_SANDBOX/local-warn.out"; then fail 'a local-scope copy was reported as a duplicate'; fi
  run_install --remove-legacy --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/local-rm.out" 2>&1
  if grep -Eq '^claude plugin (uninstall|marketplace remove)' "$MOCK_LOG"; then fail 'a local-scope copy or its marketplace was removed'; fi
  pass 'warning and --remove-legacy ignore local-scope Claude copies'
}

scenario_codex_does_not_warn_about_claude_security() {
  new_sandbox
  write_recording_mock codex
  seed_legacy codex 'claude-security@claude-plugins-official' 'claude-plugins-official'
  run_install --codex-only --plugins claude-security,code-review --skip-codegraph --skip-instructions >"$TEST_SANDBOX/sec.out" 2>&1
  assert_log_contains 'codex plugin add code-review@doyled-it-skills'
  if grep -Fq 'load twice' "$TEST_SANDBOX/sec.out"; then fail 'Codex warned about claude-security, which --remove-legacy keeps'; fi
  pass 'Codex does not warn about claude-security'
}

scenario_remove_legacy_skips_when_the_fresh_list_lacks_a_set_id() {
  new_sandbox
  write_recording_mock codex
  seed_legacy codex 'superpowers@superpowers-marketplace' 'superpowers-marketplace'
  MOCK_UNRECORDED_CODEX_ADD=development-loop@doyled-it-skills run_install --remove-legacy --codex-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/lack.out" 2>&1
  if grep -Eq '^codex plugin (remove|marketplace remove)' "$MOCK_LOG"; then fail 'removed legacy copies although a doyled-it copy was missing'; fi
  assert_file_contains "$TEST_SANDBOX/lack.out" 'Skipping legacy removal for codex: the doyled-it copies are not all installed'
  pass '--remove-legacy skips a host whose fresh plugin list lacks a set id'
}

scenario_remove_legacy_keeps_codex_marketplace_with_other_plugins() {
  new_sandbox
  write_recording_mock codex
  seed_legacy codex 'superpowers@superpowers-marketplace episodic-memory@superpowers-marketplace text-to-cad@earthtojake' 'superpowers-marketplace earthtojake'
  run_install --remove-legacy --codex-only --plugins development-loop,printable-parts --skip-codegraph --skip-instructions >"$TEST_SANDBOX/ckeep.out" 2>&1
  assert_log_contains 'codex plugin remove superpowers@superpowers-marketplace'
  assert_log_contains 'codex plugin marketplace remove earthtojake'
  if grep -Eq 'remove episodic-memory@' "$MOCK_LOG"; then fail 'a non-duplicate legacy plugin was removed'; fi
  if grep -Eq 'marketplace remove superpowers-marketplace' "$MOCK_LOG"; then fail 'a marketplace with an installed plugin was removed'; fi
  pass '--remove-legacy keeps a Codex marketplace that still has another plugin installed'
}

scenario_remove_legacy_ignores_a_set_present_only_at_project_scope() {
  new_sandbox
  write_recording_mock claude
  seed_legacy claude 'superpowers@superpowers-marketplace' 'superpowers-marketplace'
  MOCK_INSTALLED_SCOPE=project run_install --remove-legacy --claude-only --plugins development-loop --skip-codegraph --skip-instructions >"$TEST_SANDBOX/proj.out" 2>&1 || true
  if grep -Eq '^claude plugin (uninstall|marketplace remove)' "$MOCK_LOG"; then fail 'removed a legacy copy although the doyled-it set is not installed at user scope'; fi
  assert_file_contains "$TEST_SANDBOX/proj.out" 'Skipping legacy removal for claude: the doyled-it copies are not all installed'
  pass '--remove-legacy needs the doyled-it set at user scope'
}

scenario_remove_legacy_skips_a_host_whose_unfiltered_list_stalls() {
  local started=$SECONDS
  new_sandbox
  write_recording_mock codex
  seed_legacy codex 'superpowers@superpowers-marketplace' 'superpowers-marketplace'
  MOCK_HANG_BARE_LIST=codex AGENTIC_CLI_TIMEOUT=1 run_install --remove-legacy --codex-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/stall.out" 2>&1 || fail 'a stalled legacy list must not fail the run'
  if grep -Eq '^codex plugin (remove|marketplace remove)' "$MOCK_LOG"; then fail 'removed legacy copies after a stalled plugin list'; fi
  assert_file_contains "$TEST_SANDBOX/stall.out" 'timed out after 1s: codex plugin list --json'
  assert_file_contains "$TEST_SANDBOX/stall.out" 'Skipping legacy removal for codex'
  (( SECONDS - started < 20 )) || fail 'the stalled list was not cut off'
  pass '--remove-legacy skips a host whose plugin list stalls'
}

scenario_remove_legacy_skips_marketplace_removal_when_the_marketplace_list_stalls() {
  new_sandbox
  write_recording_mock codex
  seed_legacy codex 'superpowers@superpowers-marketplace' 'superpowers-marketplace'
  MOCK_HANG_MP_LIST=codex AGENTIC_CLI_TIMEOUT=1 run_install --remove-legacy --codex-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/mpstall.out" 2>&1 || fail 'a stalled marketplace list must not fail the run'
  if grep -Eq '^codex plugin marketplace remove' "$MOCK_LOG"; then fail 'removed a marketplace after a stalled marketplace list'; fi
  assert_file_contains "$TEST_SANDBOX/mpstall.out" 'timed out after 1s: codex plugin marketplace list --json'
  pass '--remove-legacy skips marketplace removal when the marketplace list stalls'
}

scenario_remove_legacy_keeps_a_marketplace_it_emptied_nothing_from() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  seed_legacy claude '' 'earthtojake'
  seed_legacy codex '' 'earthtojake'
  run_install --remove-legacy --skip-codegraph --skip-instructions >"$TEST_SANDBOX/empty.out" 2>&1
  if grep -Eq 'marketplace remove' "$MOCK_LOG"; then fail 'removed a marketplace this run uninstalled nothing from'; fi
  [[ $(legacy_marketplaces_left claude) == earthtojake ]] || fail 'Claude lost the empty marketplace'
  [[ $(legacy_marketplaces_left codex) == earthtojake ]] || fail 'Codex lost the empty marketplace'
  pass '--remove-legacy keeps an empty marketplace it removed no plugin from'
}

scenario_remove_legacy_removes_nothing_after_a_claude_install_failure() {
  new_sandbox
  write_recording_mock claude
  seed_legacy claude 'superpowers@superpowers-marketplace' 'superpowers-marketplace'
  if MOCK_FAIL_CLAUDE_INSTALL=development-loop@doyled-it-skills run_install --remove-legacy --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/cfail.out" 2>&1; then fail 'a failing Claude install must fail the run'; fi
  if grep -Eq '^claude plugin (uninstall|marketplace remove)' "$MOCK_LOG"; then fail 'Claude removed legacy copies after a failed install'; fi
  assert_file_contains "$TEST_SANDBOX/cfail.out" 'Skipping legacy removal for claude'
  pass '--remove-legacy removes nothing after a failed Claude install'
}

scenario_remove_legacy_removes_nothing_when_the_claude_set_is_unresolved() {
  new_sandbox
  write_recording_mock claude
  seed_legacy claude 'superpowers@superpowers-marketplace' 'superpowers-marketplace'
  local broken="$TEST_SANDBOX/broken-root"
  mkdir -p "$broken/.claude-plugin"
  MOCK_ROOT="$broken"
  export MOCK_ROOT
  run_install --remove-legacy --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/unres.out" 2>&1 || true
  if grep -Eq '^claude plugin (uninstall|marketplace remove)' "$MOCK_LOG"; then fail 'Claude removed legacy copies without a resolved set'; fi
  assert_file_contains "$TEST_SANDBOX/unres.out" 'Skipping legacy removal for claude'
  pass '--remove-legacy removes nothing when the Claude set cannot be resolved'
}

scenario_remove_legacy_keeps_the_marketplace_of_a_failed_uninstall() {
  new_sandbox
  write_recording_mock claude
  seed_legacy claude 'superpowers@superpowers-marketplace' 'superpowers-marketplace'
  MOCK_FAIL_REMOVE=superpowers@superpowers-marketplace run_install --remove-legacy --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/ufail.out" 2>&1 || fail 'a failed uninstall must stay a warning'
  assert_file_contains "$TEST_SANDBOX/ufail.out" 'could not remove superpowers@superpowers-marketplace from Claude Code'
  if grep -Eq 'marketplace remove' "$MOCK_LOG"; then fail 'removed the marketplace of a plugin that failed to uninstall'; fi
  pass '--remove-legacy keeps the marketplace of a plugin that failed to uninstall'
}

scenario_remove_legacy_treats_a_disabled_doyled_it_copy_as_missing() {
  new_sandbox
  write_recording_mock claude
  seed_legacy claude 'superpowers@superpowers-marketplace' 'superpowers-marketplace'
  MOCK_DISABLE_FROM_LIST=3 MOCK_DISABLE_ID=development-loop@doyled-it-skills run_install --remove-legacy --claude-only --plugins development-loop --skip-codegraph --skip-instructions >"$TEST_SANDBOX/dis.out" 2>&1 || true
  if grep -Eq '^claude plugin (uninstall|marketplace remove)' "$MOCK_LOG"; then fail 'removed legacy copies although a doyled-it copy is disabled'; fi
  assert_file_contains "$TEST_SANDBOX/dis.out" 'the doyled-it copies are not all installed (development-loop@doyled-it-skills)'
  pass '--remove-legacy treats a disabled doyled-it copy as missing'
}

scenario_missing_node_fails_before_changes() {
  new_sandbox
  write_recording_mock claude
  rm "$TEST_BIN/node"
  local sysbin="$TEST_SANDBOX/sysbin"
  local tool
  mkdir -p "$sysbin"
  for tool in awk basename cat chmod cmp cp date dirname find grep head ln mkdir mktemp mv rm sed sort tail tr uname wc; do
    ln -s "$(command -v "$tool")" "$sysbin/$tool"
  done
  if env HOME="$TEST_HOME" PATH="$TEST_BIN:$sysbin" MOCK_LOG="$MOCK_LOG" "$BASH" "$ROOT/install.sh" --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/nonode.out" 2>&1; then fail 'missing Node.js must fail'; fi
  assert_file_contains "$TEST_SANDBOX/nonode.out" 'Node.js'
  [[ ! -s $MOCK_LOG ]] || fail 'missing Node.js was detected after agent state changed'
  pass 'missing Node.js is detected before any change'
}

scenario_full_runtime_failures_are_fatal() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_full_runtime_mocks
  mkdir -p "$TEST_HOME/.claude"
  printf 'Preserve original instructions\n' >"$TEST_HOME/.claude/CLAUDE.md"
  cp "$TEST_HOME/.claude/CLAUDE.md" "$TEST_SANDBOX/original"
  if MOCK_NODE_VERSION=v20.18.0 run_install --full >"$TEST_SANDBOX/node.out" 2>&1; then fail 'old Node should fail full preflight'; fi
  [[ ! -s $MOCK_LOG ]] || fail 'Node preflight failure mutated agent state'
  if FAIL_RUNTIME_DOWNLOAD=true run_install --full >"$TEST_SANDBOX/download.out" 2>&1; then fail 'runtime download failure must fail full installation'; fi
  cmp -s "$TEST_HOME/.claude/CLAUDE.md" "$TEST_SANDBOX/original" || fail 'runtime failure changed original instructions'
  [[ $(backup_count) == 0 ]] || fail 'failed runtime setup created an instruction backup'
  if grep -Fq 'Setup complete' "$TEST_SANDBOX/download.out"; then fail 'runtime failure reported success'; fi
  pass 'runtime download and Node preflight failures fail without changing instructions'
}

scenario_full_runtime_rejects_shadowed_tools_and_foreign_mcp() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_full_runtime_mocks
  write_recording_mock typescript-language-server
  if run_install --full >"$TEST_SANDBOX/shadow.out" 2>&1; then fail 'PATH-shadowed language server must not pass readiness'; fi
  rm "$TEST_BIN/typescript-language-server"
  run_install --full >"$TEST_SANDBOX/initial.out"
  local mcp="$TEST_HOME/npm-runtime/node_modules/@playwright/mcp/cli.js"
  local config="$TEST_HOME/.config/agentic-dev-setup/playwright.json"
  printf 'Command: /removed/node\nArgs: %s --config %s --browser firefox\n' "$mcp" "$config" >"$TEST_HOME/claude-existing.txt"
  "$REAL_NODE" - "$TEST_HOME/.claude.json" "$mcp" "$config" <<'JS'
const fs = require('node:fs');
fs.writeFileSync(process.argv[2], JSON.stringify({mcpServers: {'agentic-playwright': {
  type: 'stdio', command: '/removed/node', args: [process.argv[3], '--config', process.argv[4], '--browser', 'firefox']
}}}));
JS
  cp "$TEST_HOME/.claude.json" "$TEST_SANDBOX/foreign.before"
  if run_install --full >"$TEST_SANDBOX/foreign.out" 2>&1; then fail 'conflicting Claude MCP definition must not pass readiness'; fi
  cmp -s "$TEST_HOME/.claude.json" "$TEST_SANDBOX/foreign.before" || fail 'foreign Claude MCP definition was changed'
  pass 'shadowed tools and conflicting Claude MCP definitions are rejected'
}

scenario_full_retires_only_selected_agent_plugins() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_full_runtime_mocks
  MOCK_RETIRED_PLUGINS=true run_install --full --claude-only >"$TEST_SANDBOX/claude.out"
  assert_log_contains 'claude plugin uninstall context7@claude-plugins-official'
  assert_log_contains 'claude plugin uninstall playwright@claude-plugins-official'
  if grep -Fq 'codex ' "$MOCK_LOG"; then fail 'Claude-only migration changed Codex'; fi
  : >"$MOCK_LOG"
  MOCK_RETIRED_PLUGINS=true run_install --full --codex-only >"$TEST_SANDBOX/codex.out"
  for plugin in context7 playwright claude-security; do assert_log_contains "codex plugin remove $plugin@claude-plugins-official"; done
  if grep -Fq 'claude ' "$MOCK_LOG"; then fail 'Codex-only migration changed Claude'; fi
  pass 'full migration retires exact plugin IDs only in selected agents'
}

scenario_agent_targeting_and_explicit_missing_tool() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_npm_mock
  seed_unrelated_configuration
  printf 'keep unselected Codex instructions\n' >"$TEST_HOME/.codex/AGENTS.md"
  cp "$TEST_HOME/.codex/AGENTS.md" "$TEST_SANDBOX/codex.before"
  run_install --claude-only >"$TEST_SANDBOX/install.out"
  assert_log_contains 'claude plugin install roadmap@doyled-it-skills -y'
  assert_file_contains "$TEST_HOME/.config/agentic-dev-setup/AGENTS.md" 'roadmap:roadmap'
  assert_orchestration_levels_routed "$TEST_HOME/.config/agentic-dev-setup/AGENTS.md"
  if grep -Fq 'codex ' "$MOCK_LOG"; then
    fail 'Claude-only mode invoked Codex'
  fi
  cmp -s "$TEST_HOME/.codex/AGENTS.md" "$TEST_SANDBOX/codex.before" || fail 'Claude-only mode changed Codex instructions'
  assert_unrelated_configuration_preserved
  assert_log_contains 'codegraph install --yes --target claude'

  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_npm_mock
  seed_unrelated_configuration
  printf 'keep unselected Claude instructions\n' >"$TEST_HOME/.claude/CLAUDE.md"
  cp "$TEST_HOME/.claude/CLAUDE.md" "$TEST_SANDBOX/claude.before"
  run_install --codex-only >"$TEST_SANDBOX/install.out"
  assert_log_contains 'codex plugin add roadmap@doyled-it-skills'
  assert_log_contains 'codegraph install --yes --target codex'
  assert_file_contains "$TEST_HOME/.codex/AGENTS.md" 'roadmap:roadmap'
  assert_orchestration_levels_routed "$TEST_HOME/.codex/AGENTS.md"
  if grep -Fq 'claude ' "$MOCK_LOG"; then fail 'Codex-only mode invoked Claude'; fi
  cmp -s "$TEST_HOME/.claude/CLAUDE.md" "$TEST_SANDBOX/claude.before" || fail 'Codex-only mode changed Claude instructions'
  assert_unrelated_configuration_preserved

  new_sandbox
  write_recording_mock claude
  write_recording_mock codegraph
  write_npm_mock
  if run_install --codex-only >"$TEST_SANDBOX/install.out" 2>&1; then
    fail 'explicit Codex target should fail when Codex is missing'
  fi
  assert_file_contains "$TEST_SANDBOX/install.out" 'Codex CLI is required by --codex-only'
  assert_path_absent "$TEST_HOME/.config/agentic-dev-setup/AGENTS.md"
  pass 'agent targeting is selective and explicit missing tools are fatal'
}

scenario_opt_outs_skip_requested_components() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_npm_mock
  run_install --skip-codegraph --skip-instructions --no-multi-agent >"$TEST_SANDBOX/install.out"
  if grep -Fq 'codegraph ' "$MOCK_LOG"; then
    fail 'skip-codegraph invoked CodeGraph'
  fi
  if grep -Fq 'codex features enable multi_agent' "$MOCK_LOG"; then
    fail 'no-multi-agent enabled Codex multi-agent support'
  fi
  assert_path_absent "$TEST_HOME/.config/agentic-dev-setup/AGENTS.md"
  assert_path_absent "$TEST_HOME/.claude/CLAUDE.md"
  assert_path_absent "$TEST_HOME/.codex/AGENTS.md"

  mkdir -p "$TEST_HOME/.claude" "$TEST_HOME/.codex"
  printf 'Dotfile-managed instructions\n' >"$TEST_SANDBOX/shared-instructions"
  ln -s "$TEST_SANDBOX/shared-instructions" "$TEST_HOME/.claude/CLAUDE.md"
  ln -s "$TEST_SANDBOX/shared-instructions" "$TEST_HOME/.codex/AGENTS.md"
  : >"$MOCK_LOG"
  run_install --skip-codegraph --skip-instructions --no-multi-agent >"$TEST_SANDBOX/symlink-opt-out.out"
  [[ -L $TEST_HOME/.claude/CLAUDE.md && -L $TEST_HOME/.codex/AGENTS.md ]] || fail 'plugin-only install replaced instruction symlinks'
  [[ $(cat "$TEST_SANDBOX/shared-instructions") == 'Dotfile-managed instructions' ]] || fail 'plugin-only install changed symlink targets'
  assert_log_contains 'claude plugin update development-loop@doyled-it-skills'
  assert_log_contains 'codex plugin add development-loop@doyled-it-skills'
  pass 'opt-out flags skip their components'
}

scenario_dry_run_makes_no_changes() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_npm_mock
  run_install --full --dry-run >"$TEST_SANDBOX/fresh.out"
  [[ ! -s $MOCK_LOG ]] || fail 'fresh dry-run invoked an external command'
  assert_path_absent "$TEST_HOME/.config/agentic-dev-setup"
  assert_path_absent "$TEST_HOME/.claude"
  assert_path_absent "$TEST_HOME/.codex"
  seed_unrelated_configuration
  printf 'keep dry-run Claude instructions\n' >"$TEST_HOME/.claude/CLAUDE.md"
  printf 'keep dry-run Codex instructions\n' >"$TEST_HOME/.codex/AGENTS.md"
  cp "$TEST_HOME/.claude/CLAUDE.md" "$TEST_SANDBOX/claude.before"
  cp "$TEST_HOME/.codex/AGENTS.md" "$TEST_SANDBOX/codex.before"
  run_install --full --dry-run >"$TEST_SANDBOX/install.out"
  [[ ! -s $MOCK_LOG ]] || fail 'dry-run invoked an external command'
  assert_path_absent "$TEST_HOME/.config/agentic-dev-setup"
  cmp -s "$TEST_HOME/.claude/CLAUDE.md" "$TEST_SANDBOX/claude.before" || fail 'dry-run changed Claude instructions'
  cmp -s "$TEST_HOME/.codex/AGENTS.md" "$TEST_SANDBOX/codex.before" || fail 'dry-run changed Codex instructions'
  assert_unrelated_configuration_preserved
  assert_file_contains "$TEST_SANDBOX/install.out" 'Would install core plugins'
  assert_file_contains "$TEST_SANDBOX/install.out" 'Would install the full doyled-it plugin set'
  pass 'dry-run reports work without changing the system'
}

scenario_explicit_index_initializes_then_syncs_path_with_spaces() {
  local project
  local project_real
  new_sandbox
  project="$TEST_SANDBOX/project with spaces"
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_npm_mock
  mkdir -p "$project"
  project_real=$(cd "$project" && pwd -P)
  run_install --index "$project" >"$TEST_SANDBOX/install.out"
  assert_log_contains "codegraph init $project_real --yes"
  assert_log_contains "codegraph argc=3 arg1=<init> arg2=<$project_real> arg3=<--yes>"
  mkdir -p "$project/.codegraph"
  : >"$MOCK_LOG"
  run_install --index "$project" >"$TEST_SANDBOX/install.second.out"
  assert_log_contains "codegraph sync $project_real"
  pass 'explicit indexing initializes and syncs paths with spaces'
}

scenario_help_is_available() {
  new_sandbox
  run_install --help >"$TEST_SANDBOX/help.out"
  assert_file_contains "$TEST_SANDBOX/help.out" 'Usage:'
  assert_file_contains "$TEST_SANDBOX/help.out" '--index PATH'
  pass 'help documents installer modes'
}

scenario_codegraph_instruction_side_effects_are_reversible() {
  local target
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_instruction_mutating_codegraph_mock
  mkdir -p "$TEST_HOME/.claude" "$TEST_HOME/.codex"
  printf 'Original Claude instructions\n' >"$TEST_HOME/.claude/CLAUDE.md"
  printf 'Original Codex instructions\n' >"$TEST_HOME/.codex/AGENTS.md"
  cp "$TEST_HOME/.claude/CLAUDE.md" "$TEST_SANDBOX/claude.before"
  cp "$TEST_HOME/.codex/AGENTS.md" "$TEST_SANDBOX/codex.before"

  run_install >"$TEST_SANDBOX/install.out"
  env HOME="$TEST_HOME" bash "$ROOT/scripts/restore.sh" latest >"$TEST_SANDBOX/restore.out"
  cmp -s "$TEST_HOME/.claude/CLAUDE.md" "$TEST_SANDBOX/claude.before" || fail 'restore captured CodeGraph output instead of original Claude instructions'
  cmp -s "$TEST_HOME/.codex/AGENTS.md" "$TEST_SANDBOX/codex.before" || fail 'restore captured CodeGraph output instead of original Codex instructions'

  run_install --skip-instructions >"$TEST_SANDBOX/skip.out"
  cmp -s "$TEST_HOME/.claude/CLAUDE.md" "$TEST_SANDBOX/claude.before" || fail 'CodeGraph violated --skip-instructions for Claude'
  cmp -s "$TEST_HOME/.codex/AGENTS.md" "$TEST_SANDBOX/codex.before" || fail 'CodeGraph violated --skip-instructions for Codex'

  if FAIL_REGISTRATION=true run_install >"$TEST_SANDBOX/failure.out" 2>&1; then
    fail 'failed CodeGraph registration should fail setup'
  fi
  cmp -s "$TEST_HOME/.claude/CLAUDE.md" "$TEST_SANDBOX/claude.before" || fail 'failed CodeGraph registration changed original Claude instructions'
  cmp -s "$TEST_HOME/.codex/AGENTS.md" "$TEST_SANDBOX/codex.before" || fail 'failed CodeGraph registration changed original Codex instructions'

  for target in "$TEST_HOME/.claude/CLAUDE.md" "$TEST_HOME/.codex/AGENTS.md"; do
    printf '%s\n' '<!-- CODEGRAPH_START -->' 'Skip it when there is no index; indexing is the operator choice.' '<!-- CODEGRAPH_END -->' >>"$target"
  done
  run_install >"$TEST_SANDBOX/legacy.out"
  if grep -Fq 'Skip it when there is no index' "$TEST_HOME/.claude/CLAUDE.md" "$TEST_HOME/.codex/AGENTS.md"; then
    fail 'legacy CodeGraph marker block contradicts the canonical indexing policy'
  fi
  assert_file_contains "$TEST_HOME/.claude/CLAUDE.md" 'Original Claude instructions'
  assert_file_contains "$TEST_HOME/.codex/AGENTS.md" 'Original Codex instructions'
  pass 'CodeGraph instruction side effects preserve restore, opt-outs, and coherent policy'
}

scenario_marketplace_and_plugin_failures_are_not_masked() {
  local mode

  for mode in add-fail update-fail mismatch core-fail; do
    new_sandbox
    write_failing_claude_mock "$mode"
    if run_install --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/install.out" 2>&1; then
      fail "$mode should fail the core installation"
    fi
    case "$mode" in
      add-fail)
        if grep -Fq 'plugin marketplace update doyled-it-skills' "$MOCK_LOG"; then
          fail 'marketplace add failure was masked by an update attempt'
        fi
        ;;
      update-fail)
        if grep -Fq 'plugin marketplace add doyled-it/doyled-it-skills' "$MOCK_LOG"; then
          fail 'known marketplace update failure fell back to add'
        fi
        ;;
      mismatch)
        assert_file_contains "$TEST_SANDBOX/install.out" 'does not match expected source'
        ;;
    esac
  done

  pass 'marketplace and plugin failures preserve their real failure semantics'
}

write_stateful_claude_mock() {
  # Claude Code with installed plugins held in a state file: id<TAB>version, with versions taken from the fixture.
  local base="$TEST_SANDBOX/basebin"
  mkdir -p "$base"
  write_recording_mock claude
  mv "$TEST_BIN/claude" "$base/claude"
  cat >"$TEST_BIN/claude" <<'MOCK'
#!/usr/bin/env bash
state="$TEST_SANDBOX/claude-state.tsv"
touch "$state"
market_version() {
  "$REAL_NODE" -e "const fs=require('fs');const m=JSON.parse(fs.readFileSync(process.argv[1]+'/.claude-plugin/marketplace.json','utf8'));const p=m.plugins.find((x)=>x.name===process.argv[2]);let v=p&&p.version;if(p&&typeof p.source==='string'){try{v=JSON.parse(fs.readFileSync(process.argv[1]+'/'+p.source+'/.claude-plugin/plugin.json','utf8')).version||v}catch{}}console.log(v||'1.0.0')" "$MOCK_ROOT" "$1"
}
if [[ ${1-} == plugin && ${2-} == list ]]; then
  printf 'claude %s\n' "$*" >>"$MOCK_LOG"
  "$REAL_NODE" -e "
const fs=require('fs');
const rows=fs.readFileSync(process.argv[1],'utf8').split('\n').filter(Boolean).map((l)=>l.split('\t'));
const have=new Set(rows.map((r)=>r[0]));
console.log(JSON.stringify(rows.map(([id,version])=>({id,version,enabled:!(id.startsWith('development-loop@')&&!have.has('superpowers@doyled-it-skills'))}))));
" "$state"
  exit 0
fi
if [[ ${1-} == plugin && ${2-} == install ]]; then
  printf 'claude %s\n' "$*" >>"$MOCK_LOG"
  id=$3
  grep -q "^$id	" "$state" || printf '%s\t%s\n' "$id" "$(market_version "${id%@*}")" >>"$state"
  exit 0
fi
if [[ ${1-} == plugin && ${2-} == update ]]; then
  printf 'claude %s\n' "$*" >>"$MOCK_LOG"
  [[ ${MOCK_UPDATE_NOOP:-false} != true ]] || exit 0
  id=$3
  grep -v "^$id	" "$state" >"$state.new" || true
  printf '%s\t%s\n' "$id" "$(market_version "${id%@*}")" >>"$state.new"
  mv "$state.new" "$state"
  exit 0
fi
exec "$TEST_SANDBOX/basebin/claude" "$@"
MOCK
  chmod +x "$TEST_BIN/claude"
}

scenario_failed_claude_install_is_counted_once() {
  new_sandbox
  write_recording_mock claude
  if MOCK_FAIL_CLAUDE_INSTALL=skill-craft@doyled-it-skills run_install --claude-only --plugins skill-craft --skip-codegraph --skip-instructions >"$TEST_SANDBOX/once.out" 2>&1; then fail 'a failing Claude plugin install must fail the run'; fi
  assert_file_contains "$TEST_SANDBOX/once.out" '1 plugin installation(s) failed: skill-craft@doyled-it-skills'
  pass 'a failed Claude install is counted and listed once'
}

write_versioned_marketplace_mock() {
  local root="$TEST_SANDBOX/market"
  cp -R "$MOCK_ROOT" "$root"
  "$REAL_NODE" - "$root/.claude-plugin/marketplace.json" <<'JS'
const fs = require('node:fs');
const file = process.argv[2];
const marketplace = JSON.parse(fs.readFileSync(file, 'utf8'));
const versions = {
  'development-loop': '1.8.0',
  roadmap: '1.3.0',
  'nonfiction-superpowers': '1.2.0',
};
for (const plugin of marketplace.plugins) {
  if (Object.hasOwn(versions, plugin.name)) plugin.version = versions[plugin.name];
}
fs.writeFileSync(file, JSON.stringify(marketplace));
JS
  MOCK_ROOT="$root"
}

scenario_claude_installs_the_whole_set_and_updates_old_installs() {
  local id
  local list
  new_sandbox
  write_versioned_marketplace_mock
  write_stateful_claude_mock
  printf '%s\t%s\n' development-loop@doyled-it-skills 1.6.0 roadmap@doyled-it-skills 1.2.0 nonfiction-superpowers@doyled-it-skills 1.0.0 >"$TEST_SANDBOX/claude-state.tsv"
  run_install --claude-only --plugins development-loop,roadmap,nonfiction-superpowers --skip-codegraph --skip-instructions >"$TEST_SANDBOX/set.out" 2>&1 || { cat "$TEST_SANDBOX/set.out" >&2; fail 'installer must succeed from older installs'; }
  for id in $(closure_ids development-loop roadmap nonfiction-superpowers); do
    grep -q "^$id	" "$TEST_SANDBOX/claude-state.tsv" || fail "$id is not installed"
  done
  list=$(env HOME="$TEST_HOME" PATH="$TEST_BIN:/usr/bin:/bin" claude plugin list --json)
  [[ $list != *'"enabled":false'* ]] || fail 'a plugin is disabled by an unmet dependency'
  grep -Fq 'development-loop@doyled-it-skills	1.8.0' "$TEST_SANDBOX/claude-state.tsv" || fail 'development-loop was not updated'
  grep -Fq 'roadmap@doyled-it-skills	1.3.0' "$TEST_SANDBOX/claude-state.tsv" || fail 'roadmap was not updated'
  grep -Fq 'nonfiction-superpowers@doyled-it-skills	1.2.0' "$TEST_SANDBOX/claude-state.tsv" || fail 'nonfiction-superpowers was not updated'
  assert_log_contains 'claude plugin update development-loop@doyled-it-skills'
  assert_log_contains 'claude plugin install superpowers@doyled-it-skills -y'
  if grep -Fq 'claude plugin update superpowers@' "$MOCK_LOG"; then fail 'a plugin installed in this run must not also be updated'; fi
  pass 'Claude Code installs the whole set and updates older installs to marketplace versions'
}

write_codex_wrapper_mock() {
  # Wraps the recording Codex mock: hangs on an unfiltered plugin list, reports a versioned plugin for a filtered one.
  local base="$TEST_SANDBOX/basebin"
  mkdir -p "$base"
  write_recording_mock codex
  mv "$TEST_BIN/codex" "$base/codex"
  cat >"$TEST_BIN/codex" <<'MOCK'
#!/usr/bin/env bash
if [[ ${1-} == plugin && ${2-} == list ]]; then
  if [[ " $* " == *' -m '* ]]; then
    printf 'codex %s\n' "$*" >>"$MOCK_LOG"
    version=1.2.0
    [[ ${MOCK_CODEX_DRIFT:-false} != true || ! -f $TEST_SANDBOX/upgraded ]] || version=1.3.0
    printf '{"installed":[{"pluginId":"roadmap@doyled-it-skills","installed":true,"version":"%s"}]}\n' "$version"
    exit 0
  fi
  if [[ ${MOCK_CODEX_HANG:-false} == true ]]; then
    printf 'codex %s\n' "$*" >>"$MOCK_LOG"
    exec sleep 20
  fi
  if [[ ${MOCK_CODEX_HANG:-false} == trap ]]; then
    printf 'codex %s\n' "$*" >>"$MOCK_LOG"
    trap '' TERM
    i=0
    while ((i < 120)); do sleep 1; i=$((i + 1)); done
    exit 0
  fi
fi
if [[ ${1-} == plugin && ${2-} == marketplace && ${3-} == upgrade ]]; then
  : >"$TEST_SANDBOX/upgraded"
  cp "$HOME/.codex/config.toml" "$TEST_SANDBOX/config.at-upgrade" 2>/dev/null || true
fi
exec "$TEST_SANDBOX/basebin/codex" "$@"
MOCK
  chmod +x "$TEST_BIN/codex"
}

scenario_codex_verification_does_not_hang() {
  local started=$SECONDS
  new_sandbox
  write_recording_mock claude
  write_codex_wrapper_mock
  MOCK_CODEX_HANG=true AGENTIC_CLI_TIMEOUT=2 run_install --skip-codegraph --skip-instructions >"$TEST_SANDBOX/hang.out" 2>&1 || { cat "$TEST_SANDBOX/hang.out" >&2; fail 'a stalled Codex plugin list must not fail the install'; }
  assert_file_contains "$TEST_SANDBOX/hang.out" 'timed out after 2s: codex plugin list --json'
  (( SECONDS - started < 15 )) || fail 'the stalled Codex plugin list was not cut off'
  pass 'a stalled Codex plugin list is cut off with a message naming the call'
}

scenario_codex_legacy_marketplace_source_is_rewritten() {
  local config
  local legacy='https://github.com/doyled-it/claude-skills.git'
  local current='https://github.com/doyled-it/doyled-it-skills.git'
  new_sandbox
  config="$TEST_HOME/.codex/config.toml"
  write_recording_mock claude
  write_codex_wrapper_mock
  mkdir -p "$TEST_HOME/.codex"
  printf '%s\n' 'notify = ["notify-user"]' '' '[marketplaces.other]' "source = \"$legacy\"" '' '[marketplaces.doyled-it-skills]' 'last_updated = "2026-01-01T00:00:00Z"' "source = \"$legacy\"" 'ref = "main"' '' '[plugins."roadmap@doyled-it-skills"]' 'enabled = true' >"$config"
  cp "$config" "$TEST_SANDBOX/config.legacy"
  MOCK_MP_PRESENT=true MOCK_MP_REPO=doyled-it/claude-skills run_install --codex-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/legacy.out" 2>&1 || { cat "$TEST_SANDBOX/legacy.out" >&2; fail 'installer must succeed with a legacy Codex source'; }
  sed "/^\[marketplaces.doyled-it-skills\]/,/^\$/ s|$legacy|$current|" "$TEST_SANDBOX/config.legacy" >"$TEST_SANDBOX/config.expected"
  cmp -s "$config" "$TEST_SANDBOX/config.expected" || { diff "$TEST_SANDBOX/config.expected" "$config" >&2; fail 'only the doyled-it-skills source value may change'; }
  grep -Fq "$current" "$TEST_SANDBOX/config.at-upgrade" || fail 'the marketplace upgrade ran before the source was rewritten'
  assert_log_contains 'codex plugin marketplace upgrade doyled-it-skills'
  assert_log_contains 'codex plugin add roadmap@doyled-it-skills'
  if grep -Eq 'codex plugin marketplace (remove|add)' "$MOCK_LOG"; then fail 'the marketplace must not be removed and re-added'; fi
  [[ $(find "$TEST_HOME/.config/agentic-dev-setup/codex-config-backups" -name config.toml | wc -l | tr -d ' ') -eq 1 ]] || fail 'config.toml was not backed up once'
  cmp -s "$(find "$TEST_HOME/.config/agentic-dev-setup/codex-config-backups" -name config.toml)" "$TEST_SANDBOX/config.legacy" || fail 'the backup is not the original config.toml'
  MOCK_MP_PRESENT=true run_install --codex-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/legacy-again.out" 2>&1 || fail 'a second run must succeed'
  [[ $(find "$TEST_HOME/.config/agentic-dev-setup/codex-config-backups" -name config.toml | wc -l | tr -d ' ') -eq 1 ]] || fail 'a current source must not be backed up again'
  pass 'a legacy Codex marketplace source is rewritten in place, backed up, and upgraded'
}

write_python_mock() {
  # Python 3.11 reports True for the version probe; parse checks log the file and exit with MOCK_TOML_STATUS.
  cat >"$TEST_BIN/python3" <<'MOCK'
#!/usr/bin/env bash
if [[ $* == *version_info* ]]; then printf '%s\n' "${MOCK_PY_311:-True}"; exit 0; fi
printf 'python3 toml-check %s\n' "${@: -1}" >>"$MOCK_LOG"
exit "${MOCK_TOML_STATUS:-0}"
MOCK
  chmod +x "$TEST_BIN/python3"
}

LEGACY_URL='https://github.com/doyled-it/claude-skills.git'
CURRENT_URL='https://github.com/doyled-it/doyled-it-skills.git'

seed_legacy_codex_config() {
  mkdir -p "$TEST_HOME/.codex"
  printf '%s\n' '[marketplaces.doyled-it-skills]' "source = \"${1:-$LEGACY_URL}\"" 'ref = "main"' >"$TEST_HOME/.codex/config.toml"
}

run_legacy_codex_install() {
  MOCK_MP_PRESENT=true MOCK_MP_REPO=doyled-it/claude-skills run_install --codex-only --skip-codegraph --skip-instructions
}

scenario_codex_source_rewrite_is_parse_validated() {
  new_sandbox
  write_recording_mock claude
  write_codex_wrapper_mock
  write_python_mock
  seed_legacy_codex_config
  run_legacy_codex_install >"$TEST_SANDBOX/ok.out" 2>&1 || fail 'rewrite with a Python 3.11 validator must succeed'
  assert_log_contains 'python3 toml-check '
  assert_log_contains '/.codex/config.toml.agentic-dev-setup.'
  grep -Fq "$CURRENT_URL" "$TEST_HOME/.codex/config.toml" || fail 'source was not rewritten'

  new_sandbox
  write_recording_mock claude
  write_codex_wrapper_mock
  write_python_mock
  seed_legacy_codex_config
  cp "$TEST_HOME/.codex/config.toml" "$TEST_SANDBOX/config.before"
  if MOCK_TOML_STATUS=1 run_legacy_codex_install >"$TEST_SANDBOX/bad.out" 2>&1; then fail 'a rewrite that does not parse must fail'; fi
  assert_file_contains "$TEST_SANDBOX/bad.out" 'does not parse'
  cmp -s "$TEST_HOME/.codex/config.toml" "$TEST_SANDBOX/config.before" || fail 'config.toml changed after a failed validation'
  [[ -z $(find "$TEST_HOME/.codex" -name '*.tmp') ]] || fail 'a temp file was left behind after a failed validation'
  [[ ! -e $TEST_HOME/.config/agentic-dev-setup/codex-config-backups ]] || fail 'a backup was made before validation passed'

  new_sandbox
  write_recording_mock claude
  write_codex_wrapper_mock
  write_python_mock
  seed_legacy_codex_config
  MOCK_PY_311=False run_legacy_codex_install >"$TEST_SANDBOX/skip.out" 2>&1 || fail 'a missing TOML validator must not fail the rewrite'
  assert_file_contains "$TEST_SANDBOX/skip.out" 'TOML validation skipped'
  grep -Fq "$CURRENT_URL" "$TEST_HOME/.codex/config.toml" || fail 'source was not rewritten without a validator'
  pass 'the Codex source rewrite is parse-validated, leaves no temp file on failure, and says when validation is skipped'
}

scenario_codex_source_rewrite_keeps_a_symlinked_config() {
  new_sandbox
  write_recording_mock claude
  write_codex_wrapper_mock
  mkdir -p "$TEST_HOME/.codex" "$TEST_SANDBOX/dotfiles"
  printf '%s\n' '[marketplaces.doyled-it-skills]' "source = \"$LEGACY_URL\"" >"$TEST_SANDBOX/dotfiles/config.toml"
  ln -s "$TEST_SANDBOX/dotfiles/config.toml" "$TEST_HOME/.codex/config.toml"
  run_legacy_codex_install >"$TEST_SANDBOX/link.out" 2>&1 || { cat "$TEST_SANDBOX/link.out" >&2; fail 'a symlinked config.toml must be handled'; }
  [[ -L $TEST_HOME/.codex/config.toml ]] || fail 'the config.toml symlink was replaced by a file'
  grep -Fq "$CURRENT_URL" "$TEST_SANDBOX/dotfiles/config.toml" || fail 'the symlink target was not rewritten'
  [[ -z $(find "$TEST_SANDBOX/dotfiles" "$TEST_HOME/.codex" -name '*.tmp') ]] || fail 'a temp file was left behind'
  pass 'a symlinked Codex config.toml keeps its link and the target is rewritten'
}

scenario_codex_other_legacy_source_forms_are_left_as_is() {
  new_sandbox
  write_recording_mock claude
  write_codex_wrapper_mock
  seed_legacy_codex_config 'doyled-it/claude-skills'
  cp "$TEST_HOME/.codex/config.toml" "$TEST_SANDBOX/config.before"
  run_legacy_codex_install >"$TEST_SANDBOX/other.out" 2>&1 || fail 'an unrecognized legacy form must not fail the install'
  cmp -s "$TEST_HOME/.codex/config.toml" "$TEST_SANDBOX/config.before" || fail 'an unrecognized source form was rewritten'
  assert_file_contains "$TEST_SANDBOX/other.out" 'source as is'
  pass 'a legacy source in another form is reported and left as is'
}

scenario_codex_resource_drift_fails_with_a_readable_label() {
  new_sandbox
  write_recording_mock claude
  write_codex_wrapper_mock
  seed_legacy_codex_config
  if MOCK_CODEX_DRIFT=true run_legacy_codex_install >"$TEST_SANDBOX/drift.out" 2>&1; then fail 'changed plugin versions after re-sourcing must fail the run'; fi
  assert_file_contains "$TEST_SANDBOX/drift.out" 'codex marketplace re-source check'
  if grep -Fq 'resource-check' "$TEST_SANDBOX/drift.out"; then fail 'a fake plugin id leaked into the final message'; fi
  pass 'a version change after re-sourcing fails with a readable label'
}

scenario_stalled_calls_are_killed_even_when_they_ignore_terminate() {
  local started=$SECONDS
  new_sandbox
  write_recording_mock claude
  write_codex_wrapper_mock
  MOCK_CODEX_HANG=trap AGENTIC_CLI_TIMEOUT=1 run_install --skip-codegraph --skip-instructions >"$TEST_SANDBOX/trap.out" 2>&1 || fail 'a stalled plugin list must not fail the install'
  assert_file_contains "$TEST_SANDBOX/trap.out" 'timed out after 1s: codex plugin list --json'
  (( SECONDS - started < 30 )) || fail 'a call that ignores TERM was not killed'
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  if AGENTIC_CLI_TIMEOUT=abc run_install --skip-codegraph --skip-instructions >"$TEST_SANDBOX/badtimeout.out" 2>&1; then fail 'a non-numeric AGENTIC_CLI_TIMEOUT must be refused'; fi
  assert_file_contains "$TEST_SANDBOX/badtimeout.out" 'AGENTIC_CLI_TIMEOUT must be a positive whole number of seconds'
  pass 'stalled calls are killed after TERM is ignored and the timeout value is validated'
}

scenario_stalled_claude_and_retire_lists_fail_fast() {
  local started=$SECONDS
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  write_recording_mock codegraph
  write_full_runtime_mocks
  if MOCK_HANG_LIST=claude AGENTIC_CLI_TIMEOUT=2 run_install --full --claude-only >"$TEST_SANDBOX/retire.out" 2>&1; then fail 'a stalled list while retiring plugins must fail'; fi
  assert_file_contains "$TEST_SANDBOX/retire.out" 'timed out after 2s: claude plugin list --json'
  assert_file_contains "$TEST_SANDBOX/retire.out" 'retired plugins'
  (( SECONDS - started < 15 )) || fail 'the retire path did not fail fast'
  started=$SECONDS
  new_sandbox
  write_recording_mock claude
  MOCK_HANG_LIST=claude AGENTIC_CLI_TIMEOUT=2 run_install --claude-only --skip-codegraph --skip-instructions >"$TEST_SANDBOX/claude-hang.out" 2>&1 || fail 'a stalled Claude list outside --full only warns'
  assert_file_contains "$TEST_SANDBOX/claude-hang.out" 'timed out after 2s: claude plugin list --json'
  (( SECONDS - started < 15 )) || fail 'stalled Claude plugin lists were not all cut off'
  pass 'a stalled Claude plugin list is cut off in the retire path and in verification'
}

scenario_claude_prefers_the_plugin_manifest_version() {
  new_sandbox
  write_versioned_marketplace_mock
  mkdir -p "$MOCK_ROOT/plugins/roadmap/.claude-plugin"
  printf '{"name":"roadmap","version":"1.4.0"}\n' >"$MOCK_ROOT/plugins/roadmap/.claude-plugin/plugin.json"
  write_stateful_claude_mock
  printf '%s\t%s\n' roadmap@doyled-it-skills 1.2.0 >"$TEST_SANDBOX/claude-state.tsv"
  run_install --claude-only --plugins roadmap --skip-codegraph --skip-instructions >"$TEST_SANDBOX/manifest.out" 2>&1 || { cat "$TEST_SANDBOX/manifest.out" >&2; fail 'the plugin manifest version must win over the marketplace entry'; }
  grep -Fq 'roadmap@doyled-it-skills	1.4.0' "$TEST_SANDBOX/claude-state.tsv" || fail 'roadmap was not updated to the manifest version'
  pass 'the plugin manifest version is preferred over the marketplace entry'
}

scenario_every_stale_claude_plugin_is_reported_once() {
  new_sandbox
  write_versioned_marketplace_mock
  write_stateful_claude_mock
  printf '%s\t%s\n' development-loop@doyled-it-skills 1.6.0 roadmap@doyled-it-skills 1.2.0 nonfiction-superpowers@doyled-it-skills 1.0.0 >"$TEST_SANDBOX/claude-state.tsv"
  if MOCK_UPDATE_NOOP=true run_install --claude-only --plugins development-loop,roadmap,nonfiction-superpowers --skip-codegraph --skip-instructions >"$TEST_SANDBOX/stale.out" 2>&1; then fail 'plugins stuck on old versions must fail the run'; fi
  assert_file_contains "$TEST_SANDBOX/stale.out" '3 plugin installation(s) failed'
  [[ $(grep -o 'roadmap@doyled-it-skills' "$TEST_SANDBOX/stale.out" | wc -l | tr -d ' ') -ge 1 ]] || fail 'roadmap missing from the failure message'
  [[ $(grep '^error:' "$TEST_SANDBOX/stale.out" | grep -o 'nonfiction-superpowers@doyled-it-skills' | wc -l | tr -d ' ') -eq 1 ]] || fail 'a stale id is not listed exactly once in the final message'
  pass 'every stale Claude plugin is counted and listed once'
}

new_ks_sandbox() {
  new_sandbox
  write_recording_mock claude
  write_recording_mock codex
  cat >"$TEST_BIN/ks" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '<%s>' "$@" >>"$TEST_SANDBOX/ks.log"
printf '\n' >>"$TEST_SANDBOX/ks.log"
if [[ $1 == tree ]]; then
  cat <<'JSON'
{"packages":[
  {"name":"custom","children":[{"name":"workflow","children":[{"name":"superpowers","children":[]}]}]},
  {"name":"development-loop","children":[{"name":"workflow","repeated":true,"children":[]}]},
  {"name":"roadmap","children":[]}
]}
JSON
fi
if [[ $1 == add ]]; then
  # Count the plugin specs: everything after "add" except flags and the values of --marketplace and --agent.
  specs=()
  shift
  while (($#)); do
    case $1 in
      --marketplace | --agent) shift ;;
      -*) ;;
      *) specs+=("$1") ;;
    esac
    shift
  done
  if ((${#specs[@]} > 1)); then
    # An older ks refuses several packages with --marketplace as a usage error before it reads or writes anything.
    if [[ ${MOCK_KS_COMBINED_STATUS:-0} == 2 ]]; then
      printf 'error: source and pin options require exactly one package\n' >&2
    fi
    exit "${MOCK_KS_COMBINED_STATUS:-0}"
  fi
  if [[ ${specs[0]} == development-loop ]]; then
    exit "${MOCK_KS_ADD_STATUS:-0}"
  fi
fi
MOCK
  chmod +x "$TEST_BIN/ks"
  : >"$TEST_SANDBOX/ks.log"
}

run_ks_install() {
  # The child expands its own scratch HOME and argument vector.
  # shellcheck disable=SC2016
  env -i HOME="$TEST_HOME" PATH="$TEST_BIN:$TEST_HOME/npm-runtime/bin:/usr/bin:/bin" \
    KNACKSACK_CONFIG_DIR="$TEST_HOME/ks/config" KNACKSACK_STATE_DIR="$TEST_HOME/ks/state" \
    KNACKSACK_CACHE_DIR="$TEST_HOME/ks/cache" REAL_NODE="$REAL_NODE" MOCK_ROOT="$MOCK_ROOT" \
    TEST_SANDBOX="$TEST_SANDBOX" MOCK_LOG="$MOCK_LOG" MOCK_KS_ADD_STATUS="${MOCK_KS_ADD_STATUS:-0}" MOCK_KS_COMBINED_STATUS="${MOCK_KS_COMBINED_STATUS:-0}" \
    bash -c 'printf "HOME=%s\n" "$HOME"; exec bash "$@"' bash "$ROOT/install.sh" \
    --use-ks --skip-codegraph --skip-instructions "$@" </dev/null
}

assert_ks_commands() {
  diff -u "$TEST_SANDBOX/ks.expected" "$TEST_SANDBOX/ks.log" || fail 'unexpected ks arguments'
  if grep -Eq '^(claude|codex) plugin (marketplace|add|install|update|uninstall|remove) ' "$MOCK_LOG"; then
    fail 'ks mode must delegate plugin changes to ks'
  fi
}

expect_ks_add_each() {
  local agent=$1
  local root
  local target=''
  shift
  if [[ -n $agent ]]; then target="<--agent><$agent>"; fi
  for root in "$@"; do
    printf '<add><-g><--marketplace><doyled-it-skills=https://github.com/doyled-it/doyled-it-skills.git>%s<%s>\n' "$target" "$root"
  done
}

expect_ks_add_once() {
  local agent=$1
  local root
  local target=''
  shift
  if [[ -n $agent ]]; then target="<--agent><$agent>"; fi
  printf '<add><-g><--marketplace><doyled-it-skills=https://github.com/doyled-it/doyled-it-skills.git>%s' "$target"
  for root in "$@"; do printf '<%s>' "$root"; done
  printf '\n'
}

expect_ks_finish() {
  local agent=$1
  local target=''
  if [[ -n $agent ]]; then target="<--agent><$agent>"; fi
  printf '<sync><-g>%s\n<doctor><-g>\n' "$target"
}

# One combined add for several roots, then the shared sync and doctor.
expect_ks_install() {
  local agent=$1
  shift
  expect_ks_add_once "$agent" "$@"
  expect_ks_finish "$agent"
}

scenario_ks_install_modes() {
  new_ks_sandbox
  expect_ks_install '' development-loop roadmap >"$TEST_SANDBOX/ks.expected"
  run_ks_install >"$TEST_SANDBOX/out"
  assert_ks_commands
  assert_log_contains 'codex features enable multi_agent'
  pass 'ks installs the default roots in one add and checks global state'

  new_ks_sandbox
  write_full_runtime_mocks
  expect_ks_install '' development-loop roadmap nonfiction-superpowers skill-craft interface-craft \
    claude-md-management claude-security code-review code-simplifier mcp-server-dev pyright-lsp typescript-lsp >"$TEST_SANDBOX/ks.expected"
  run_ks_install --full >"$TEST_SANDBOX/out"
  assert_ks_commands
  assert_log_contains 'runtime protocol verification'
  pass 'ks full mode installs the full roots in one add and retains runtime setup'

  new_ks_sandbox
  expect_ks_install '' skill-craft printable-parts >"$TEST_SANDBOX/ks.expected"
  run_ks_install --plugins 'skill-craft, printable-parts' >"$TEST_SANDBOX/out"
  assert_ks_commands
  pass 'ks uses explicitly selected plugin roots'

  new_ks_sandbox
  expect_ks_install claude development-loop roadmap >"$TEST_SANDBOX/ks.expected"
  run_ks_install --claude-only >"$TEST_SANDBOX/out"
  assert_ks_commands
  if grep -q '^codex ' "$MOCK_LOG"; then fail 'single-agent install called the other agent'; fi
  pass 'ks records the selected agent and restricts sync'

  new_ks_sandbox
  : >"$TEST_SANDBOX/ks.expected"
  run_ks_install --dry-run --codex-only --plugins roadmap >"$TEST_SANDBOX/out"
  assert_ks_commands
  [[ ! -s $MOCK_LOG ]] || fail 'ks dry-run must not execute agent commands'
  assert_file_contains "$TEST_SANDBOX/out" 'ks add -g --marketplace doyled-it-skills=https://github.com/doyled-it/doyled-it-skills.git --agent codex roadmap'
  assert_file_contains "$TEST_SANDBOX/out" 'ks sync -g --agent codex'
  assert_file_contains "$TEST_SANDBOX/out" 'ks doctor -g'
  if grep -q 'one package per call' "$TEST_SANDBOX/out"; then fail 'a single root has no fallback to describe'; fi
  pass 'ks dry-run prints commands without invoking ks or either agent'

  new_ks_sandbox
  : >"$TEST_SANDBOX/ks.expected"
  run_ks_install --dry-run --claude-only >"$TEST_SANDBOX/out"
  assert_ks_commands
  assert_file_contains "$TEST_SANDBOX/out" 'ks add -g --marketplace doyled-it-skills=https://github.com/doyled-it/doyled-it-skills.git --agent claude development-loop roadmap'
  if [[ $(grep -c 'Would run ks add' "$TEST_SANDBOX/out") != 1 ]]; then fail 'dry-run must list one combined add'; fi
  assert_file_contains "$TEST_SANDBOX/out" 'If this ks takes one package per call (exit 2), would add the plugins one at a time'
  pass 'ks dry-run lists the single combined add and the fallback rule'
}

scenario_ks_exit_codes() {
  new_ks_sandbox
  {
    expect_ks_add_once '' development-loop roadmap
    expect_ks_add_each '' development-loop roadmap
    expect_ks_finish ''
  } >"$TEST_SANDBOX/ks.expected"
  MOCK_KS_COMBINED_STATUS=2 run_ks_install >"$TEST_SANDBOX/out" 2>&1 || fail 'an older ks must still install through one add per plugin'
  assert_ks_commands
  assert_file_contains "$TEST_SANDBOX/out" 'this ks takes one package per call (it refused several with --marketplace); adding the plugins one at a time, so you are asked once per plugin'
  if grep -q 'plugin installation(s) failed' "$TEST_SANDBOX/out"; then fail 'the refused combined call must not be counted'; fi
  pass 'an older ks that refuses several packages (exit 2) gets one add per plugin'

  new_ks_sandbox
  {
    expect_ks_add_once codex development-loop roadmap
    expect_ks_add_each codex development-loop roadmap
    expect_ks_finish codex
  } >"$TEST_SANDBOX/ks.expected"
  MOCK_KS_COMBINED_STATUS=2 run_ks_install --codex-only >"$TEST_SANDBOX/out" 2>&1 || fail 'the fallback must keep the agent option'
  assert_ks_commands
  pass 'the one-at-a-time route keeps the selected agent'

  new_ks_sandbox
  {
    expect_ks_add_once '' development-loop roadmap
    expect_ks_add_each '' development-loop roadmap
    expect_ks_finish ''
  } >"$TEST_SANDBOX/ks.expected"
  if MOCK_KS_COMBINED_STATUS=2 MOCK_KS_ADD_STATUS=1 run_ks_install >"$TEST_SANDBOX/out" 2>&1; then fail 'a plugin that fails alone must fail setup'; fi
  assert_ks_commands
  assert_file_contains "$TEST_SANDBOX/out" '1 plugin installation(s) failed: development-loop'
  pass 'on an older ks one bad plugin is counted and the rest still install'

  new_ks_sandbox
  expect_ks_install '' development-loop roadmap >"$TEST_SANDBOX/ks.expected"
  if MOCK_KS_COMBINED_STATUS=1 run_ks_install >"$TEST_SANDBOX/out" 2>&1; then fail 'a failed or declined combined add must fail setup'; fi
  assert_ks_commands
  assert_file_contains "$TEST_SANDBOX/out" 'ks add failed or was declined (exit 1); nothing is retried'
  assert_file_contains "$TEST_SANDBOX/out" 'To add the plugins one at a time, run:'
  assert_file_contains "$TEST_SANDBOX/out" 'ks add -g --marketplace doyled-it-skills=https://github.com/doyled-it/doyled-it-skills.git development-loop'
  assert_file_contains "$TEST_SANDBOX/out" 'ks add -g --marketplace doyled-it-skills=https://github.com/doyled-it/doyled-it-skills.git roadmap'
  assert_file_contains "$TEST_SANDBOX/out" '1 plugin installation(s) failed: ks add'
  if ! grep -Eq '^ks add -g --marketplace [^ ]+ roadmap$' "$TEST_SANDBOX/out"; then fail 'the per-plugin commands must start at the line start for copy and paste'; fi
  pass 'a failed or declined combined add is not retried, prints the per-plugin commands and still runs sync and doctor'

  new_ks_sandbox
  seed_legacy claude 'development-loop@doyled-it-skills roadmap@doyled-it-skills' ''
  expect_ks_install '' development-loop roadmap >"$TEST_SANDBOX/ks.expected"
  if MOCK_KS_COMBINED_STATUS=1 run_ks_install --remove-legacy --yes >"$TEST_SANDBOX/out" 2>&1; then fail 'a failed combined add must fail setup'; fi
  assert_ks_commands
  if grep -q 'ks adopt' "$TEST_SANDBOX/out"; then fail 'adoption must not run after a failed add'; fi
  pass 'adoption is skipped after a failed combined add even with native copies present'

  new_ks_sandbox
  {
    expect_ks_add_once '' development-loop roadmap
    expect_ks_add_each '' development-loop roadmap | sed -n '1p'
  } >"$TEST_SANDBOX/ks.expected"
  if MOCK_KS_COMBINED_STATUS=2 MOCK_KS_ADD_STATUS=2 run_ks_install >"$TEST_SANDBOX/out" 2>&1; then fail 'a usage error on the first single add must stop setup'; fi
  assert_ks_commands
  assert_file_contains "$TEST_SANDBOX/out" 'installer bug'
  pass 'a real usage error still stops the installer after the older-ks route starts'

  new_ks_sandbox
  expect_ks_install codex development-loop roadmap >"$TEST_SANDBOX/ks.expected"
  if MOCK_KS_COMBINED_STATUS=1 run_ks_install --codex-only >"$TEST_SANDBOX/out" 2>&1; then fail 'a failed combined add must fail setup'; fi
  assert_ks_commands
  assert_file_contains "$TEST_SANDBOX/out" 'ks add -g --marketplace doyled-it-skills=https://github.com/doyled-it/doyled-it-skills.git --agent codex roadmap'
  pass 'the printed per-plugin commands keep the selected agent'

  new_ks_sandbox
  {
    expect_ks_add_once '' development-loop
    expect_ks_finish ''
  } >"$TEST_SANDBOX/ks.expected"
  if MOCK_KS_ADD_STATUS=1 run_ks_install --plugins development-loop >"$TEST_SANDBOX/out" 2>&1; then fail 'ks failure must fail setup'; fi
  assert_ks_commands
  assert_file_contains "$TEST_SANDBOX/out" '1 plugin installation(s) failed: development-loop'
  if grep -q 'one package per call' "$TEST_SANDBOX/out"; then fail 'a single root must not retry the same call'; fi
  pass 'a failed single-root add is counted once and not retried'

  new_ks_sandbox
  expect_ks_add_once '' development-loop >"$TEST_SANDBOX/ks.expected"
  if MOCK_KS_ADD_STATUS=2 run_ks_install --plugins development-loop >"$TEST_SANDBOX/out" 2>&1; then fail 'ks usage error must stop setup'; fi
  assert_ks_commands
  assert_file_contains "$TEST_SANDBOX/out" 'installer bug'
  pass 'a ks usage error stops the installer at the bad command'

  new_ks_sandbox
  expect_ks_install '' development-loop roadmap >"$TEST_SANDBOX/ks.expected"
  MOCK_KS_COMBINED_STATUS=4 run_ks_install >"$TEST_SANDBOX/out"
  assert_ks_commands
  if grep -q 'one package per call' "$TEST_SANDBOX/out"; then fail 'exit 4 must not trigger the fallback'; fi
  pass 'ks exit 4 does not count as a failure and does not retry'

  new_ks_sandbox
  mv "$TEST_BIN/ks" "$TEST_BIN/unused-ks"
  if run_ks_install >"$TEST_SANDBOX/out" 2>&1; then fail 'missing ks must fail setup'; fi
  assert_file_contains "$TEST_SANDBOX/out" 'ks is required by --use-ks'
  assert_file_contains "$TEST_SANDBOX/out" 'cargo install --git https://github.com/doyled-it/knacksack --locked knacksack'
  [[ ! -s $MOCK_LOG ]] || fail 'missing ks should fail before agent commands'
  pass 'missing ks prints one install command before any agent changes'
}

scenario_ks_adoption() {
  new_ks_sandbox
  seed_legacy claude 'development-loop@doyled-it-skills superpowers@superpowers-marketplace roadmap@doyled-it-skills|project custom@doyled-it-skills' ''
  seed_legacy codex 'unrelated@other' ''
  expect_ks_install '' development-loop roadmap >"$TEST_SANDBOX/ks.expected"
  printf '<tree><-g><--json>\n' >>"$TEST_SANDBOX/ks.expected"
  run_ks_install --remove-legacy >"$TEST_SANDBOX/out"
  assert_ks_commands
  assert_file_contains "$TEST_SANDBOX/out" 'ks adopt -g development-loop@doyled-it-skills superpowers@superpowers-marketplace'
  if grep -q 'ks adopt .*--yes' "$TEST_SANDBOX/out"; then fail 'adoption consent must be explicit'; fi
  printf '<adopt><-g><--yes><development-loop@doyled-it-skills><superpowers@superpowers-marketplace>\n' >>"$TEST_SANDBOX/ks.expected"
  : >"$TEST_SANDBOX/ks.log"
  run_ks_install --yes >"$TEST_SANDBOX/out"
  assert_ks_commands
  pass 'ks adopts matching global native copies only with explicit unattended consent'
}

scenario_ks_install_modes
scenario_ks_exit_codes
scenario_ks_adoption
scenario_core_install_is_native_reversible_and_idempotent
scenario_missing_codex_warns_and_continues
scenario_missing_codegraph_installs_known_good_package
scenario_missing_codegraph_requires_npm
scenario_malformed_markers_fail_without_changes
scenario_identical_repeated_blocks_collapse_to_one
scenario_repeated_blocks_that_differ_or_are_unbalanced_fail
scenario_restore_removes_files_that_were_absent
scenario_full_installs_the_doyled_it_set_for_both_agents
scenario_plugins_option_replaces_roots_and_validates_names
scenario_legacy_marketplace_alias_is_a_match
scenario_one_codex_plugin_failure_is_counted_and_others_install
scenario_missing_plugin_set_script_fails_codex_only
scenario_autoupdate_write_is_safe
scenario_old_marketplace_duplicates_warn_and_are_not_removed
scenario_unreadable_plugin_list_only_warns
scenario_dangling_settings_symlink_is_refused_and_kept
scenario_claude_install_and_marketplace_failures_name_the_target
scenario_missing_claude_plugin_is_reported
scenario_remove_legacy_removes_duplicates_and_replaced_plugins
scenario_remove_legacy_keeps_marketplace_with_other_plugins
scenario_remove_legacy_skips_a_host_whose_install_failed
scenario_remove_legacy_dry_run_makes_no_changes
scenario_duplicate_warning_offers_remove_legacy
scenario_full_leaves_local_scope_plugins_alone
scenario_remove_legacy_ignores_local_scope_copies
scenario_codex_does_not_warn_about_claude_security
scenario_remove_legacy_skips_when_the_fresh_list_lacks_a_set_id
scenario_remove_legacy_keeps_codex_marketplace_with_other_plugins
scenario_remove_legacy_ignores_a_set_present_only_at_project_scope
scenario_remove_legacy_skips_a_host_whose_unfiltered_list_stalls
scenario_remove_legacy_skips_marketplace_removal_when_the_marketplace_list_stalls
scenario_remove_legacy_keeps_a_marketplace_it_emptied_nothing_from
scenario_remove_legacy_removes_nothing_after_a_claude_install_failure
scenario_remove_legacy_removes_nothing_when_the_claude_set_is_unresolved
scenario_remove_legacy_keeps_the_marketplace_of_a_failed_uninstall
scenario_remove_legacy_treats_a_disabled_doyled_it_copy_as_missing
scenario_missing_node_fails_before_changes
scenario_full_runtime_failures_are_fatal
scenario_full_runtime_rejects_shadowed_tools_and_foreign_mcp
scenario_full_retires_only_selected_agent_plugins
scenario_agent_targeting_and_explicit_missing_tool
scenario_opt_outs_skip_requested_components
scenario_dry_run_makes_no_changes
scenario_explicit_index_initializes_then_syncs_path_with_spaces
scenario_help_is_available
scenario_codegraph_instruction_side_effects_are_reversible
scenario_marketplace_and_plugin_failures_are_not_masked
scenario_failed_claude_install_is_counted_once
scenario_claude_installs_the_whole_set_and_updates_old_installs
scenario_codex_verification_does_not_hang
scenario_codex_legacy_marketplace_source_is_rewritten
scenario_codex_source_rewrite_is_parse_validated
scenario_codex_source_rewrite_keeps_a_symlinked_config
scenario_codex_other_legacy_source_forms_are_left_as_is
scenario_codex_resource_drift_fails_with_a_readable_label
scenario_stalled_calls_are_killed_even_when_they_ignore_terminate
scenario_stalled_claude_and_retire_lists_fail_fast
scenario_claude_prefers_the_plugin_manifest_version
scenario_every_stale_claude_plugin_is_reported_once

printf '\nAll installer tests passed\n'
