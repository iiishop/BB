import { resolve } from 'node:path';
import { defineConfig } from '@playwright/test';
import base from './playwright.config';

const adminPort = 9478;
const businessPort = 9479;
const directory = resolve('.evidence/profiles');
const env = {
  BB_DATABASE_PATH: resolve(directory, 'business.db'),
  BB_AVATAR_DIRECTORY: resolve(directory, 'avatars'),
  BB_MEDIA_DIRECTORY: resolve(directory, 'media'),
  BB_ADMIN_DATABASE_PATH: resolve(directory, 'admin.db'),
  BB_ADMIN_UI_DIRECTORY: resolve('dist'),
  BB_ADMIN_PORT: String(adminPort),
  BB_HOST: '127.0.0.1',
  BB_PORT: String(businessPort),
};

export default defineConfig({
  ...base,
  testIgnore: [],
  testMatch: '**/profiles.spec.ts',
  outputDir: resolve(directory, 'test-results'),
  reporter: [['list'], ['junit', { outputFile: resolve(directory, 'junit.xml') }]],
  use: { ...base.use, baseURL: `http://127.0.0.1:${adminPort}` },
  webServer: [
    {
      name: 'bb-server',
      command: 'uv run --project ../server --locked bb-server',
      port: businessPort,
      env,
      reuseExistingServer: false,
    },
    {
      name: 'bb-admin',
      command: 'uv run --project ../server --locked bb-admin',
      url: `http://127.0.0.1:${adminPort}/admin/`,
      env,
      reuseExistingServer: false,
    },
  ],
});
