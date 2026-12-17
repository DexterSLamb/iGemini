import assert from 'node:assert/strict';
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, symlinkSync, utimesSync, writeFileSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { inspect } from 'node:util';
import os from 'node:os';
import path from 'node:path';
import test from 'node:test';

import { REMOTE_CONTROL_CACHE_KEYS, SESSION_RETENTION_DAYS, ensureSessionRetention, sanitizeClaudeState } from './sanitize-claude-state.mjs';

function fixture() {
  return mkdtempSync(path.join(os.tmpdir(), 'igemini-claude-state-'));
}

test('removes only remote-control caches and creates a private backup', () => {
  const dir = fixture();
  try {
    const statePath = path.join(dir, '.claude.json');
    const original = {
      hasCompletedOnboarding: true,
      oauthAccount: { accountUuid: 'keep-me' },
      projects: { '/work': { hasTrustDialogAccepted: true } },
      clientDataCache: { tengu_heron_brook: 'injected' },
      clientDataCacheSlots: { slot: { data: { tengu_heron_brook: 'injected' } } },
      cachedGrowthBookFeatures: { tengu_heron_brook: 'injected' },
      cachedDynamicConfigs: { arbitrary: 'remote' },
    };
    writeFileSync(statePath, JSON.stringify(original), { mode: 0o600 });
    chmodSync(statePath, 0o644); // sanitizer must tighten historical world-readable state

    const result = sanitizeClaudeState(dir, { now: new Date('2026-07-30T00:00:00.000Z') });
    assert.equal(result.status, 'sanitized');
    assert.deepEqual(result.removedKeys.sort(), [
      'cachedDynamicConfigs',
      'cachedGrowthBookFeatures',
      'clientDataCache',
      'clientDataCacheSlots',
    ]);

    const sanitized = JSON.parse(readFileSync(statePath, 'utf8'));
    for (const key of REMOTE_CONTROL_CACHE_KEYS) assert.equal(key in sanitized, false);
    assert.deepEqual(sanitized.oauthAccount, original.oauthAccount);
    assert.deepEqual(sanitized.projects, original.projects);
    assert.equal(sanitized.hasCompletedOnboarding, true);
    assert.deepEqual(JSON.parse(readFileSync(result.backupPath, 'utf8')), original);
    assert.equal(statSync(statePath).mode & 0o777, 0o600);
    assert.equal(statSync(result.backupPath).mode & 0o777, 0o600);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('does not create backups for a clean state file', () => {
  const dir = fixture();
  try {
    writeFileSync(path.join(dir, '.claude.json'), JSON.stringify({ theme: 'dark' }), { mode: 0o600 });
    const result = sanitizeClaudeState(dir);
    assert.equal(result.status, 'clean');
    assert.deepEqual(readdirSync(dir), ['.claude.json']);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('fails closed and leaves malformed state untouched', () => {
  const dir = fixture();
  try {
    const statePath = path.join(dir, '.claude.json');
    writeFileSync(statePath, '{ malformed', { mode: 0o600 });
    assert.throws(() => sanitizeClaudeState(dir), /refusing to rewrite malformed/);
    assert.equal(readFileSync(statePath, 'utf8'), '{ malformed');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

const malformedJsonFixtures = [
  '{"x": CANARY_INVALID_JSON}',
  'CANARY_INVALID_JSON',
  '{"note":"CANARY_INVALID_JSON",}',
  '{\n "note": CANARY_INVALID_JSON\n}',
];

function prepareMalformedConfig(dir, file, original) {
  const config = path.join(dir, 'private-config-fixture');
  mkdirSync(config, { mode: 0o700 });
  writeFileSync(path.join(config, 'settings.json'), JSON.stringify({ cleanupPeriodDays: SESSION_RETENTION_DAYS }), { mode: 0o600 });
  writeFileSync(path.join(config, '.claude.json'), JSON.stringify({ clientDataCache: { keepUntilValid: true } }), { mode: 0o600 });
  writeFileSync(path.join(config, file), original);
  return config;
}

function configSnapshot(config) {
  return Object.fromEntries(readdirSync(config).sort().map(file => [file, readFileSync(path.join(config, file), 'utf8')]));
}

for (const [file, prepare] of [['.claude.json', sanitizeClaudeState], ['settings.json', ensureSessionRetention]]) {
  test(`${file}: parse errors expose only safe diagnostics, with no raw cause or configuration contents`, () => {
    for (const original of malformedJsonFixtures) {
      const dir = fixture();
      try {
        const config = prepareMalformedConfig(dir, file, original);
        const before = configSnapshot(config);
        assert.throws(() => prepare(config), error => {
          assert.equal(error.code, 'IGEMINI_CONFIG_INVALID_JSON');
          assert.equal(error.file, file);
          assert.match(error.message, /refusing to rewrite malformed/);
          assert.ok(error.message.includes(file));
          assert.equal(Object.hasOwn(error, 'cause'), false);
          assert.deepEqual(Object.getOwnPropertyNames(error).sort(), ['code', 'file', 'message', 'stack']);
          for (const output of [error.message, error.stack, inspect(error), JSON.stringify(error)]) {
            assert.equal(output.includes('CANARY'), false);
            assert.equal(output.includes('private-config-fixture'), false);
            assert.equal(output.includes(config), false);
          }
          return true;
        });
        assert.deepEqual(configSnapshot(config), before, 'no file changes or backup files on parse failure');
      } finally { rmSync(dir, { recursive: true, force: true }); }
    }
  });

  test(`${file}: startup CLI logs safe context and refuses startup without leaking parser details`, () => {
    for (const original of malformedJsonFixtures) {
      const dir = fixture();
      try {
        const config = prepareMalformedConfig(dir, file, original);
        const before = configSnapshot(config);
        const result = spawnSync(process.execPath, [fileURLToPath(new URL('./sanitize-claude-state.mjs', import.meta.url)), config], { encoding: 'utf8' });
        assert.equal(result.status, 2);
        assert.equal(result.stdout, '');
        assert.match(result.stderr, /^iGemini security sanitizer: IGEMINI_CONFIG_INVALID_JSON:/);
        assert.ok(result.stderr.includes(`file=${file}`));
        assert.ok(result.stderr.includes('action=startup-refused'));
        assert.equal(result.stderr.trimEnd().split('\n').length, 1);
        assert.equal(result.stderr.includes('CANARY'), false);
        assert.equal(result.stderr.includes(config), false);
        assert.deepEqual(configSnapshot(config), before);
      } finally { rmSync(dir, { recursive: true, force: true }); }
    }
  });
}

test('filesystem failures remain distinguishable from malformed JSON', () => {
  const dir = fixture();
  try {
    mkdirSync(path.join(dir, '.claude.json'));
    assert.throws(() => sanitizeClaudeState(dir), error => {
      assert.equal(error.code, 'EISDIR');
      return true;
    });
    mkdirSync(path.join(dir, 'settings.json'));
    assert.throws(() => ensureSessionRetention(dir), error => {
      assert.match(error.message, /non-regular/);
      assert.notEqual(error.code, 'IGEMINI_CONFIG_INVALID_JSON');
      return true;
    });
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('creates native retention settings in an isolated directory, and is idempotent', () => {
  const dir = fixture();
  try {
    const config = path.join(dir, 'isolated');
    const first = ensureSessionRetention(config);
    assert.equal(first.status, 'configured');
    assert.equal(first.backupPath, null);
    assert.deepEqual(JSON.parse(readFileSync(first.settingsPath, 'utf8')), { cleanupPeriodDays: 365000 });
    assert.equal(statSync(first.settingsPath).mode & 0o777, 0o600);
    assert.equal(statSync(config).mode & 0o777, 0o700);
    const mtime = statSync(first.settingsPath).mtimeMs;
    assert.equal(ensureSessionRetention(config).status, 'unchanged');
    assert.equal(statSync(first.settingsPath).mtimeMs, mtime);
    assert.deepEqual(readdirSync(config), ['settings.json']);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

for (const days of [undefined, 0, 1, 30, 99999, '30', null]) {
  test(`upgrades retention ${JSON.stringify(days)} without changing other settings or transcripts`, () => {
    const dir = fixture();
    try {
      const settingsPath = path.join(dir, 'settings.json');
      const settings = {
        ...(days === undefined ? {} : { cleanupPeriodDays: days }),
        permissions: { allow: ['Read'], deny: ['Bash(rm:*)'] },
        env: { EXAMPLE_NON_SECRET: 'keep' }, theme: 'dark'
      };
      // BOM comes from Windows PowerShell; backups preserve the exact original bytes.
      const original = '\uFEFF' + JSON.stringify(settings);
      writeFileSync(settingsPath, original, { mode: 0o644 });
      const sessionPath = path.join(dir, 'old-session.jsonl');
      writeFileSync(sessionPath, '{"message":"keep"}\n');
      const oldDate = new Date('2020-01-01T00:00:00Z');
      utimesSync(sessionPath, oldDate, oldDate);
      const result = ensureSessionRetention(dir);
      assert.deepEqual(JSON.parse(readFileSync(settingsPath, 'utf8')), { ...settings, cleanupPeriodDays: SESSION_RETENTION_DAYS });
      assert.equal(readFileSync(result.backupPath, 'utf8'), original);
      assert.equal(statSync(result.backupPath).mode & 0o777, 0o600);
      assert.equal(statSync(settingsPath).mode & 0o777, 0o600);
      assert.equal(readFileSync(sessionPath, 'utf8'), '{"message":"keep"}\n');
      assert.equal(statSync(sessionPath).mtimeMs, oldDate.getTime());
      const files = readdirSync(dir);
      ensureSessionRetention(dir);
      assert.deepEqual(readdirSync(dir), files);
    } finally { rmSync(dir, { recursive: true, force: true }); }
  });
}

test('does not shorten an existing longer retention policy', () => {
  const dir = fixture();
  try {
    const original = '{ "cleanupPeriodDays": 500000, "theme": "light" }\n';
    writeFileSync(path.join(dir, 'settings.json'), original);
    assert.equal(ensureSessionRetention(dir).status, 'unchanged');
    assert.equal(readFileSync(path.join(dir, 'settings.json'), 'utf8'), original);
    assert.deepEqual(readdirSync(dir), ['settings.json']);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

for (const original of ['{ "secret-placeholder": broken', 'null', '[]', '"text"']) {
  test('malformed/non-object settings fail closed without leaking contents or making backups', () => {
    const dir = fixture();
    try {
      writeFileSync(path.join(dir, 'settings.json'), original);
      assert.throws(() => ensureSessionRetention(dir), error => {
        assert.match(error.message, /refusing to rewrite/);
        assert.equal(error.message.includes('secret-placeholder'), false);
        return true;
      });
      assert.equal(readFileSync(path.join(dir, 'settings.json'), 'utf8'), original);
      assert.deepEqual(readdirSync(dir), ['settings.json']);
    } finally { rmSync(dir, { recursive: true, force: true }); }
  });
}

test('refuses global settings and indirect settings file targets', () => {
  assert.throws(() => ensureSessionRetention(path.join(os.homedir(), '.claude')), /global Claude configuration/);
  const dir = fixture();
  try {
    const config = path.join(dir, 'isolated'); mkdirSync(config);
    const target = path.join(dir, 'outside.json'); writeFileSync(target, '{}');
    symlinkSync(target, path.join(config, 'settings.json'));
    assert.throws(() => ensureSessionRetention(config), /non-regular/);
    assert.equal(readFileSync(target, 'utf8'), '{}');
    assert.deepEqual(readdirSync(config), ['settings.json']);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('retention is a positive integer with a valid native cutoff, not Infinity or disabled writes', () => {
  assert.ok(Number.isSafeInteger(SESSION_RETENTION_DAYS));
  assert.ok(SESSION_RETENTION_DAYS > 0);
  const cutoff = new Date(Date.parse('2026-08-31T00:00:00Z') - SESSION_RETENTION_DAYS * 86400000);
  assert.ok(Number.isFinite(cutoff.getTime()));
  assert.ok(cutoff < new Date('1970-01-01T00:00:00Z'));
});

test('startup CLI prepares retention even when the Claude state file does not exist', () => {
  const dir = fixture();
  try {
    const result = spawnSync(process.execPath, [fileURLToPath(new URL('./sanitize-claude-state.mjs', import.meta.url)), dir], { encoding: 'utf8' });
    assert.equal(result.status, 0, result.stderr);
    const output = JSON.parse(result.stdout);
    assert.equal(output.status, 'missing');
    assert.equal(output.retention.days, SESSION_RETENTION_DAYS);
    assert.equal(JSON.parse(readFileSync(path.join(dir, 'settings.json'), 'utf8')).cleanupPeriodDays, SESSION_RETENTION_DAYS);
  } finally { rmSync(dir, { recursive: true, force: true }); }
});

test('public desktop launchers and package pipelines include the shared preparation script', () => {
  const scripts = [
    '../macos/start-web.sh', '../macos/installer/src/start-web.sh', '../macos/installer/build-pkg.sh',
    '../windows/start-web.ps1', '../windows/installer/run-server.ps1', '../windows/installer/build-installer.ps1',
    '../linux/start-web.sh', '../linux/setup.sh'
  ];
  for (const file of scripts) {
    assert.match(readFileSync(new URL(file, import.meta.url), 'utf8'), /sanitize-claude-state\.mjs/, file);
  }
});
