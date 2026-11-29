import { existsSync, mkdirSync } from 'node:fs';
import { resolve } from 'node:path';

export function pythonInvocation(): {
  command: string;
  args: string[];
  env: NodeJS.ProcessEnv;
} {
  const env = { ...process.env };
  if (!env.UV_CACHE_DIR) {
    env.UV_CACHE_DIR = resolve(process.cwd(), '.evidence/uv-cache');
    mkdirSync(env.UV_CACHE_DIR, { recursive: true });
  }
  const configured = process.env.ADMIN_UI_PYTHON;
  if (configured) return { command: configured, args: [], env };
  const posix = resolve(process.cwd(), '../server/.venv/bin/python');
  if (existsSync(posix)) return { command: posix, args: [], env };
  const windows = resolve(process.cwd(), '../server/.venv/Scripts/python.exe');
  if (existsSync(windows)) return { command: windows, args: [], env };
  return {
    command: 'uv',
    args: ['run', '--project', '../server', '--locked', 'python'],
    env,
  };
}
