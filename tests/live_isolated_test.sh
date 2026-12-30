#!/usr/bin/env bash
# Real-CLI check of the single-marketplace install under a scratch HOME. It needs the network and
# the real claude and codex CLIs, so it only runs when AGENTIC_LIVE_ISOLATED=1 and is not part of
# scripts/check.sh. The mocked tests in install_test.sh are the deterministic coverage.
set -euo pipefail

if [[ ${AGENTIC_LIVE_ISOLATED:-} != 1 ]]; then
  printf 'SKIP: set AGENTIC_LIVE_ISOLATED=1 to run the real-CLI isolated-HOME test\n'
  exit 0
fi

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REAL_HOME=$HOME
SCRATCH=$(mktemp -d "${TMPDIR:-/tmp}/agentic-live-isolated.XXXXXX")
STAMP="$SCRATCH/stamp"
trap 'rm -rf -- "$SCRATCH"' EXIT

fail() {
  printf 'FAIL: %s\n' "$1" >&2
  exit 1
}

[[ -d $SCRATCH && $SCRATCH != "$REAL_HOME"* ]] || fail 'scratch directory is not outside the real home'
mkdir -p "$SCRATCH/home"
: >"$STAMP" || fail 'could not create the pre-run stamp'

isolated() {
  # The inner shell expands its own variables.
  # shellcheck disable=SC2016
  env -i HOME="$SCRATCH/home" PATH="$PATH" sh -c 'printf "HOME=%s\n" "$HOME" >&2; [ "$HOME" = "$1" ] || exit 99; shift; exec "$@"' sh "$SCRATCH/home" "$@"
}

PLUGINS=development-loop,roadmap,nonfiction-superpowers,skill-craft,interface-craft,claude-md-management,claude-security,code-review,code-simplifier,mcp-server-dev,pyright-lsp,typescript-lsp
run_installer() {
  isolated bash "$ROOT/install.sh" --skip-codegraph --skip-instructions --plugins "$PLUGINS"
}

run_installer >"$SCRATCH/first.out" 2>&1 || { cat "$SCRATCH/first.out" >&2; fail 'first install failed'; }
isolated claude plugin list --json 2>/dev/null >"$SCRATCH/claude.first.json"
isolated codex plugin list --json 2>/dev/null >"$SCRATCH/codex.first.json"

run_installer >"$SCRATCH/second.out" 2>&1 || { cat "$SCRATCH/second.out" >&2; fail 'second install failed'; }
isolated claude plugin list --json 2>/dev/null >"$SCRATCH/claude.second.json"
isolated codex plugin list --json 2>/dev/null >"$SCRATCH/codex.second.json"

node - "$SCRATCH" "$PLUGINS" <<'JS'
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync } = require('node:child_process');
const [scratch, roots] = process.argv.slice(2);
const read = (name) => JSON.parse(fs.readFileSync(path.join(scratch, name), 'utf8'));
const fail = (message) => { console.error(`FAIL: ${message}`); process.exit(1); };
const marketplaces = read('claude.first.json');
const home = path.join(scratch, 'home');
const settings = JSON.parse(fs.readFileSync(path.join(home, '.claude', 'settings.json'), 'utf8'));
if (settings.extraKnownMarketplaces?.['doyled-it-skills']?.autoUpdate !== true) fail('autoUpdate is not true after the second run');
const root = path.join(home, '.claude', 'plugins', 'marketplaces', 'doyled-it-skills');
const expected = execFileSync('node', [path.join(root, 'scripts', 'plugin-set.cjs'), ...roots.split(',')], { encoding: 'utf8' })
  .split('\n').filter(Boolean);
const claude = new Set(read('claude.second.json').filter((p) => p.enabled !== false).map((p) => p.id));
for (const id of expected) if (!claude.has(id)) fail(`Claude Code is missing ${id}`);
const codex = new Set(read('codex.second.json').installed.filter((p) => p.installed).map((p) => p.pluginId));
for (const id of expected.filter((i) => !i.startsWith('claude-security@'))) if (!codex.has(id)) fail(`Codex is missing ${id}`);
for (const [label, ids] of [['Claude Code', [...claude]], ['Codex', [...codex]]]) {
  const names = ids.filter((id) => !id.endsWith('@builtin')).map((id) => id.split('@')[0]);
  const duplicates = names.filter((n, i) => names.indexOf(n) !== i);
  if (duplicates.length) fail(`${label} has a plugin installed twice: ${duplicates.join(', ')}`);
  if (ids.some((id) => !id.endsWith('@doyled-it-skills') && !id.endsWith('@builtin') && !id.includes('@openai'))) {
    fail(`${label} has a plugin from another marketplace`);
  }
}
const first = JSON.stringify(read('claude.first.json').map((p) => p.id).sort());
const second = JSON.stringify(read('claude.second.json').map((p) => p.id).sort());
if (first !== second) fail('the second run changed the Claude Code plugin set');
if (JSON.stringify(read('codex.first.json')) !== JSON.stringify(read('codex.second.json'))) fail('the second run changed the Codex plugin set');
console.log(`PASS: ${expected.length} plugins installed once, autoUpdate on, second run changed nothing`);
JS

# Other sessions write elsewhere under the real home all the time, so check only the files this
# installer or the plugin managers would touch.
changed=''
for path in "$REAL_HOME/.claude/settings.json" "$REAL_HOME/.claude/plugins/installed_plugins.json" \
  "$REAL_HOME/.claude/plugins/known_marketplaces.json" "$REAL_HOME/.codex/config.toml" \
  "$REAL_HOME/.codex/AGENTS.md" "$REAL_HOME/.claude/CLAUDE.md"; do
  if [[ -e $path && $path -nt $STAMP ]]; then changed="$changed$path"$'\n'; fi
done
if [[ -d $REAL_HOME/.agents/skills ]]; then
  changed="$changed$(find "$REAL_HOME/.agents/skills" "$REAL_HOME/.config/agentic-dev-setup" -newer "$STAMP" 2>/dev/null || true)"
fi
[[ -z $changed ]] || { printf '%s\n' "$changed" >&2; fail 'files under the real home changed during the run'; }
printf 'PASS: no installer-managed file under the real home changed\n'
