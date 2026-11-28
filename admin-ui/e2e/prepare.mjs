#!/usr/bin/env node
// Remove evidence produced by a previous browser run. Only paths inside
// admin-ui are touched. Keeps the harness deterministic while the webServer
// starts a fresh management database.
import { mkdirSync, rmSync } from 'node:fs';
import { resolve } from 'node:path';

const root = process.cwd();
const profiles = process.argv.includes('--profiles');
const paths = profiles ? ['.evidence/profiles'] : ['.evidence/a', '.evidence/screens', 'test-results'];
for (const relative of paths) {
  const target = resolve(root, relative);
  if (!target.startsWith(root)) throw new Error(`refusing to remove ${target}`);
  rmSync(target, { recursive: true, force: true });
}
if (profiles) mkdirSync(resolve(root, '.evidence/profiles/screens'), { recursive: true });
