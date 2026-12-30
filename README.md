# Agentic Dev Setup

This repository packages the AI-assisted development workflow I use with Claude Code and Codex. It combines persistent instructions, the Superpowers development loop, CodeGraph-assisted discovery, and a cross-repository completeness check.

The setup came from an informal retrospective completed on October 21, 2026. I reviewed public repositories, private multi-repository systems, installed tools, and 25 recent sessions selected because they involved repository development. Planning or design appeared in 17 sessions, branch isolation in 16, subagent use in 15, pull or merge request work in 16, and an explicit review pass in 10. Those observations shaped the guide. The stricter sequence in `AGENTS.md`, including visible RED, GREEN, REFACTOR evidence, is the standard this repository introduces rather than a claim about every past session.

## Quick start

```bash
git clone https://github.com/doyled-it/agentic-dev-setup.git
cd agentic-dev-setup
./install.sh --dry-run
./install.sh
```

Restart active Claude Code and Codex sessions after installation.

The default install adds the core workflow. To install the full toolset and its runtimes:

```bash
./install.sh --full
```

Full setup installs 16 native plugins in Claude Code and 15 in Codex, all from the one doyled-it marketplace, plus the official Playwright MCP server as `agentic-playwright`. It downloads pinned language servers and matching Chromium, supplies missing GitHub CLI and Python helpers, and verifies both language servers and browser navigation automatically. Context7 and the thin Playwright plugin are excluded and removed if present. See [full setup details](docs/tools.md#extended-plugin-tier) and the additional requirements below.

If you previously installed the `workspace-skills` bundle, follow the [migration instructions](docs/tools.md#migrate-from-the-workspace-skills-bundle).

## What the default installs

- A canonical global `AGENTS.md` at `~/.config/agentic-dev-setup/AGENTS.md`.
- Managed instruction blocks for Claude Code and Codex. Existing content outside the blocks stays intact.
- The single [doyled-it-skills marketplace](https://github.com/doyled-it/doyled-it-skills), the only marketplace this installer adds.
- Its `development-loop` and `roadmap` plugins. Their dependencies bring [Superpowers](https://github.com/obra/superpowers), `codegraph`, `cross-repo-completeness`, `stress-test`, and `interface-craft` through the same marketplace.
- [CodeGraph](https://github.com/colbymchenry/codegraph) configuration with telemetry disabled. Bootstrap indexes only paths supplied with `--index`; development tasks initialize missing indexes in the repositories they need to inspect.
- Codex multi-agent support when Codex is present.

By default, plugins are installed through each agent's plugin manager. The script does not copy or symlink plugin skills into a second location, which avoids duplicate skill discovery and keeps updates tied to the marketplace.

The global instructions explicitly invoke `development-loop`, `using-codegraph`, and `cross-repo-completeness`, plus the Superpowers phases they compose. Creating and syncing task-repository indexes before code discovery is mandatory. The only exceptions are an explicit operator no-index restriction and a prohibition on all writes, and unsupported source types receive direct inspection after the graph check.

For programs spanning several issues, workers, or sessions, the instructions route work to `roadmap:roadmap` before planning or dispatch. Sessions reuse one agreed canonical roadmap and its designated owner. Orchestrators follow the roadmap skill's three orchestration levels, and only the level 1 orchestrator asks the user. Process scales with risk. The levels need roadmap 1.2.0 or newer. See [program coordination](docs/workflow.md#program-coordination).

## Install through knacksack

Install `ks` and make sure it is on `PATH`. With a Rust toolchain installed, run:

```bash
cargo install --git https://github.com/doyled-it/knacksack --locked knacksack
./install.sh --use-ks
```

This installs `ks` from the GitHub repository. After the 0.1.0 release this changes to Homebrew or the release binary.

The installer runs one `ks add -g` call for all plugin roots, so you review the executable parts and answer once. That needs a `ks` that includes [knacksack pull request 109](https://github.com/doyled-it/knacksack/pull/109). An older `ks` refuses several packages with `--marketplace` before it reads or writes anything (exit 2). The installer then adds the plugins one at a time, and you are asked once per plugin.

If the single call fails or you decline it, the installer does not retry. It prints the error and the `ks add` command for each plugin, and counts the failure. In every case it then runs `ks sync -g` and `ks doctor -g`.

`--full` still sets up the runtimes, and `--plugins LIST` replaces the default roots. `--dry-run` prints the knacksack commands, and the rule for an older `ks`, without executing them.

For `--claude-only` or `--codex-only`, knacksack records that agent on each requested root and limits the final sync and adoption to that agent. Each `ks add` call reconciles the whole global manifest and can change existing installations on other agents. `ks doctor -g` checks the whole global scope.

If matching native copies exist, the installer uses `ks adopt -g` to let you review them and verify the managed copies before removal. Without a terminal it prints the command to run. Pass `--yes` with `--use-ks` to confirm adoption and any proposed version changes in unattended setup. Executable-part approvals still follow knacksack's own prompts. See [removal and migration](docs/removal.md#plugins-managed-by-knacksack).

## Installer modes

| Option | Effect |
| --- | --- |
| `--full` | Add the [extended plugin tier](docs/tools.md#extended-plugin-tier), download the runtimes, register Playwright MCP, and verify language servers and browser navigation. |
| `--plugins LIST` | Install these comma-separated doyled-it plugins instead of the default roots, for example `--plugins skill-craft,printable-parts`. |
| `--claude-only` | Configure Claude Code and fail if its CLI is missing. |
| `--codex-only` | Configure Codex and fail if its CLI is missing. |
| `--skip-codegraph` | Leave the CodeGraph CLI and agent registration alone. |
| `--skip-instructions` | Leave global instruction files alone. |
| `--no-multi-agent` | Do not enable the Codex multi-agent feature. |
| `--use-ks` | Manage the doyled-it plugin set through an existing `ks` installation. |
| `--yes` | With `--use-ks`, confirm adoption and any displayed version changes. |
| `--remove-legacy` | In native mode, after each agent's doyled-it set is installed and verified, remove copies of those plugins from `superpowers-marketplace`, `claude-plugins-official` and `earthtojake`, plus the old `frontend-design` and `skill-creator` that `interface-craft` and `skill-craft` replace. Other plugins from those marketplaces stay. `superpowers-marketplace` and `earthtojake` entries are removed only when this run removed a plugin from them and nothing else installed comes from them; `claude-plugins-official` never is. An agent whose install failed is skipped. |
| `--dry-run` | Print intended actions without changing the system. |
| `--index PATH` | Initialize or sync one repository after setup. Repeat for more paths. |

In native mode, the installer expands the roots with the marketplace's `scripts/plugin-set.cjs` and handles every id of the set on both agents, counting any failure and continuing. On Claude Code it installs each id that is missing and runs `claude plugin update` for each one already installed, then checks that every id is enabled and at the marketplace version. It turns on `autoUpdate` for the marketplace in Claude Code after every add or update, because re-adding a marketplace drops it. Codex has no such setting, so it refreshes when you rerun the installer. A Codex marketplace still sourced from the old `claude-skills.git` URL is moved to the current URL by rewriting only that `source` value in `config.toml` (backup in `~/.config/agentic-dev-setup/codex-config-backups`); the marketplace is never removed and re-added. The rewritten file is parse-checked with Python 3.11 or newer when one is found (through `uv` or `python3`); without one the installer warns that validation was skipped. Claude Security is skipped on Codex. The plugin list calls that look for those copies and for retired plugins stop after 60 seconds (`AGENTIC_CLI_TIMEOUT` sets the limit) and name the call that stalled. A call that ignores the termination signal is killed after two more seconds. If an earlier setup left copies from `superpowers-marketplace` or `claude-plugins-official`, the installer warns that they load twice. Rerun with `--remove-legacy` to remove them, or remove them yourself ([removal](docs/removal.md)).

Examples:

```bash
./install.sh --claude-only
./install.sh --codex-only --skip-codegraph
./install.sh --index "$HOME/projects/service" --index "$HOME/projects/web"
```

Run `./install.sh --help` for the current option list.

## Backups and restore

The installer creates one timestamped transaction before changing instruction files. Repeated runs that would make no instruction changes do not create another backup.

CodeGraph registration also writes instruction files. The installer snapshots those files before registration, restores that snapshot before applying its canonical block, and removes obsolete marker-fenced CodeGraph guidance so indexing policy has one source. User content outside the setup and CodeGraph markers is preserved. `--skip-instructions` also suppresses instruction changes caused by registration.

Restore the most recent instruction state with:

```bash
./scripts/restore.sh latest
```

The restore script only reverts instruction files managed by the selected transaction. Plugins, marketplace entries, runtime downloads and configuration, Codex multi-agent support, and MCP registrations have separate [removal instructions](docs/removal.md).

## Requirements

- macOS or Linux with Bash 3.2 or newer.
- Git for cloning this repository.
- Claude Code, Codex, or both.
- `npm` when CodeGraph is absent and must be installed by the script.
- Network access to the public marketplaces and package registry during installation.

Full setup also requires Node.js 22.22.2 or newer, npm, and a writable npm global prefix whose `bin` directory is already on `PATH`. Downloads also use public release and browser hosts. Missing helper downloads require `curl` and `tar`. Existing working `gh` and Python 3.9+ are reused; otherwise the installer downloads them without `sudo`. It does not install OS packages or log into accounts. On Linux, a failed Chromium launch may require an administrator to install browser system libraries.

The development workstation used Claude Code 2.1.306, Codex 0.163.0-alpha.11, and CodeGraph 1.6.0 when this repository was created. Local automated tests use recording mocks to verify command construction, file behavior, failure handling, and rollback. A separate [live validation runner and dated results](docs/validation.md) cover native marketplace installs, indexing, repeat installation, restore, and fresh-agent tasks. Plugin and CLI interfaces can change, so rerun the relevant checks after updating dependency pins or command syntax.

## How the workflow fits together

The working loop is documented in [docs/workflow.md](docs/workflow.md). The tool choices and plugin tiers are in [docs/tools.md](docs/tools.md). The system-wide check for projects split across several repositories is in [docs/multi-repo.md](docs/multi-repo.md).

Reusable starting prompts live in [prompts/README.md](prompts/README.md). They cover read-only discovery, implementation, multi-repository work, review, and finishing.

## Safety

Read [SECURITY.md](SECURITY.md) before installing third-party plugins. Plugins execute with the user's permissions. The installer backs up instruction files. `./scripts/check.sh` scans the publishable repository files for a limited set of common secret patterns, but those checks do not replace a maintained secret scanner.

Useful upstream references:

- [Claude Code instruction files](https://code.claude.com/docs/en/memory)
- [Claude Code plugins](https://code.claude.com/docs/en/plugins)
- [Codex plugin packaging and marketplaces](https://developers.openai.com/plugins/build/plugins)
- [Codex prompting and AGENTS.md](https://developers.openai.com/cookbook/examples/gpt-5/codex_prompting_guide)
- [Superpowers](https://github.com/obra/superpowers)
- [CodeGraph](https://github.com/colbymchenry/codegraph)

## Development

Run all local checks with:

```bash
./scripts/check.sh
```

Validate a real installation in disposable configuration, without model requests or copied credentials:

```bash
./scripts/validate-live.sh --dry-run
./scripts/validate-live.sh --full
```

Repeat only the installed language-server and browser checks from this checkout with:

```bash
node scripts/verify-runtimes.cjs "$HOME/.config/agentic-dev-setup/runtimes.json"
```

These checks use a temporary localhost page and make no model requests. The dated validation record distinguishes earlier plugin inventories from the completed full-runtime checks.

The local checks exercise the installer in temporary home directories, lint every shell script, scan tracked and nonignored untracked files with a limited public-safety pattern set, and reject generated planning documents from the publishable tree.
