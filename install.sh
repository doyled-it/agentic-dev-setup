#!/usr/bin/env bash

set -euo pipefail
umask 077

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=dependencies.env
source "$ROOT/dependencies.env"

BEGIN_MARKER='<!-- BEGIN agentic-dev-setup -->'
END_MARKER='<!-- END agentic-dev-setup -->'
CONFIG_ROOT="$HOME/.config/agentic-dev-setup"
BACKUP_ROOT="$CONFIG_ROOT/backups"
CANONICAL_FILE="$CONFIG_ROOT/AGENTS.md"
CLAUDE_FILE="$HOME/.claude/CLAUDE.md"
CODEX_FILE="$HOME/.codex/AGENTS.md"
WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/agentic-dev-setup.XXXXXX")
INSTRUCTIONS_CHANGED=false
INSTALL_CLAUDE=true
INSTALL_CODEX=true
CLAUDE_EXPLICIT=false
CODEX_EXPLICIT=false
FULL_INSTALL=false
SKIP_CODEGRAPH=false
SKIP_INSTRUCTIONS=false
ENABLE_MULTI_AGENT=true
DRY_RUN=false
BUDGET=false
NO_BUDGET=false
BUDGET_FROM_MARKER=false
BUDGET_MARKER="$CONFIG_ROOT/budget-enabled"
BUDGET_DIR="$HOME/.claude/orchestrator-handoff"
SHIM_FILE="$CONFIG_ROOT/bin/orchestrator-handoff"
SET_FAILURES=0
SET_FAILED_IDS=''
PLUGINS_OPTION=''
PLUGIN_ROOTS=()
INDEX_PATHS=('')
INDEX_COUNT=0
PENDING_TRANSACTION=''
INSTRUCTION_SNAPSHOT_READY=false

restore_instruction_snapshot() {
  local key
  local target
  [[ $INSTRUCTION_SNAPSHOT_READY == true ]] || return 0
  for key in claude codex; do
    [[ -f $WORK_DIR/$key.original-state ]] || continue
    if [[ $key == claude ]]; then target=$CLAUDE_FILE; else target=$CODEX_FILE; fi
    [[ ! -L $target ]] || die "instruction target became a symlink: $target"
    if [[ $(cat "$WORK_DIR/$key.original-state") == present ]]; then
      mkdir -p -- "$(dirname "$target")"
      cp -p -- "$WORK_DIR/$key.original" "$target"
    else
      [[ ! -e $target || -f $target ]] || die "instruction target must be a regular file: $target"
      rm -f -- "$target"
    fi
  done
  INSTRUCTION_SNAPSHOT_READY=false
}

cleanup() {
  restore_instruction_snapshot
  rm -rf -- "$WORK_DIR"
  if [[ -n $PENDING_TRANSACTION ]]; then
    rm -rf -- "$PENDING_TRANSACTION"
  fi
}
trap cleanup EXIT

say() {
  printf '==> %s\n' "$*"
}

warn() {
  printf 'warning: %s\n' "$*" >&2
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Usage: ./install.sh [OPTIONS]

Install the shared agent instructions, core workflow plugins, and CodeGraph.

Options:
  --full               Also install the full doyled-it plugin set and the runtimes
  --plugins LIST       Comma-separated doyled-it plugins to install instead of the default roots
  --claude-only        Configure Claude Code only
  --codex-only         Configure Codex only
  --skip-codegraph     Do not install or configure CodeGraph
  --skip-instructions  Do not update global instruction files
  --no-multi-agent     Do not enable Codex multi-agent support
  --budget             Opt in to token-budget guardrails: budget-guard plugin, Claude
                       settings, model-tier instructions, and the Orca context monitor
  --no-budget          Turn the budget opt-in off: drop the instruction section and the
                       marker, and leave the plugin, settings, shim and automation in place
  --dry-run            Report intended actions without making changes
  --index PATH         Initialize or sync a repository after setup; repeatable
  -h, --help           Show this help
EOF
}

parse_args() {
  local target_mode='both'

  while (($# > 0)); do
    case "$1" in
      --full)
        FULL_INSTALL=true
        ;;
      --claude-only)
        [[ $target_mode != codex ]] || die '--claude-only and --codex-only cannot be combined'
        target_mode=claude
        INSTALL_CLAUDE=true
        INSTALL_CODEX=false
        CLAUDE_EXPLICIT=true
        ;;
      --codex-only)
        [[ $target_mode != claude ]] || die '--claude-only and --codex-only cannot be combined'
        target_mode=codex
        INSTALL_CLAUDE=false
        INSTALL_CODEX=true
        CODEX_EXPLICIT=true
        ;;
      --plugins)
        shift
        (($# > 0)) || die '--plugins requires a comma-separated list'
        PLUGINS_OPTION=$1
        ;;
      --skip-codegraph)
        SKIP_CODEGRAPH=true
        ;;
      --skip-instructions)
        SKIP_INSTRUCTIONS=true
        ;;
      --no-multi-agent)
        ENABLE_MULTI_AGENT=false
        ;;
      --dry-run)
        DRY_RUN=true
        ;;
      --budget)
        BUDGET=true
        ;;
      --no-budget)
        NO_BUDGET=true
        ;;
      --index)
        shift
        (($# > 0)) || die '--index requires a path'
        INDEX_PATHS[INDEX_COUNT]=$1
        INDEX_COUNT=$((INDEX_COUNT + 1))
        ;;
      -h|--help)
        usage
        exit 0
        ;;
      *)
        die "unknown option: $1"
        ;;
    esac
    shift
  done

  if [[ $BUDGET == true && $NO_BUDGET == true ]]; then
    die '--budget and --no-budget cannot be combined'
  fi
  if [[ $BUDGET == false && $NO_BUDGET == false && -f $BUDGET_MARKER ]]; then
    BUDGET=true
    BUDGET_FROM_MARKER=true
  fi
  if [[ $SKIP_CODEGRAPH == true && $INDEX_COUNT -gt 0 ]]; then
    die '--skip-codegraph cannot be combined with --index'
  fi
  if [[ -n $PLUGINS_OPTION ]]; then
    IFS=',' read -r -a PLUGIN_ROOTS <<<"${PLUGINS_OPTION// /}"
  elif [[ $FULL_INSTALL == true ]]; then
    # shellcheck disable=SC2206
    PLUGIN_ROOTS=($CORE_PLUGINS $FULL_PLUGINS)
  else
    # shellcheck disable=SC2206
    PLUGIN_ROOTS=($CORE_PLUGINS)
  fi
}

validate_explicit_targets() {
  if [[ $CLAUDE_EXPLICIT == true ]] && ! command -v claude >/dev/null 2>&1; then
    die 'Claude Code CLI is required by --claude-only'
  fi
  if [[ $CODEX_EXPLICIT == true ]] && ! command -v codex >/dev/null 2>&1; then
    die 'Codex CLI is required by --codex-only'
  fi
}

describe_dry_run() {
  local index_number
  local index_path
  local targets='Claude Code and Codex'
  if [[ $INSTALL_CODEX == false ]]; then
    targets='Claude Code'
  elif [[ $INSTALL_CLAUDE == false ]]; then
    targets='Codex'
  fi

  say "Would add only the $WORKFLOW_MARKETPLACE_NAME marketplace for $targets"
  if [[ -n $PLUGINS_OPTION ]]; then
    say "Would install the selected plugins (${PLUGIN_ROOTS[*]}) and their dependencies for $targets"
  else
    say "Would install core plugins ($CORE_PLUGINS) for $targets"
    if [[ $FULL_INSTALL == true ]]; then
      say "Would install the full doyled-it plugin set (also $FULL_PLUGINS) and their dependencies for $targets"
    fi
  fi
  if [[ $INSTALL_CLAUDE == true ]]; then
    say 'Would turn on automatic marketplace updates for Claude Code'
  fi
  if [[ $FULL_INSTALL == true ]]; then
    say 'Would remove retired Context7 and thin Playwright plugins for selected agents'
    say 'Would download language servers, Playwright MCP, Chromium, and missing Python/GitHub CLI helpers'
    say 'Would verify LSP handshakes and browser navigation; Claude Security is Claude-only'
  fi
  if [[ $SKIP_CODEGRAPH == false ]]; then
    say 'Would install and configure CodeGraph'
  fi
  if [[ $SKIP_INSTRUCTIONS == false ]]; then
    say "Would update managed global instructions for $targets"
  fi
  if [[ $INSTALL_CODEX == true && $ENABLE_MULTI_AGENT == true ]]; then
    say 'Would enable Codex multi-agent support'
  fi
  if [[ $NO_BUDGET == true ]]; then
    say 'Would drop the Model tiers and budget section from the managed instructions'
    if [[ -f $BUDGET_MARKER ]]; then
      say 'Would remove the budget-enabled marker'
    fi
    say 'Would leave the budget plugin, settings, shim and Orca automation in place (docs/removal.md)'
  fi
  if [[ $BUDGET == true ]]; then
    if [[ $BUDGET_FROM_MARKER == true ]]; then
      say 'Budget stays on from an earlier --budget run (use --no-budget to turn it off)'
    fi
    if [[ $INSTALL_CLAUDE == true ]]; then
      say "Would add $BUDGET_PLUGIN to the Claude Code plugins"
      say 'Would merge budget settings into ~/.claude/settings.json (subagent model, compaction window, orchestrator effort) after a backup'
      say "Would write the orchestrator-handoff shim at $SHIM_FILE"
      say "Would register $BUDGET_DIR in Orca and create or update the $BUDGET_MONITOR_NAME automation when Orca is running"
    fi
    if [[ $SKIP_INSTRUCTIONS == false ]]; then
      say "Would add the Model tiers and budget section to the managed instructions for $targets"
    fi
  fi
  for ((index_number = 0; index_number < INDEX_COUNT; index_number++)); do
    index_path=${INDEX_PATHS[$index_number]}
    say "Would initialize or sync the CodeGraph index at $index_path"
  done
}

managed_block_count() {
  local file=$1
  local begin_marker=${2:-$BEGIN_MARKER}
  local end_marker=${3:-$END_MARKER}
  local count_output

  if [[ ! -e $file ]]; then
    printf '0\n'
    return
  fi
  [[ -f $file && ! -L $file ]] || die "$file must be a regular file"
  if ! count_output=$(awk -v begin="$begin_marker" -v end="$end_marker" '
    BEGIN { state=0; count=0; invalid=0 }
    $0 == begin {
      if (state != 0 || count != 0) invalid=1
      state=1
      count++
      next
    }
    $0 == end {
      if (state != 1) invalid=1
      state=2
      next
    }
    END {
      if (state == 1 || invalid) exit 2
      print count
    }
  ' "$file"); then
    return 1
  fi
  printf '%s\n' "$count_output"
}

snapshot_instructions() {
  local key
  local target
  for key in claude codex; do
    if [[ $key == claude ]]; then
      [[ $INSTALL_CLAUDE == true ]] || continue
      target=$CLAUDE_FILE
    else
      [[ $INSTALL_CODEX == true ]] || continue
      target=$CODEX_FILE
    fi
    if [[ -e $target || -L $target ]]; then
      [[ -f $target && ! -L $target ]] || die "$target must be a regular file"
      cp -p -- "$target" "$WORK_DIR/$key.original"
      printf 'present\n' >"$WORK_DIR/$key.original-state"
    else
      printf 'absent\n' >"$WORK_DIR/$key.original-state"
    fi
  done
  INSTRUCTION_SNAPSHOT_READY=true
}

without_codegraph_guidance() {
  local target=$1
  local output=$2
  local count
  if ! count=$(managed_block_count "$target" '<!-- CODEGRAPH_START -->' '<!-- CODEGRAPH_END -->'); then
    die "$target contains malformed CodeGraph instruction markers"
  fi
  if [[ ! -e $target ]]; then
    : >"$output"
  elif [[ $count == 0 ]]; then
    cp -- "$target" "$output"
  else
    awk '
      $0 == "<!-- CODEGRAPH_START -->" { skipping=1; next }
      $0 == "<!-- CODEGRAPH_END -->" { skipping=0; next }
      !skipping { print }
    ' "$target" >"$output"
  fi
}

render_managed_file() {
  local target=$1
  local block_file=$2
  local output=$3
  local block_count

  if ! block_count=$(managed_block_count "$target"); then
    die "$target contains malformed or duplicate agentic-dev-setup markers"
  fi

  if [[ $block_count == 0 ]]; then
    if [[ -f $target ]]; then
      cat -- "$target" >"$output"
      if [[ -s $target ]]; then
        printf '\n' >>"$output"
      fi
    else
      : >"$output"
    fi
    cat -- "$block_file" >>"$output"
    return
  fi

  awk -v begin="$BEGIN_MARKER" -v end="$END_MARKER" -v block="$block_file" '
    function emit_block(   line) {
      while ((getline line < block) > 0) print line
      close(block)
    }
    $0 == begin { emit_block(); skipping=1; next }
    $0 == end { skipping=0; next }
    !skipping { print }
  ' "$target" >"$output"
}

files_differ() {
  local source=$1
  local target=$2
  [[ ! -f $target ]] || ! cmp -s -- "$source" "$target"
}

prepare_instructions() {
  local claude_block="$WORK_DIR/claude.block"
  local codex_block="$WORK_DIR/codex.block"
  local claude_import_path
  claude_import_path=${CANONICAL_FILE// /\\ }

  {
    printf '%s\n' "$BEGIN_MARKER"
    printf '@%s\n' "$claude_import_path"
    printf '%s\n' "$END_MARKER"
  } >"$claude_block"

  cat -- "$ROOT/AGENTS.md" >"$WORK_DIR/instructions.source"
  if [[ $BUDGET == true ]]; then
    printf '\n' >>"$WORK_DIR/instructions.source"
    cat -- "$ROOT/templates/model-tiers.md" >>"$WORK_DIR/instructions.source"
  fi

  {
    printf '%s\n' "$BEGIN_MARKER"
    cat -- "$WORK_DIR/instructions.source"
    printf '%s\n' "$END_MARKER"
  } >"$codex_block"

  cp -- "$WORK_DIR/instructions.source" "$WORK_DIR/canonical.desired"
  if [[ $INSTALL_CLAUDE == true ]]; then
    without_codegraph_guidance "$CLAUDE_FILE" "$WORK_DIR/claude.base"
    render_managed_file "$WORK_DIR/claude.base" "$claude_block" "$WORK_DIR/claude.desired"
  fi
  if [[ $INSTALL_CODEX == true ]]; then
    without_codegraph_guidance "$CODEX_FILE" "$WORK_DIR/codex.base"
    render_managed_file "$WORK_DIR/codex.base" "$codex_block" "$WORK_DIR/codex.desired"
  fi

  if files_differ "$WORK_DIR/canonical.desired" "$CANONICAL_FILE"; then
    INSTRUCTIONS_CHANGED=true
  fi
  if [[ $INSTALL_CLAUDE == true ]] && files_differ "$WORK_DIR/claude.desired" "$CLAUDE_FILE"; then
    INSTRUCTIONS_CHANGED=true
  fi
  if [[ $INSTALL_CODEX == true ]] && files_differ "$WORK_DIR/codex.desired" "$CODEX_FILE"; then
    INSTRUCTIONS_CHANGED=true
  fi
}

backup_target() {
  local transaction=$1
  local key=$2
  local target=$3
  local backup_name=$4

  if [[ -e $target || -L $target ]]; then
    [[ -f $target && ! -L $target ]] || die "$target must be a regular file"
    cp -p -- "$target" "$transaction/$backup_name"
    chmod 0600 "$transaction/$backup_name"
    printf '%s|present|%s|%s\n' "$key" "$target" "$backup_name" >>"$transaction/manifest"
  else
    printf '%s|absent|%s|%s\n' "$key" "$target" "$backup_name" >>"$transaction/manifest"
  fi
}

apply_instructions() {
  local transaction
  local transaction_pending
  local stamp

  if [[ $INSTRUCTIONS_CHANGED != true ]]; then
    say 'Global instructions already current'
    return
  fi

  stamp=$(date -u '+%Y%m%dT%H%M%SZ')
  transaction="$BACKUP_ROOT/$stamp-$$"
  transaction_pending="$BACKUP_ROOT/.pending-$stamp-$$"
  if [[ -e $BACKUP_ROOT || -L $BACKUP_ROOT ]]; then
    [[ -d $BACKUP_ROOT && ! -L $BACKUP_ROOT ]] || die "$BACKUP_ROOT must be a directory, not a symlink"
  fi
  mkdir -p -- "$BACKUP_ROOT"
  chmod 0700 "$BACKUP_ROOT"
  mkdir -m 0700 -- "$transaction_pending"
  PENDING_TRANSACTION=$transaction_pending
  : >"$transaction_pending/manifest"
  chmod 0600 "$transaction_pending/manifest"
  backup_target "$transaction_pending" canonical "$CANONICAL_FILE" canonical.AGENTS.md
  if [[ $INSTALL_CLAUDE == true ]]; then
    backup_target "$transaction_pending" claude "$CLAUDE_FILE" claude.CLAUDE.md
  fi
  if [[ $INSTALL_CODEX == true ]]; then
    backup_target "$transaction_pending" codex "$CODEX_FILE" codex.AGENTS.md
  fi
  : >"$transaction_pending/COMPLETE"
  chmod 0600 "$transaction_pending/COMPLETE"
  mv -- "$transaction_pending" "$transaction"
  PENDING_TRANSACTION=''

  mkdir -p -- "$(dirname "$CANONICAL_FILE")"
  cp -- "$WORK_DIR/canonical.desired" "$CANONICAL_FILE"
  chmod 0600 "$CANONICAL_FILE"
  if [[ $INSTALL_CLAUDE == true ]]; then
    mkdir -p -- "$(dirname "$CLAUDE_FILE")"
    cp -- "$WORK_DIR/claude.desired" "$CLAUDE_FILE"
    chmod 0600 "$CLAUDE_FILE"
  fi
  if [[ $INSTALL_CODEX == true ]]; then
    mkdir -p -- "$(dirname "$CODEX_FILE")"
    cp -- "$WORK_DIR/codex.desired" "$CODEX_FILE"
    chmod 0600 "$CODEX_FILE"
  fi
  say "Updated global instructions (backup: $transaction)"
}

marketplace_status() {
  local file=$1
  local name=$2
  local source=$3
  tr '{' '\n' <"$file" | awk -v wanted_name="$name" -v wanted_source="$source" '
    BEGIN {
      in_target=0
      found=0
      matched=0
      source_url="https://github.com/" wanted_source ".git"
    }
    {
      if (index($0, "\"name\"") > 0) {
        if (index($0, "\"" wanted_name "\"") > 0) {
          in_target=1
          found=1
        } else if (in_target) {
          in_target=0
        }
      }
      if (in_target && (index($0, "\"" wanted_source "\"") > 0 || index($0, "\"" source_url "\"") > 0)) {
        matched=1
      }
    }
    END {
      if (!found) print "missing"
      else if (matched) print "match"
      else print "mismatch"
    }
  '
}

source_status() {
  local file=$1
  local name=$2
  local source=$3
  local status
  local alias
  status=$(marketplace_status "$file" "$name" "$source")
  if [[ $status == mismatch ]]; then
    for alias in $WORKFLOW_MARKETPLACE_ALIASES; do
      if [[ $(marketplace_status "$file" "$name" "$alias") == match ]]; then
        status=match
      fi
    done
  fi
  printf '%s\n' "$status"
}

claude_marketplace() {
  local source=$1
  local name=$2
  local list_file="$WORK_DIR/claude-marketplaces.json"
  local status

  claude plugin marketplace list --json >"$list_file"
  status=$(source_status "$list_file" "$name" "$source")
  case "$status" in
    missing)
      claude plugin marketplace add "$source" >/dev/null || die "could not add the $name marketplace to Claude Code"
      ;;
    match)
      claude plugin marketplace update "$name" >/dev/null || die "could not update the $name marketplace in Claude Code"
      ;;
    mismatch)
      warn "Claude marketplace $name does not match expected source $source"
      return 1
      ;;
  esac
}

codex_marketplace() {
  local source=$1
  local name=$2
  local list_file="$WORK_DIR/codex-marketplaces.json"
  local status

  codex plugin marketplace list --json >"$list_file"
  status=$(source_status "$list_file" "$name" "$source")
  case "$status" in
    missing)
      codex plugin marketplace add "$source" --ref main >/dev/null || die "could not add the $name marketplace to Codex"
      ;;
    match)
      codex plugin marketplace upgrade "$name" >/dev/null || die "could not upgrade the $name marketplace in Codex"
      ;;
    mismatch)
      warn "Codex marketplace $name does not match expected source $source"
      return 1
      ;;
  esac
}

# Print the marketplace's checkout directory as the runtime reports it.
marketplace_root() {
  local host=$1
  local list_file="$WORK_DIR/$host-marketplace-root.json"
  "$host" plugin marketplace list --json >"$list_file"
  node - "$list_file" "$host" "$WORKFLOW_MARKETPLACE_NAME" <<'JS'
const fs = require('node:fs');
const [file, host, name] = process.argv.slice(2);
const data = JSON.parse(fs.readFileSync(file, 'utf8'));
const items = host === 'claude' ? data : data.marketplaces;
const entry = (items ?? []).find((item) => item.name === name);
const root = entry && (host === 'claude' ? entry.installLocation : entry.root);
if (root) console.log(root);
JS
}

# Write the plugin ids to install for the chosen roots (dependencies first) to a file.
# Returns 2 when the marketplace has no plugin-set.cjs.
resolve_plugin_set() {
  local host=$1
  local output=$2
  shift 2
  local root
  local script
  local errors="$WORK_DIR/$host-plugin-set.err"
  root=$(marketplace_root "$host")
  [[ -n $root ]] || die "could not find the $WORKFLOW_MARKETPLACE_NAME marketplace root reported by $host"
  script="$root/scripts/plugin-set.cjs"
  if [[ ! -f $script ]]; then
    warn "plugin-set.cjs is missing from the $host marketplace at $root"
    return 2
  fi
  if ! node "$script" "$@" >"$output" 2>"$errors"; then
    die "$(cat "$errors")"
  fi
}

record_set_failure() {
  SET_FAILURES=$((SET_FAILURES + 1))
  SET_FAILED_IDS="$SET_FAILED_IDS $1"
}

verify_claude_set() {
  local expected=$1
  local inventory="$WORK_DIR/claude-installed.json"
  local missing
  if ! claude plugin list --json >"$inventory"; then
    warn 'could not read the Claude Code plugin list to verify the install'
    return 0
  fi
  if ! missing=$(node - "$inventory" "$expected" <<'JS'
const fs = require('node:fs');
const [file, expected] = process.argv.slice(2);
const installed = JSON.parse(fs.readFileSync(file, 'utf8'));
if (!Array.isArray(installed)) throw new Error('unexpected plugin list shape');
const have = new Set(installed.filter((item) => item.enabled !== false).map((item) => item.id));
const want = fs.readFileSync(expected, 'utf8').split('\n').filter(Boolean);
console.log(want.filter((id) => !have.has(id)).join(' '));
JS
  ); then
    warn 'could not read the Claude Code plugin list to verify the install'
    return 0
  fi
  if [[ -n $missing ]]; then
    warn "Claude Code is missing or has disabled: $missing"
    SET_FAILURES=$((SET_FAILURES + 1))
    SET_FAILED_IDS="$SET_FAILED_IDS $missing"
  fi
}

# Claude Code drops autoUpdate whenever it re-adds a marketplace, so this runs after every add or update.
enable_claude_autoupdate() {
  local file="$HOME/.claude/settings.json"
  local stamp
  local backup_dir
  local outcome
  stamp=$(date -u '+%Y%m%dT%H%M%SZ')
  backup_dir="$CONFIG_ROOT/settings-backups/$stamp-$$"
  if ! outcome=$(node - "$file" "$WORKFLOW_MARKETPLACE_NAME" "$backup_dir" "$WORKFLOW_MARKETPLACE" <<'JS'
const fs = require('node:fs');
const path = require('node:path');
const [file, name, backupDir, repo] = process.argv.slice(2);
const fail = (message) => { process.stderr.write(`${message}\n`); process.exit(1); };
let target = file;
try {
  target = fs.realpathSync(file);
} catch {
  let link = null;
  try { link = fs.lstatSync(file); } catch { /* absent: created below */ }
  if (link?.isSymbolicLink()) fail(`${file} is a dangling symlink; fix or remove it and rerun`);
}
let stat = null;
try { stat = fs.statSync(target); } catch { /* absent: created below */ }
if (stat && !stat.isFile()) fail(`${file} must resolve to a regular file`);
let settings = {};
if (stat) {
  try { settings = JSON.parse(fs.readFileSync(target, 'utf8')); } catch { fail(`${file} is not valid JSON; fix it and rerun`); }
}
settings.extraKnownMarketplaces ??= {};
// Declared by "marketplace add"; recreated here when the marketplace came from another scope.
const entry = (settings.extraKnownMarketplaces[name] ??= { source: { source: 'github', repo } });
if (entry.autoUpdate === true) { console.log('current'); process.exit(0); }
if (stat) {
  fs.mkdirSync(backupDir, { recursive: true, mode: 0o700 });
  fs.copyFileSync(target, path.join(backupDir, 'settings.json'));
  fs.chmodSync(path.join(backupDir, 'settings.json'), 0o600);
} else {
  fs.mkdirSync(path.dirname(target), { recursive: true });
}
entry.autoUpdate = true;
const temp = `${target}.agentic-dev-setup.${process.pid}.tmp`;
try {
  fs.writeFileSync(temp, `${JSON.stringify(settings, null, 2)}\n`, { mode: stat ? stat.mode & 0o777 : 0o600 });
  fs.renameSync(temp, target);
} finally {
  fs.rmSync(temp, { force: true });
}
console.log('changed');
JS
  ); then
    die 'could not turn on automatic updates for the doyled-it marketplace'
  fi
  if [[ $outcome == changed ]]; then
    say "Turned on automatic marketplace updates (settings backup: $backup_dir)"
  fi
}

warn_old_marketplace_duplicates() {
  local host=$1
  local set_file=$2
  local inventory="$WORK_DIR/$host-duplicates.json"
  local found
  if ! "$host" plugin list --json >"$inventory"; then
    warn "could not read the $host plugin list to look for duplicate copies"
    return 0
  fi
  if ! found=$(node - "$inventory" "$host" "$set_file" "$LEGACY_MARKETPLACE_NAMES" <<'JS'
const fs = require('node:fs');
const [file, host, setFile, legacy] = process.argv.slice(2);
const data = JSON.parse(fs.readFileSync(file, 'utf8'));
const ids = host === 'claude' ? (Array.isArray(data) ? data : []).map((i) => i.id) :
  (data.installed ?? []).filter((i) => i.installed).map((i) => i.pluginId);
const names = new Set(fs.readFileSync(setFile, 'utf8').split('\n').filter(Boolean).map((id) => id.split('@')[0]));
const old = new Set(legacy.split(' '));
console.log(ids.filter((id) => { const [n, m] = id.split('@'); return names.has(n) && old.has(m); }).join(' '));
JS
  ); then
    warn "could not read the $host plugin list to look for duplicate copies"
    return 0
  fi
  if [[ -n $found ]]; then
    warn "$host also has copies of doyled-it plugins from other marketplaces, so they load twice: $found"
    warn 'Remove them as described in docs/removal.md; this installer never deletes them.'
  fi
}

install_claude_core() {
  local set_file="$WORK_DIR/claude-set.txt"
  local plugin
  local resolved=true
  local roots=("${PLUGIN_ROOTS[@]}")
  if ! command -v claude >/dev/null 2>&1; then
    warn 'Claude Code CLI not found; skipped Claude plugin installation'
    return
  fi

  if [[ $BUDGET == true ]]; then
    roots+=("$BUDGET_PLUGIN")
  fi
  say "Installing doyled-it plugins in Claude Code: ${roots[*]}"
  claude_marketplace "$WORKFLOW_MARKETPLACE" "$WORKFLOW_MARKETPLACE_NAME"
  resolve_plugin_set claude "$set_file" "${roots[@]}" || resolved=false
  for plugin in "${roots[@]}"; do
    if ! claude plugin install "$plugin@$WORKFLOW_MARKETPLACE_NAME" -y >/dev/null; then
      warn "could not install $plugin@$WORKFLOW_MARKETPLACE_NAME for Claude Code"
      record_set_failure "$plugin@$WORKFLOW_MARKETPLACE_NAME"
    fi
  done
  if [[ $resolved == true ]]; then
    verify_claude_set "$set_file"
    warn_old_marketplace_duplicates claude "$set_file"
  fi
  enable_claude_autoupdate
  if [[ $BUDGET == true ]]; then
    apply_budget_settings
    write_budget_shim
    setup_budget_monitor
  fi
}

# Merge the budget keys into Claude's settings.json. Never touches "model".
apply_budget_settings() {
  local file="$HOME/.claude/settings.json"
  local stamp
  local backup_dir
  local outcome
  stamp=$(date -u '+%Y%m%dT%H%M%SZ')
  backup_dir="$CONFIG_ROOT/settings-backups/$stamp-$$-budget"
  if ! outcome=$(node - "$file" "$backup_dir" "$BUDGET_SUBAGENT_MODEL" "$BUDGET_COMPACT_MODEL" "$BUDGET_COMPACT_WINDOW" "$BUDGET_ORCHESTRATOR_MODEL" "$BUDGET_ORCHESTRATOR_EFFORT" <<'JS'
const fs = require('node:fs');
const path = require('node:path');
const [file, backupDir, subagent, compactModel, window, orchestrator, effort] = process.argv.slice(2);
const fail = (message) => { process.stderr.write(`${message}\n`); process.exit(1); };
let target = file;
try {
  target = fs.realpathSync(file);
} catch {
  let link = null;
  try { link = fs.lstatSync(file); } catch { /* absent: created below */ }
  if (link?.isSymbolicLink()) fail(`${file} is a dangling symlink; fix or remove it and rerun`);
}
let stat = null;
try { stat = fs.statSync(target); } catch { /* absent: created below */ }
if (stat && !stat.isFile()) fail(`${file} must resolve to a regular file`);
let settings = {};
if (stat) {
  try { settings = JSON.parse(fs.readFileSync(target, 'utf8')); } catch { fail(`${file} is not valid JSON; fix it and rerun`); }
}
const isObject = (value) => value !== null && typeof value === 'object' && !Array.isArray(value);
const slot = (parent, key) => {
  if (parent[key] === undefined) parent[key] = {};
  if (!isObject(parent[key])) fail(`${file}: ${key} is not an object; fix it and rerun`);
  return parent[key];
};
const before = JSON.stringify(settings);
slot(settings, 'env').CLAUDE_CODE_SUBAGENT_MODEL = subagent;
const models = slot(settings, 'modelSettings');
slot(models, compactModel).autoCompactWindow = Number(window);
slot(models, orchestrator).effortLevel = effort;
if (JSON.stringify(settings) === before) { console.log('current'); process.exit(0); }
if (stat) {
  fs.mkdirSync(backupDir, { recursive: true, mode: 0o700 });
  fs.copyFileSync(target, path.join(backupDir, 'settings.json'));
  fs.chmodSync(path.join(backupDir, 'settings.json'), 0o600);
} else {
  fs.mkdirSync(path.dirname(target), { recursive: true });
}
const temp = `${target}.agentic-dev-setup.${process.pid}.tmp`;
try {
  fs.writeFileSync(temp, `${JSON.stringify(settings, null, 2)}\n`, { mode: stat ? stat.mode & 0o777 : 0o600 });
  fs.renameSync(temp, target);
} finally {
  fs.rmSync(temp, { force: true });
}
console.log('changed');
JS
  ); then
    die 'could not merge the budget settings into Claude Code settings.json'
  fi
  if [[ $outcome == changed ]]; then
    say "Merged budget settings into Claude Code (settings backup: $backup_dir)"
  else
    say 'Budget settings already current'
  fi
}

# POSIX sh shim that runs the newest installed budget-guard orchestrator-handoff.
write_budget_shim() {
  local desired="$WORK_DIR/orchestrator-handoff.shim"
  cat >"$desired" <<SHIM
#!/bin/sh
# Managed by agentic-dev-setup (--budget). Runs the newest installed budget-guard orchestrator_handoff.py.
base="\${HOME}/.claude/plugins/cache/$WORKFLOW_MARKETPLACE_NAME/$BUDGET_PLUGIN"
newest=\$(
  for dir in "\$base"/*; do
    [ -f "\$dir/skills/orca-housekeeping/scripts/orchestrator_handoff.py" ] && printf '%s\\n' "\${dir##*/}"
  done | sort -t. -k1,1n -k2,2n -k3,3n | tail -n 1
)
if [ -z "\$newest" ]; then
  printf 'orchestrator-handoff: $BUDGET_PLUGIN is not installed under %s; run agentic-dev-setup install.sh --budget\\n' "\$base" >&2
  exit 1
fi
exec python3 "\$base/\$newest/skills/orca-housekeeping/scripts/orchestrator_handoff.py" "\$@"
SHIM
  if [[ -f $SHIM_FILE && -x $SHIM_FILE ]] && cmp -s -- "$desired" "$SHIM_FILE"; then
    say 'orchestrator-handoff shim already current'
    return
  fi
  mkdir -p -- "$(dirname "$SHIM_FILE")"
  cp -- "$desired" "$SHIM_FILE"
  chmod 0755 "$SHIM_FILE"
  say "Wrote the orchestrator-handoff shim: $SHIM_FILE"
}

# Print "yes" when the Orca JSON on stdin lists a repo at one of the given paths.
orca_has_repo() {
  node -e '
const data = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
const paths = new Set(process.argv.slice(1));
console.log((data.result?.repos ?? []).some((repo) => paths.has(repo.path)) ? "yes" : "no");
' "$@"
}

# Print the id of the automation with this name, or nothing.
orca_automation_id() {
  node -e '
const data = JSON.parse(require("node:fs").readFileSync(0, "utf8"));
const found = (data.result?.automations ?? []).find((item) => item.name === process.argv[1]);
if (found) console.log(found.id);
' "$1"
}

setup_budget_monitor() {
  local status_file="$WORK_DIR/orca-status.json"
  local list_file="$WORK_DIR/orca-list.json"
  local physical
  local precheck
  local prompt
  local automation_id
  local manual="register $BUDGET_DIR with 'orca repo add --path $BUDGET_DIR --kind folder' and add the $BUDGET_MONITOR_NAME automation (see README)"
  if ! command -v orca >/dev/null 2>&1; then
    warn "orca CLI not found; skipped the $BUDGET_MONITOR_NAME. To set it up, $manual."
    return
  fi
  if ! orca status --json >"$status_file" 2>/dev/null || ! node -e '
const data = JSON.parse(require("node:fs").readFileSync(process.argv[1], "utf8"));
process.exit(data.result?.app?.running === true ? 0 : 1);
' "$status_file" 2>/dev/null; then
    warn "Orca is not running; skipped the $BUDGET_MONITOR_NAME. Start Orca and rerun with --budget, or $manual."
    return
  fi
  mkdir -p -- "$BUDGET_DIR"
  physical=$(cd "$BUDGET_DIR" && pwd -P)
  if ! orca repo list --json >"$list_file" 2>/dev/null; then
    warn "could not list Orca repos; skipped the $BUDGET_MONITOR_NAME. To set it up, $manual."
    return
  fi
  if [[ $(orca_has_repo "$BUDGET_DIR" "$physical" <"$list_file") == no ]]; then
    if ! orca repo add --path "$BUDGET_DIR" --kind folder --json >/dev/null; then
      warn "could not register $BUDGET_DIR in Orca; skipped the $BUDGET_MONITOR_NAME. To set it up, $manual."
      return
    fi
    say "Registered $BUDGET_DIR in Orca"
  fi
  printf -v precheck '%q precheck' "$SHIM_FILE"
  # shellcheck disable=SC2016  # the backticks are literal prompt text
  printf -v prompt 'Run `%q auto --detach` and report what it prints, then stop.' "$SHIM_FILE"
  if ! orca automations list --json >"$list_file" 2>/dev/null; then
    warn "could not list Orca automations; skipped the $BUDGET_MONITOR_NAME. To set it up, $manual."
    return
  fi
  automation_id=$(orca_automation_id "$BUDGET_MONITOR_NAME" <"$list_file")
  local args=(
    --prompt "$prompt"
    --trigger "$BUDGET_MONITOR_SCHEDULE"
    --provider claude
    "--extra-agent-args=--model $BUDGET_MONITOR_MODEL"
    --workspace "path:$BUDGET_DIR"
    --precheck "$precheck"
    --precheck-timeout "$BUDGET_MONITOR_PRECHECK_TIMEOUT"
    --json
  )
  if [[ -n $automation_id ]]; then
    if orca automations edit "$automation_id" "${args[@]}" >/dev/null; then
      say "Updated the $BUDGET_MONITOR_NAME automation in Orca"
    else
      warn "could not update the $BUDGET_MONITOR_NAME automation in Orca"
    fi
  elif orca automations create --name "$BUDGET_MONITOR_NAME" "${args[@]}" >/dev/null; then
    say "Created the $BUDGET_MONITOR_NAME automation in Orca"
  else
    warn "could not create the $BUDGET_MONITOR_NAME automation in Orca"
  fi
}

install_codex_core() {
  local set_file="$WORK_DIR/codex-set.txt"
  local id
  if ! command -v codex >/dev/null 2>&1; then
    warn 'Codex CLI not found; skipped Codex plugin installation'
    return
  fi

  say "Installing doyled-it plugins in Codex: ${PLUGIN_ROOTS[*]}"
  codex_marketplace "$WORKFLOW_MARKETPLACE" "$WORKFLOW_MARKETPLACE_NAME"
  resolve_plugin_set codex "$set_file" "${PLUGIN_ROOTS[@]}" || die 'cannot expand the plugin set for Codex without plugin-set.cjs'
  # Codex ignores plugin dependencies, so every id of the expanded set is added here.
  while IFS= read -r id; do
    [[ -n $id ]] || continue
    if [[ $id == claude-security@* ]]; then
      say 'Skipping Claude Security in Codex: it requires Claude Code Workflow support'
      continue
    fi
    if ! codex plugin add "$id" >/dev/null; then
      warn "could not install $id for Codex"
      record_set_failure "$id"
    fi
  done <"$set_file"
  warn_old_marketplace_duplicates codex "$set_file"
  if [[ $ENABLE_MULTI_AGENT == true ]]; then
    codex features enable multi_agent >/dev/null
  fi
}

retire_full_plugins() {
  local host=$1
  local inventory="$WORK_DIR/$host-plugins.json"
  local plugin
  local present
  local retired='context7 playwright'
  [[ $host != codex ]] || retired="$retired claude-security"
  "$host" plugin list --json >"$inventory"
  for plugin in $retired; do
    present=$(node - "$inventory" "$host" "$plugin@$RETIRED_MARKETPLACE_NAME" <<'JS'
const fs = require('node:fs');
const [file, host, id] = process.argv.slice(2);
const inventory = JSON.parse(fs.readFileSync(file, 'utf8'));
const present = host === 'claude' ? inventory.some(item => item.id === id) :
  inventory.installed.some(item => item.pluginId === id && item.installed);
console.log(present ? 'yes' : 'no');
JS
    )
    if [[ $present == yes ]]; then
      say "Removing retired $plugin plugin from $host"
      if [[ $host == claude ]]; then claude plugin uninstall "$plugin@$RETIRED_MARKETPLACE_NAME" >/dev/null
      else codex plugin remove "$plugin@$RETIRED_MARKETPLACE_NAME" >/dev/null; fi
    fi
  done
}

find_codegraph() {
  local found
  found=$(command -v codegraph 2>/dev/null || true)
  if [[ -n $found ]]; then
    printf '%s\n' "$found"
  elif [[ -x $HOME/.local/bin/codegraph ]]; then
    printf '%s\n' "$HOME/.local/bin/codegraph"
  fi
}

install_codegraph_binary() {
  command -v npm >/dev/null 2>&1 || die 'npm is required to install the pinned CodeGraph package'
  npm install -g "$CODEGRAPH_PACKAGE@$CODEGRAPH_VERSION" >/dev/null
}

configure_codegraph() {
  local codegraph_cmd
  local target
  codegraph_cmd=$(find_codegraph)
  if [[ -z $codegraph_cmd ]]; then
    say "Installing CodeGraph $CODEGRAPH_VERSION"
    install_codegraph_binary
    codegraph_cmd=$(find_codegraph)
  fi
  [[ -n $codegraph_cmd ]] || die 'CodeGraph installation completed but the command was not found'
  if [[ $INSTALL_CLAUDE == true && $INSTALL_CODEX == true ]]; then
    target='claude,codex'
  elif [[ $INSTALL_CLAUDE == true ]]; then
    target='claude'
  else
    target='codex'
  fi
  "$codegraph_cmd" telemetry off >/dev/null
  "$codegraph_cmd" install --yes --target "$target" >/dev/null
  say 'CodeGraph installed and registered; no repositories were indexed'
}

index_repositories() {
  local codegraph_cmd
  local index_number
  local index_path
  codegraph_cmd=$(find_codegraph)
  [[ -n $codegraph_cmd ]] || die 'CodeGraph is required to index repositories'
  for ((index_number = 0; index_number < INDEX_COUNT; index_number++)); do
    index_path=${INDEX_PATHS[$index_number]}
    [[ -d $index_path ]] || die "index path is not a directory: $index_path"
    index_path=$(cd "$index_path" && pwd -P)
    if [[ -d $index_path/.codegraph ]]; then
      "$codegraph_cmd" sync "$index_path"
    else
      "$codegraph_cmd" init "$index_path" --yes
    fi
  done
}

parse_args "$@"
if [[ $DRY_RUN == true ]]; then
  describe_dry_run
  exit 0
fi
validate_explicit_targets
command -v node >/dev/null 2>&1 || die 'Node.js is required to resolve the doyled-it plugin set'
if [[ $BUDGET_FROM_MARKER == true ]]; then
  say 'Budget stays on from an earlier --budget run (use --no-budget to turn it off)'
fi
if [[ $FULL_INSTALL == true ]]; then
  bash "$ROOT/scripts/install-full-runtime.sh" --preflight
fi
if [[ $SKIP_CODEGRAPH == false ]]; then
  snapshot_instructions
fi
if [[ $SKIP_INSTRUCTIONS == false ]]; then
  prepare_instructions
fi
if [[ $INSTALL_CLAUDE == true ]]; then
  if [[ $FULL_INSTALL == true ]] && command -v claude >/dev/null 2>&1; then
    retire_full_plugins claude
  fi
  install_claude_core
fi
if [[ $INSTALL_CODEX == true ]]; then
  if [[ $FULL_INSTALL == true ]] && command -v codex >/dev/null 2>&1; then
    retire_full_plugins codex
  fi
  install_codex_core
fi
if [[ $FULL_INSTALL == true ]]; then
  runtime_targets=()
  if [[ $INSTALL_CLAUDE == true ]] && command -v claude >/dev/null 2>&1; then runtime_targets+=(--claude); fi
  if [[ $INSTALL_CODEX == true ]] && command -v codex >/dev/null 2>&1; then runtime_targets+=(--codex); fi
  if ((${#runtime_targets[@]} > 0)); then
    bash "$ROOT/scripts/install-full-runtime.sh" "${runtime_targets[@]}"
  fi
fi
if [[ $SKIP_CODEGRAPH == false ]]; then
  configure_codegraph
  index_repositories
fi
restore_instruction_snapshot
if [[ $SKIP_INSTRUCTIONS == false ]]; then
  apply_instructions
fi
if ((SET_FAILURES > 0)); then
  die "$SET_FAILURES plugin installation(s) failed:$SET_FAILED_IDS"
fi
if [[ $BUDGET == true ]]; then
  mkdir -p -- "$CONFIG_ROOT"
  printf 'enabled\n' >"$BUDGET_MARKER"
elif [[ $NO_BUDGET == true ]]; then
  rm -f -- "$BUDGET_MARKER"
  say 'Budget turned off. The instruction section and marker are gone; the budget-guard plugin, Claude settings keys, orchestrator-handoff shim and Orca automation are left in place. See docs/removal.md to undo them.'
fi
say 'Setup complete. Restart active agent sessions to load new plugins and instructions.'
