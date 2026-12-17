# Removing the setup

Instruction rollback and component removal are separate because plugins and CodeGraph may have existed before this installer ran.

## Restore instruction files

List the available transactions:

```bash
find "$HOME/.config/agentic-dev-setup/backups" -mindepth 1 -maxdepth 1 -type d -print
```

Restore the latest complete transaction:

```bash
./scripts/restore.sh latest
```

You can also pass one transaction's basename. The restore script rejects paths outside its backup root, incomplete transactions, symlinks, duplicate keys, and targets outside the three managed instruction files.

## Inspect before removing plugins

The installer updates existing marketplace entries and plugin installations when it finds them. Inspect current state before removing anything so you do not delete a component that predated this setup.

```bash
claude plugin marketplace list
codex plugin marketplace list
codex plugin list
```

Claude Code lists installed plugins in its plugin manager and through `claude plugin list` on versions that support that command.

## Remove installed plugins

Remove a Claude Code plugin with:

```bash
claude plugin uninstall PLUGIN@MARKETPLACE
```

Remove a Codex plugin with:

```bash
codex plugin remove PLUGIN@MARKETPLACE
```

Every selector ends in `@doyled-it-skills`. Print the exact set with `node scripts/plugin-set.cjs` from the marketplace checkout, or list what is installed with `claude plugin list` and `codex plugin list`. On Claude Code, `claude plugin uninstall` of a root leaves its dependencies in place until `claude plugin prune`.

Copies from earlier setups use other marketplace names, for example `superpowers@superpowers-marketplace` and `PLUGIN@claude-plugins-official`. They install separately from the doyled-it copies, so the installer warns about them. Rerun it with `--remove-legacy` to remove them, or use the commands above.

In native mode, `--remove-legacy` acts per agent, and only after that agent's doyled-it set is installed and verified. It removes each duplicate copy from `superpowers-marketplace`, `claude-plugins-official` and `earthtojake`, and the old `frontend-design` and `skill-creator` plugins when `interface-craft` and `skill-craft` are installed. It leaves every other plugin from those marketplaces alone, removes `superpowers-marketplace` and `earthtojake` only when this run removed a plugin from them and nothing installed still comes from them, and never removes `claude-plugins-official`. On Claude Code only user-scope copies count and are removed. A disabled legacy duplicate is neither warned about nor removed; remove it yourself with the commands above. A failed uninstall or marketplace removal is a warning, keeps that plugin's marketplace, and the run still exits 0. A plugin list that does not answer within `AGENTIC_CLI_TIMEOUT` seconds skips removal for that agent with a warning.

Full native setup retires the old `context7` and `playwright` official plugins from selected agents, plus `claude-security` from Codex. Removing the current setup does not reinstall those retired plugins.

After removing plugins that depend on a marketplace, remove the marketplace entry only if this setup added it and no other plugin needs it:

```bash
claude plugin marketplace remove MARKETPLACE
codex plugin marketplace remove MARKETPLACE
```

The marketplace this installer adds is `doyled-it-skills`. Older setups also added `superpowers-marketplace` and `claude-plugins-official`. Remove a plugin before its marketplace: Codex keeps a removed marketplace's plugin configuration and cache.

## Plugins managed by knacksack

After `./install.sh --use-ks`, run `ks list -g` to inspect the managed plugins. Run `ks remove -g PLUGIN` to remove a root and any dependencies that are no longer needed by another root.

In this mode the installer delegates migration to `ks adopt -g`. It selects matching user-scope native copies of the requested roots and their dependencies in `doyled-it-skills` and the recognized older marketplaces. Knacksack checks sources and verifies the managed copy before removing a native copy. It leaves marketplace registrations in place and reports copies it cannot adopt. An adopted dependency can become a direct root in the global manifest.

Review the command printed by a noninteractive install, or preview a particular copy with `ks adopt -g --dry-run PLUGIN@MARKETPLACE`. For remaining native copies or retired plugins, use the native removal commands above.

## Remove full runtimes

Instruction restore does not remove runtime configuration, packages, browsers, or helper binaries. Inspect the MCP entries and remove the registrations for agents you configured:

```bash
claude mcp get agentic-playwright
codex mcp get agentic-playwright --json
claude mcp remove --scope user agentic-playwright
codex mcp remove agentic-playwright
```

After neither agent needs them, remove the two runtime files:

```bash
rm "$HOME/.config/agentic-dev-setup/playwright.json" \
   "$HOME/.config/agentic-dev-setup/runtimes.json"
```

If no other tool uses the npm packages, remove them with:

```bash
npm uninstall -g pyright typescript-language-server typescript @playwright/mcp
```

Full setup may have replaced earlier global package versions. Instruction rollback does not restore those versions. Chromium lives in Playwright's browser cache; review other Playwright installations before deleting a cached build.

Downloaded `gh`, `uv`, and `uvx` helpers go into the npm global prefix's `bin` directory. Downloaded Python is managed by uv, with executable links in that same directory. Inspect `command -v gh uv uvx python3` and `uv python list` before removing anything. Use `uv python uninstall` for an unused managed Python version before removing uv itself. Remove only helpers this setup added; it reuses existing working commands and does not record their prior ownership.

## Remove CodeGraph registration

Remove the CodeGraph agent configuration while keeping the CLI:

```bash
codegraph uninstall --yes --target claude,codex --keep-cli
```

Use only the target installed by an agent-specific setup when appropriate:

```bash
codegraph uninstall --yes --target claude --keep-cli
codegraph uninstall --yes --target codex --keep-cli
```

CodeGraph leaves repository indexes in place. Remove an index from inside that repository with `codegraph uninit` after reviewing its prompt and impact.

## Disable Codex multi-agent support

If this setup was the reason the feature was enabled, disable it with:

```bash
codex features disable multi_agent
```

These commands are deliberately manual. The installer does not record whether a plugin, marketplace, CodeGraph registration, or feature flag existed before it ran, so an automatic uninstall could remove shared user state.
