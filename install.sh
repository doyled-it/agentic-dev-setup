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
REMOVE_LEGACY=false
USE_KS=false
ADOPT_YES=false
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
  --remove-legacy      Remove copies of the set from older marketplaces, and the plugins it replaces
  --use-ks             Manage doyled-it plugins globally through knacksack
  --yes                Confirm knacksack adoption in --use-ks mode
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
      --remove-legacy)
        REMOVE_LEGACY=true
        ;;
      --use-ks)
        USE_KS=true
        ;;
      --yes)
        ADOPT_YES=true
        ;;
      --dry-run)
        DRY_RUN=true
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

  if [[ $SKIP_CODEGRAPH == true && $INDEX_COUNT -gt 0 ]]; then
    die '--skip-codegraph cannot be combined with --index'
  fi
  if [[ $ADOPT_YES == true && $USE_KS == false ]]; then
    die '--yes requires --use-ks'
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

  if [[ $USE_KS == true ]]; then
    install_ks_plugins
  else
    describe_native_plugins "$targets"
  fi
  if [[ $FULL_INSTALL == true ]]; then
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
  for ((index_number = 0; index_number < INDEX_COUNT; index_number++)); do
    index_path=${INDEX_PATHS[$index_number]}
    say "Would initialize or sync the CodeGraph index at $index_path"
  done
}

describe_native_plugins() {
  local targets=$1
  say "Would add only the $WORKFLOW_MARKETPLACE_NAME marketplace for $targets"
  if [[ -n $PLUGINS_OPTION ]]; then
    say "Would install the selected plugins (${PLUGIN_ROOTS[*]}) and their dependencies for $targets"
  else
    say "Would install core plugins ($CORE_PLUGINS) for $targets"
    if [[ $FULL_INSTALL == true ]]; then
      say "Would install the full doyled-it plugin set (also $FULL_PLUGINS) and their dependencies for $targets"
    fi
  fi
  if [[ $REMOVE_LEGACY == true ]]; then
    say "Would remove copies from older marketplaces and replaced plugins for $targets, only if each host's doyled-it set installs and verifies whole"
  fi
  if [[ $INSTALL_CLAUDE == true ]]; then
    say 'Would turn on automatic marketplace updates for Claude Code'
  fi
  if [[ $FULL_INSTALL == true ]]; then
    say 'Would remove retired Context7 and thin Playwright plugins for selected agents'
  fi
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
  # A file may repeat the block (another installer appended its own copy). Accept
  # repeats only when every block is balanced, unnested and identical to the first.
  if ! count_output=$(awk -v begin="$begin_marker" -v end="$end_marker" '
    BEGIN { state=0; count=0; invalid=0; first=""; body="" }
    $0 == begin {
      if (state != 0) invalid=1
      state=1
      count++
      body=""
      next
    }
    $0 == end {
      if (state != 1) invalid=1
      else if (count == 1) first=body
      else if (body != first) invalid=1
      state=0
      next
    }
    state == 1 { body = body $0 "\n" }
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
    die "$target contains malformed CodeGraph instruction markers, or repeated blocks that differ"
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
    die "$target contains malformed agentic-dev-setup markers, or repeated blocks that differ"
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
    $0 == begin { if (!emitted) emit_block(); emitted=1; skipping=1; next }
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

  {
    printf '%s\n' "$BEGIN_MARKER"
    cat -- "$ROOT/AGENTS.md"
    printf '%s\n' "$END_MARKER"
  } >"$codex_block"

  cp -- "$ROOT/AGENTS.md" "$WORK_DIR/canonical.desired"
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

codex_upgrade_marketplace() {
  local name=$1
  local before=''
  local after=''
  local rewrite
  rewrite=$(rewrite_legacy_codex_source "$name") || die "could not re-source the $name marketplace in Codex"
  case "$rewrite" in
    rewritten)
      say "Moved the $name Codex marketplace from the old claude-skills source to $WORKFLOW_MARKETPLACE"
      before=$(codex_installed_versions "$name") || before='unreadable'
      ;;
    other:*)
      say "Left the $name Codex marketplace source as is (${rewrite#other:}); only the exact legacy URL is rewritten"
      ;;
  esac
  codex plugin marketplace upgrade "$name" >/dev/null || die "could not upgrade the $name marketplace in Codex"
  if [[ $rewrite == rewritten && $before != unreadable ]]; then
    after=$(codex_installed_versions "$name") || after='unreadable'
    if [[ $after != "$before" ]]; then
      warn "installed Codex plugin ids or versions changed after re-sourcing $name"
      SET_FAILURES=$((SET_FAILURES + 1))
      SET_FAILED_IDS="$SET_FAILED_IDS (codex marketplace re-source check)"
    fi
  fi
}

# Print the installed plugin ids with their versions as the filtered Codex list reports them, one per line.
codex_installed_versions() {
  local name=$1
  local output="$WORK_DIR/codex-versions.json"
  run_with_timeout "$output" codex plugin list --json -m "$name" || return 1
  node - "$output" <<'JS'
const fs = require('node:fs');
const data = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
const rows = (data.installed ?? []).filter((item) => item.installed)
  .map((item) => `${item.pluginId} ${item.version ?? item.installedVersion ?? ''}`);
console.log(rows.sort().join('\n'));
JS
}

# Print a Python 3.11 or newer interpreter (it has tomllib), or nothing when there is none.
find_toml_python() {
  local candidate
  if command -v uv >/dev/null 2>&1; then
    candidate=$(uv python find --no-project --no-python-downloads '>=3.11' 2>/dev/null) || candidate=''
    if [[ -n $candidate && -x $candidate ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  fi
  if command -v python3 >/dev/null 2>&1 &&
    [[ $(python3 -c 'import sys; print(sys.version_info >= (3, 11))' 2>/dev/null) == True ]]; then
    command -v python3
  fi
  return 0
}

# A Codex home added before the repository rename keeps the old claude-skills.git source. Rewrite only that
# value in config.toml, in place, after a backup and a check that nothing else changed. Prints rewritten, none,
# or other:VALUE for a legacy source in a form that is not rewritten.
rewrite_legacy_codex_source() {
  local name=$1
  local config="${CODEX_HOME:-$HOME/.codex}/config.toml"
  local backup_dir
  local alias
  local python
  local legacy=()
  [[ -e $config ]] || { printf 'none\n'; return 0; }
  for alias in $WORKFLOW_MARKETPLACE_ALIASES; do
    legacy+=("https://github.com/$alias.git")
  done
  python=$(find_toml_python)
  backup_dir="$CONFIG_ROOT/codex-config-backups/$(date -u '+%Y%m%dT%H%M%SZ')-$$"
  node - "$config" "$name" "$backup_dir" "https://github.com/$WORKFLOW_MARKETPLACE.git" "$python" "$WORKFLOW_MARKETPLACE_ALIASES" "${legacy[@]}" <<'JS'
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const [configPath, name, backupDir, current, python, aliases, ...legacy] = process.argv.slice(2);
const escape = (text) => text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
const alternatives = (urls) => urls.map(escape).join('|');
const checker = 'import sys, tomllib\ntomllib.load(open(sys.argv[1], "rb"))';
let temp = null;
const run = () => {
  const file = fs.realpathSync(configPath);
  const original = fs.readFileSync(file, 'latin1');
  const lines = original.split(/(?<=\n)/);
  const header = new RegExp(`^\\s*\\[\\s*marketplaces\\s*\\.\\s*(?:"${escape(name)}"|\x27${escape(name)}\x27|${escape(name)})\\s*\\]\\s*(?:#.*)?$`);
  const legacySource = new RegExp(`^(\\s*source\\s*=\\s*)(["\x27])(?:${alternatives(legacy)})\\2(\\s*(?:#.*)?)$`);
  const anySource = /^\s*source\s*=\s*(["\x27])(.*?)\1/;
  let inTable = false;
  let changed = -1;
  let other = '';
  lines.forEach((line, index) => {
    const body = line.replace(/\r?\n$/, '');
    const eol = line.slice(body.length);
    if (/^\s*\[/.test(body)) {
      inTable = header.test(body);
    } else if (inTable && changed < 0 && legacySource.test(body)) {
      lines[index] = body.replace(legacySource, `$1$2${current}$2$3`) + eol;
      changed = index;
    } else if (inTable && !other) {
      const value = anySource.exec(body)?.[2];
      if (value && value !== current && aliases.split(' ').some((alias) => value.includes(alias.split('/').pop()))) other = value;
    }
  });
  if (changed < 0) {
    console.log(other ? `other:${other}` : 'none');
    return;
  }
  const rewritten = lines.join('');
  const before = original.split(/(?<=\n)/);
  const after = rewritten.split(/(?<=\n)/);
  const expected = new RegExp(`^\\s*source\\s*=\\s*(["\x27])${escape(current)}\\1\\s*(?:#.*)?$`);
  if (before.length !== after.length || before.some((line, i) => i !== changed && line !== after[i])) {
    throw new Error('refusing to rewrite config.toml: more than one line would change');
  }
  if (!expected.test(after[changed].replace(/\r?\n$/, ''))) {
    throw new Error('refusing to rewrite config.toml: the changed line is not the new source');
  }
  temp = `${file}.agentic-dev-setup.${process.pid}.tmp`;
  fs.writeFileSync(temp, rewritten, { encoding: 'latin1', mode: fs.statSync(file).mode & 0o777 });
  if (python) {
    if (spawnSync(python, ['-c', checker, temp]).status !== 0) {
      throw new Error('the rewritten config.toml does not parse; it was left unchanged');
    }
  } else {
    process.stderr.write('warning: TOML validation skipped: no Python 3.11 or newer was found\n');
  }
  fs.mkdirSync(backupDir, { recursive: true, mode: 0o700 });
  fs.copyFileSync(file, path.join(backupDir, 'config.toml'));
  fs.chmodSync(path.join(backupDir, 'config.toml'), 0o600);
  fs.renameSync(temp, file);
  temp = null;
  process.stderr.write(`backup: ${backupDir}\n`);
  console.log('rewritten');
};
try {
  run();
} catch (error) {
  process.stderr.write(`${error.message}\n`);
  process.exitCode = 1;
} finally {
  if (temp) fs.rmSync(temp, { force: true });
}
JS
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
      codex_upgrade_marketplace "$name"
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
  if ! node "$script" "${PLUGIN_ROOTS[@]}" >"$output" 2>"$errors"; then
    die "$(cat "$errors")"
  fi
}

record_set_failure() {
  SET_FAILURES=$((SET_FAILURES + 1))
  SET_FAILED_IDS="$SET_FAILED_IDS $1"
}

format_command() {
  local command
  printf -v command '%q ' "$@"
  printf '%s' "${command% }"
}

run_ks() {
  local label=$1
  local status
  shift
  if [[ $DRY_RUN == true ]]; then
    say "Would run $(format_command ks "$@")"
    return 0
  fi
  if ks "$@"; then return 0; else status=$?; fi
  case $status in
    2) die "ks usage error (installer bug): $(format_command ks "$@")" ;;
    4) return 4 ;;
    *)
      warn "ks ${1} failed for $label (exit $status)"
      record_set_failure "$label"
      return "$status"
      ;;
  esac
}

ks_native_ids() {
  local host=$1
  local inventory="$WORK_DIR/$host-ks-inventory.json"
  command -v "$host" >/dev/null 2>&1 || return 0
  if ! run_with_timeout "$inventory" "$host" plugin list --json; then
    warn "could not read the $host plugin list for adoption"
    record_set_failure "$host native inventory"
    return 0
  fi
  if ! node - "$inventory" "$host" "$WORKFLOW_MARKETPLACE_NAME $LEGACY_MARKETPLACE_NAMES" <<'JS'
const fs = require('node:fs');
const [file, host, marketplaces] = process.argv.slice(2);
const data = JSON.parse(fs.readFileSync(file, 'utf8'));
const ids = host === 'claude' ?
  data.filter(item => item.scope === undefined || item.scope === 'user').map(item => item.id) :
  data.installed.filter(item => item.installed).map(item => item.pluginId);
const allowed = new Set(marketplaces.split(' '));
for (const id of ids) {
  if (typeof id !== 'string' || !/^[a-z0-9][a-z0-9_-]*@[a-z0-9][a-z0-9_-]*$/.test(id)) continue;
  if (allowed.has(id.split('@')[1])) console.log(id);
}
JS
  then
    warn "could not parse the $host plugin list for adoption"
    record_set_failure "$host native inventory"
  fi
}

adopt_ks_plugins() {
  local native_ids="$WORK_DIR/ks-native-ids"
  local tree="$WORK_DIR/ks-tree.json"
  local matches="$WORK_DIR/ks-adopt-ids"
  local id
  : >"$native_ids"
  if [[ $INSTALL_CLAUDE == true ]]; then ks_native_ids claude >>"$native_ids"; fi
  if [[ $INSTALL_CODEX == true ]]; then ks_native_ids codex >>"$native_ids"; fi
  [[ -s $native_ids ]] || return 0

  if ! run_ks 'ks tree' tree -g --json >"$tree"; then return 0; fi
  if ! node - "$tree" "$native_ids" "${PLUGIN_ROOTS[@]}" >"$matches" <<'JS'
const fs = require('node:fs');
const [treeFile, idsFile, ...roots] = process.argv.slice(2);
const { packages } = JSON.parse(fs.readFileSync(treeFile, 'utf8'));
const childrenByKey = new Map();
const key = node => JSON.stringify([node.name, node.source]);
function index(nodes) {
  for (const node of nodes) {
    if (node.repeated) continue;
    childrenByKey.set(key(node), node.children);
    index(node.children);
  }
}
index(packages);
const visited = new Set();
const selectedNames = new Set();
function select(node) {
  const id = key(node);
  if (visited.has(id)) return;
  visited.add(id);
  selectedNames.add(node.name);
  (childrenByKey.get(id) ?? []).forEach(select);
}
packages.filter(node => roots.includes(node.name)).forEach(select);
const ids = new Set(fs.readFileSync(idsFile, 'utf8').trim().split('\n'));
for (const id of [...ids].sort()) {
  if (selectedNames.has(id.split('@')[0])) console.log(id);
}
JS
  then
    warn 'could not read the ks dependency tree for adoption'
    record_set_failure 'ks tree'
    return 0
  fi
  [[ -s $matches ]] || return 0

  set -- adopt -g "$@"
  if [[ $ADOPT_YES == true ]]; then set -- "$@" --yes; fi
  while IFS= read -r id; do set -- "$@" "$id"; done <"$matches"
  if [[ $ADOPT_YES == true || ( -t 0 && -t 2 ) ]]; then
    run_ks 'ks adopt' "$@" || :
  else
    say "Native copies found. Run this command in a terminal to review and adopt them: $(format_command ks "$@")"
  fi
}

# One ks add for every root shows one combined review prompt and runs one sync. A ks without that support refuses
# several packages with --marketplace as a usage error (exit 2) before it reads, prompts or writes anything, so
# only this call treats exit 2 as "add the roots one at a time". Any other failure (declined or failed) is not
# retried, because asking again plugin by plugin after a "no" would be wrong.
add_ks_roots() {
  local marketplace=$1
  local root
  local status
  shift
  if ((${#PLUGIN_ROOTS[@]} < 2)); then
    for root in "${PLUGIN_ROOTS[@]}"; do
      run_ks "$root" add -g --marketplace "$marketplace" "$@" "$root" || :
    done
    return 0
  fi
  if [[ $DRY_RUN == true ]]; then
    say "Would run $(format_command ks add -g --marketplace "$marketplace" "$@" "${PLUGIN_ROOTS[@]}")"
    say 'If this ks takes one package per call (exit 2), would add the plugins one at a time'
    return 0
  fi
  if ks add -g --marketplace "$marketplace" "$@" "${PLUGIN_ROOTS[@]}"; then return 0; else status=$?; fi
  case $status in
    4) return 0 ;;
    2)
      warn 'this ks takes one package per call (it refused several with --marketplace); adding the plugins one at a time, so you are asked once per plugin'
      for root in "${PLUGIN_ROOTS[@]}"; do
        run_ks "$root" add -g --marketplace "$marketplace" "$@" "$root" || :
      done
      ;;
    *)
      warn "ks add failed or was declined (exit $status); nothing is retried"
      say 'To add the plugins one at a time, run:'
      for root in "${PLUGIN_ROOTS[@]}"; do
        format_command ks add -g --marketplace "$marketplace" "$@" "$root"
        printf '\n'
      done
      record_set_failure 'ks add'
      ;;
  esac
}

install_ks_plugins() {
  local marketplace="$WORKFLOW_MARKETPLACE_NAME=https://github.com/$WORKFLOW_MARKETPLACE.git"
  local failures_before=$SET_FAILURES
  set --
  if [[ $CLAUDE_EXPLICIT == true ]]; then set -- --agent claude; fi
  if [[ $CODEX_EXPLICIT == true ]]; then set -- --agent codex; fi

  add_ks_roots "$marketplace" "$@"
  run_ks 'ks sync' sync -g "$@" || :
  local failures_after_sync=$SET_FAILURES
  run_ks 'ks doctor' doctor -g || :

  if [[ $DRY_RUN == true ]]; then
    if [[ $ADOPT_YES == true ]]; then set -- "$@" --yes; fi
    say "Would check for matching native copies and offer $(format_command ks adopt -g "$@") with their plugin keys"
  elif ((failures_after_sync == failures_before)); then
    adopt_ks_plugins "$@"
  fi
}

verify_claude_set() {
  local expected=$1
  local inventory="$WORK_DIR/claude-installed.json"
  local result
  local missing
  local stale
  local detail
  local id
  local root
  if ! run_with_timeout "$inventory" claude plugin list --json; then
    warn 'could not read the Claude Code plugin list to verify the install'
    return 0
  fi
  root=$(marketplace_root claude) || root=''
  [[ -n $root ]] || warn 'could not find the marketplace checkout; the plugin version check is skipped'
  if ! result=$(node - "$inventory" "$expected" "$SET_FAILED_IDS" "$root" <<'JS'
const fs = require('node:fs');
const path = require('node:path');
const [file, expected, failed, root] = process.argv.slice(2);
// Ids whose install already failed are counted once, where they failed.
const skip = new Set(failed.split(' ').filter(Boolean));
const installed = JSON.parse(fs.readFileSync(file, 'utf8'));
if (!Array.isArray(installed)) throw new Error('unexpected plugin list shape');
const have = new Set(installed.filter((item) => item.enabled !== false).map((item) => item.id));
const want = fs.readFileSync(expected, 'utf8').split('\n').filter(Boolean);
const readJson = (f) => { try { return JSON.parse(fs.readFileSync(f, 'utf8')); } catch { return null; } };
// The version the marketplace offers: the manifest of the plugin wins, as in Claude Code, then the marketplace
// entry. Upstream plugins have neither.
const offered = new Map();
const market = root ? readJson(path.join(root, '.claude-plugin', 'marketplace.json')) : null;
if (root && !market) process.stderr.write('warning: marketplace.json could not be read; the plugin version check is skipped\n');
for (const plugin of market?.plugins ?? []) {
  let version;
  if (typeof plugin.source === 'string') {
    version = readJson(path.join(root, plugin.source, '.claude-plugin', 'plugin.json'))?.version;
  }
  version ??= plugin.version;
  if (version) offered.set(`${plugin.name}@${market.name}`, version);
}
const versions = new Map(installed.map((item) => [item.id, item.version]));
const stale = want.filter((id) => !skip.has(id) && have.has(id) && offered.has(id) && versions.get(id) &&
  versions.get(id) !== offered.get(id));
console.log(want.filter((id) => !skip.has(id) && !have.has(id)).join(' '));
console.log(stale.join(' '));
console.log(stale.map((id) => `${id} (${versions.get(id)}, want ${offered.get(id)})`).join(', '));
JS
  ); then
    warn 'could not read the Claude Code plugin list to verify the install'
    return 0
  fi
  missing=$(printf '%s\n' "$result" | sed -n 1p)
  stale=$(printf '%s\n' "$result" | sed -n 2p)
  detail=$(printf '%s\n' "$result" | sed -n 3p)
  if [[ -n $missing ]]; then
    warn "Claude Code is missing or has disabled: $missing"
    for id in $missing; do record_set_failure "$id"; done
  fi
  if [[ -n $stale ]]; then
    warn "Claude Code has plugins that are not at the marketplace version: $detail"
    for id in $stale; do record_set_failure "$id"; done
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

# Run a command with its stdout in a file, giving up after AGENTIC_CLI_TIMEOUT seconds (default 60).
# A stalled plugin manager call must not hang the installer; the message names the call. The command runs
# in its own process group so that TERM, then KILL after two seconds, reaches everything it started.
run_with_timeout() {
  local output=$1
  local limit=${AGENTIC_CLI_TIMEOUT:-60}
  local ticks=0
  local grace=0
  local pid
  shift
  set -m
  "$@" >"$output" </dev/null &
  pid=$!
  set +m
  while kill -0 "$pid" 2>/dev/null; do
    if ((ticks >= limit * 5)); then
      kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
      while kill -0 "$pid" 2>/dev/null && ((grace < 10)); do
        sleep 0.2
        grace=$((grace + 1))
      done
      kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      warn "timed out after ${limit}s: $*"
      return 124
    fi
    sleep 0.2
    ticks=$((ticks + 1))
  done
  wait "$pid"
}

validate_cli_timeout() {
  [[ ${AGENTIC_CLI_TIMEOUT:-60} =~ ^[1-9][0-9]*$ ]] || die 'AGENTIC_CLI_TIMEOUT must be a positive whole number of seconds'
}

warn_old_marketplace_duplicates() {
  local host=$1
  local set_file=$2
  local inventory="$WORK_DIR/$host-duplicates.json"
  local found
  if ! run_with_timeout "$inventory" "$host" plugin list --json; then
    warn "could not read the $host plugin list to look for duplicate copies"
    return 0
  fi
  if ! found=$(node - "$inventory" "$host" "$set_file" "$LEGACY_MARKETPLACE_NAMES" <<'JS'
const fs = require('node:fs');
const [file, host, setFile, legacy] = process.argv.slice(2);
const data = JSON.parse(fs.readFileSync(file, 'utf8'));
// Claude lists copies from every scope; only user-scope copies can be uninstalled here.
const ids = host === 'claude' ? (Array.isArray(data) ? data : []).filter((i) => i.scope === undefined || i.scope === 'user').map((i) => i.id) :
  (data.installed ?? []).filter((i) => i.installed).map((i) => i.pluginId);
let want = fs.readFileSync(setFile, 'utf8').split('\n').filter(Boolean);
if (host === 'codex') want = want.filter((id) => !id.startsWith('claude-security@'));
const names = new Set(want.map((id) => id.split('@')[0]));
const old = new Set(legacy.split(' '));
console.log(ids.filter((id) => { const [n, m] = id.split('@'); return names.has(n) && old.has(m); }).join(' '));
JS
  ); then
    warn "could not read the $host plugin list to look for duplicate copies"
    return 0
  fi
  if [[ -n $found ]]; then
    warn "$host also has copies of doyled-it plugins from other marketplaces, so they load twice: $found"
    warn 'Rerun with --remove-legacy to remove them, or remove them as described in docs/removal.md.'
  fi
}

# Remove copies of the verified set that older marketplaces also provide, plus plugins the set replaces.
# Runs only after the host's doyled-it set is installed and verified, so no copy goes without its replacement.
remove_legacy_copies() {
  local host=$1
  local set_file=$2
  local inventory="$WORK_DIR/$host-legacy.json"
  local plan
  local kind
  local id
  local marketplace
  local registered
  local touched=' '
  if ! run_with_timeout "$inventory" "$host" plugin list --json; then
    warn "Skipping legacy removal for $host: could not read its plugin list to verify the install"
    return 0
  fi
  if ! plan=$(node - "$inventory" "$host" "$set_file" "$LEGACY_MARKETPLACE_NAMES" "$REPLACED_PLUGINS" <<'JS'
const fs = require('node:fs');
const [file, host, setFile, legacy, replaced] = process.argv.slice(2);
const data = JSON.parse(fs.readFileSync(file, 'utf8'));
// Claude lists copies from every scope; only user-scope copies count and can be uninstalled here.
const claudeItems = (Array.isArray(data) ? data : []).filter((i) => i.scope === undefined || i.scope === 'user');
const ids = host === 'claude' ?
  claudeItems.filter((i) => i.enabled !== false).map((i) => i.id) :
  (data.installed ?? []).filter((i) => i.installed).map((i) => i.pluginId);
const removable = host === 'claude' ? new Set(claudeItems.map((i) => i.id)) : new Set(ids);
let want = fs.readFileSync(setFile, 'utf8').split('\n').filter(Boolean);
if (host === 'codex') want = want.filter((id) => !id.startsWith('claude-security@'));
const have = new Set(ids);
const missing = want.filter((id) => !have.has(id));
if (missing.length > 0) { console.log(`missing ${missing.join(' ')}`); process.exit(0); }
const names = new Set(want.map((id) => id.split('@')[0]));
const old = new Set(legacy.split(' ').filter(Boolean));
const swap = new Map(replaced.split(' ').filter(Boolean).map((pair) => pair.split(':')));
for (const id of ids) {
  const [n, m] = id.split('@');
  if (!old.has(m) || !removable.has(id)) continue;
  if (names.has(n)) console.log(`duplicate ${id}`);
  else if (swap.has(n) && names.has(swap.get(n))) console.log(`replaced ${id}`);
}
JS
  ); then
    warn "Skipping legacy removal for $host: could not read its plugin list to verify the install"
    return 0
  fi
  if [[ $plan == missing* ]]; then
    warn "Skipping legacy removal for $host: the doyled-it copies are not all installed (${plan#missing })"
    return 0
  fi
  while read -r kind id; do
    [[ -n $id ]] || continue
    say "Removing $kind plugin $id from $host"
    if [[ $host == claude ]]; then
      if claude plugin uninstall "$id" >/dev/null; then touched="$touched${id#*@} "; else warn "could not remove $id from Claude Code"; fi
    else
      if codex plugin remove "$id" >/dev/null; then touched="$touched${id#*@} "; else warn "could not remove $id from Codex"; fi
    fi
  done <<<"$plan"

  # A marketplace goes only when this run removed a plugin from it, it is registered, and nothing installed
  # still comes from it. A marketplace the user registered with nothing installed stays.
  if ! run_with_timeout "$inventory" "$host" plugin list --json; then
    warn "Skipping legacy marketplace removal for $host: could not read its plugin list"
    return 0
  fi
  if ! run_with_timeout "$WORK_DIR/$host-legacy-marketplaces.json" "$host" plugin marketplace list --json; then
    warn "Skipping legacy marketplace removal for $host: could not read its marketplace list"
    return 0
  fi
  for marketplace in $LEGACY_REMOVABLE_MARKETPLACES; do
    [[ $touched == *" $marketplace "* ]] || continue
    registered=$(node - "$inventory" "$WORK_DIR/$host-legacy-marketplaces.json" "$host" "$marketplace" <<'JS' || true
const fs = require('node:fs');
const [plugins, marketplaces, host, name] = process.argv.slice(2);
const p = JSON.parse(fs.readFileSync(plugins, 'utf8'));
const m = JSON.parse(fs.readFileSync(marketplaces, 'utf8'));
const ids = host === 'claude' ? (Array.isArray(p) ? p : []).map((i) => i.id) :
  (p.installed ?? []).filter((i) => i.installed).map((i) => i.pluginId);
const names = (host === 'claude' ? (Array.isArray(m) ? m : []) : (m.marketplaces ?? [])).map((i) => i.name);
const inUse = ids.some((id) => id.split('@')[1] === name);
console.log(names.includes(name) && !inUse ? 'remove' : 'keep');
JS
    )
    [[ $registered == remove ]] || continue
    say "Removing the emptied $marketplace marketplace from $host"
    if [[ $host == claude ]]; then
      claude plugin marketplace remove "$marketplace" >/dev/null || warn "could not remove the $marketplace marketplace from Claude Code"
    else
      codex plugin marketplace remove "$marketplace" >/dev/null || warn "could not remove the $marketplace marketplace from Codex"
    fi
  done
}

# Warn about older copies, or remove them when asked and the host's set is whole.
handle_old_marketplace_copies() {
  local host=$1
  local set_file=$2
  local healthy=$3
  if [[ $REMOVE_LEGACY != true ]]; then
    warn_old_marketplace_duplicates "$host" "$set_file"
  elif [[ $healthy == true ]]; then
    remove_legacy_copies "$host" "$set_file"
  else
    warn "Skipping legacy removal for $host: a plugin install failed or the set could not be resolved"
  fi
}

# Print the ids Claude Code has installed, one per line; nothing when the list cannot be read.
claude_installed_ids() {
  local inventory="$WORK_DIR/claude-preinstalled.json"
  if ! run_with_timeout "$inventory" claude plugin list --json; then
    warn 'could not read the Claude Code plugin list before installing; updates of installed plugins are skipped'
    return 0
  fi
  node - "$inventory" <<'JS' 2>/dev/null || warn 'could not read the Claude Code plugin list before installing; updates of installed plugins are skipped'
const fs = require('node:fs');
const items = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
if (Array.isArray(items)) console.log(items.map((item) => item.id).join('\n'));
JS
}

install_claude_core() {
  local set_file="$WORK_DIR/claude-set.txt"
  local plugin
  local ids
  local installed_ids
  local resolved=true
  local failures_before=$SET_FAILURES
  if ! command -v claude >/dev/null 2>&1; then
    warn 'Claude Code CLI not found; skipped Claude plugin installation'
    return
  fi

  say "Installing doyled-it plugins in Claude Code: ${PLUGIN_ROOTS[*]}"
  claude_marketplace "$WORKFLOW_MARKETPLACE" "$WORKFLOW_MARKETPLACE_NAME"
  resolve_plugin_set claude "$set_file" || resolved=false
  # The whole set is installed, not only the roots: a root that is already present would otherwise never
  # bring in a dependency it lacks. Ids that are already installed are updated to the marketplace version.
  if [[ $resolved == true ]]; then
    ids=$(cat "$set_file")
  else
    ids=$(printf '%s@'"$WORKFLOW_MARKETPLACE_NAME"'\n' "${PLUGIN_ROOTS[@]}")
  fi
  installed_ids=$(claude_installed_ids)
  while IFS= read -r plugin; do
    [[ -n $plugin ]] || continue
    if grep -Fxq -- "$plugin" <<<"$installed_ids"; then
      if ! claude plugin update "$plugin" >/dev/null; then
        warn "could not update $plugin for Claude Code"
        record_set_failure "$plugin"
      fi
    elif ! claude plugin install "$plugin" -y >/dev/null; then
      warn "could not install $plugin for Claude Code"
      record_set_failure "$plugin"
    fi
  done <<<"$ids"
  if [[ $resolved == true ]]; then
    verify_claude_set "$set_file"
    if ((SET_FAILURES == failures_before)); then
      handle_old_marketplace_copies claude "$set_file" true
    else
      handle_old_marketplace_copies claude "$set_file" false
    fi
  elif [[ $REMOVE_LEGACY == true ]]; then
    handle_old_marketplace_copies claude "$set_file" false
  fi
  enable_claude_autoupdate
}

install_codex_core() {
  local set_file="$WORK_DIR/codex-set.txt"
  local id
  local failures_before=$SET_FAILURES
  if ! command -v codex >/dev/null 2>&1; then
    warn 'Codex CLI not found; skipped Codex plugin installation'
    return
  fi

  say "Installing doyled-it plugins in Codex: ${PLUGIN_ROOTS[*]}"
  codex_marketplace "$WORKFLOW_MARKETPLACE" "$WORKFLOW_MARKETPLACE_NAME"
  resolve_plugin_set codex "$set_file" || die 'cannot expand the plugin set for Codex without plugin-set.cjs'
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
  if ((SET_FAILURES == failures_before)); then
    handle_old_marketplace_copies codex "$set_file" true
  else
    handle_old_marketplace_copies codex "$set_file" false
  fi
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
  run_with_timeout "$inventory" "$host" plugin list --json || die "could not read the $host plugin list to find retired plugins"
  for plugin in $retired; do
    present=$(node - "$inventory" "$host" "$plugin@$RETIRED_MARKETPLACE_NAME" <<'JS'
const fs = require('node:fs');
const [file, host, id] = process.argv.slice(2);
const inventory = JSON.parse(fs.readFileSync(file, 'utf8'));
// Only a user-scope copy can be uninstalled here; local and project copies stay.
const present = host === 'claude' ? inventory.some(item => item.id === id && (item.scope === undefined || item.scope === 'user')) :
  inventory.installed.some(item => item.pluginId === id && item.installed);
console.log(present ? 'yes' : 'no');
JS
    )
    if [[ $present == yes ]]; then
      say "Removing retired $plugin plugin from $host"
      if [[ $host == claude ]]; then
        claude plugin uninstall "$plugin@$RETIRED_MARKETPLACE_NAME" >/dev/null || warn "could not remove retired $plugin from Claude Code"
      else
        codex plugin remove "$plugin@$RETIRED_MARKETPLACE_NAME" >/dev/null || warn "could not remove retired $plugin from Codex"
      fi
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
if [[ $USE_KS == true ]] && ! command -v ks >/dev/null 2>&1; then
  die 'ks is required by --use-ks. Install it with: cargo install --git https://github.com/doyled-it/knacksack --locked knacksack'
fi
if [[ $DRY_RUN == true ]]; then
  describe_dry_run
  exit 0
fi
validate_cli_timeout
validate_explicit_targets
command -v node >/dev/null 2>&1 || die 'Node.js is required to resolve the doyled-it plugin set'
if [[ $FULL_INSTALL == true ]]; then
  bash "$ROOT/scripts/install-full-runtime.sh" --preflight
fi
if [[ $SKIP_CODEGRAPH == false ]]; then
  snapshot_instructions
fi
if [[ $SKIP_INSTRUCTIONS == false ]]; then
  prepare_instructions
fi
if [[ $USE_KS == true ]]; then
  install_ks_plugins
  if [[ $INSTALL_CODEX == true && $ENABLE_MULTI_AGENT == true ]] && command -v codex >/dev/null 2>&1; then
    codex features enable multi_agent >/dev/null
  fi
else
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
say 'Setup complete. Restart active agent sessions to load new plugins and instructions.'
