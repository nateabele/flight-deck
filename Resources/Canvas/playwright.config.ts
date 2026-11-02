import { defineConfig } from '@playwright/test';
export default defineConfig({ testDir: './browser', fullyParallel: false, workers: 1, use: { headless: true, channel: "chrome", baseURL: 'http://127.0.0.1:48327' }, webServer: { command: 'node browser/server.mjs', url: 'http://127.0.0.1:48327', reuseExistingServer: false } });
