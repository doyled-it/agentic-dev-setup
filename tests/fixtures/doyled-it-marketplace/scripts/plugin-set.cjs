#!/usr/bin/env node
'use strict';
// Print the install set for doyled-it plugins: each named plugin (default: every plugin
// this repository ships) and its transitive dependencies, dependencies first. Claude Code
// resolves dependencies itself; Codex ignores them, so the installer runs
// `codex plugin add <id>` for every line or JSON entry this prints.
const fs = require('node:fs');
const path = require('node:path');

const root = path.resolve(__dirname, '..');
const marketplace = JSON.parse(
  fs.readFileSync(path.join(root, '.claude-plugin', 'marketplace.json'), 'utf8'));
const byName = new Map(marketplace.plugins.map((p) => [p.name, p]));
const depNames = (entry) =>
  (entry.dependencies ?? []).map((d) => (typeof d === 'string' ? d : d.name));

function fail(message) {
  process.stderr.write(`plugin-set: ${message}\n`);
  process.exit(1);
}

const args = process.argv.slice(2);
const json = args.includes('--json');
const requested = args.filter((a) => !a.startsWith('--'));
if (args.some((a) => a.startsWith('--') && a !== '--json')) {
  fail('usage: plugin-set.cjs [--json] [plugin ...]');
}
const own = marketplace.plugins.filter((p) => typeof p.source === 'string').map((p) => p.name);
const start = requested.length ? requested : own;
for (const name of start) if (!byName.has(name)) fail(`unknown plugin: ${name}`);

const order = [];
const state = new Map();
function visit(name, trail) {
  if (state.get(name) === 'done') return;
  if (state.get(name) === 'open') fail(`dependency cycle: ${[...trail, name].join(' -> ')}`);
  const entry = byName.get(name);
  if (!entry) fail(`${trail.at(-1)} depends on unknown plugin ${name}`);
  state.set(name, 'open');
  for (const dep of depNames(entry)) visit(dep, [...trail, name]);
  state.set(name, 'done');
  order.push(name);
}
for (const name of start) visit(name, []);

const id = (name) => `${name}@${marketplace.name}`;
if (json) {
  const plugins = order.map((name) => {
    const entry = byName.get(name);
    return {
      name,
      id: id(name),
      kind: typeof entry.source === 'string' ? 'own' : 'upstream',
      requires: depNames(entry),
    };
  });
  process.stdout.write(`${JSON.stringify({ marketplace: marketplace.name, plugins }, null, 2)}\n`);
} else {
  process.stdout.write(`${order.map(id).join('\n')}\n`);
}
