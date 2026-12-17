#!/usr/bin/env node

import {
  chmodSync,
  closeSync,
  copyFileSync,
  existsSync,
  fsyncSync,
  lstatSync,
  mkdirSync,
  openSync,
  readFileSync,
  realpathSync,
  renameSync,
  statSync,
  unlinkSync,
  writeFileSync,
} from 'node:fs';
import { randomUUID } from 'node:crypto';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

export const REMOTE_CONTROL_CACHE_KEYS = Object.freeze([
  'clientDataCache',
  'clientDataCacheSlots',
  'cachedGrowthBookFeatures',
  'cachedGrowthBookFeaturesAt',
  'cachedExperimentFeatures',
  'cachedExperimentData',
  'cachedDynamicConfigs',
]);

function safeTimestamp(now) {
  return now.toISOString().replace(/[:.]/g, '-');
}

const INVALID_CONFIG_JSON_CODE = 'IGEMINI_CONFIG_INVALID_JSON';

function invalidConfigJson(file) {
  // Callers supply a fixed basename, never a user path or parser message. A new
  // error deliberately drops the raw cause/stack: JSON.parse may quote secrets.
  return Object.assign(new Error(
    `${INVALID_CONFIG_JSON_CODE}: refusing to rewrite malformed Claude JSON (file=${file})`,
  ), { code: INVALID_CONFIG_JSON_CODE, file });
}

// Claude Code 2.1.220 requires a positive integer; neither 0 nor Infinity is valid.
// About 1000 years is native, effectively permanent retention, not disabled persistence.
export const SESSION_RETENTION_DAYS = 365000;

export function ensureSessionRetention(configDir, options = {}) {
  if (!configDir || typeof configDir !== 'string') {
    throw new TypeError('CLAUDE_CONFIG_DIR is required');
  }
  const directory = path.resolve(configDir);
  const globalDirectory = path.join(os.homedir(), '.claude');
  if (directory === globalDirectory || (existsSync(directory) && existsSync(globalDirectory) &&
      realpathSync(directory) === realpathSync(globalDirectory))) {
    throw new Error('refusing to change the global Claude configuration; use an isolated CLAUDE_CONFIG_DIR');
  }
  mkdirSync(directory, { recursive: true, mode: 0o700 });
  const settingsPath = path.join(directory, 'settings.json');
  const info = lstatSync(settingsPath, { throwIfNoEntry: false });
  if (info && !info.isFile()) {
    throw new Error(`refusing to rewrite non-regular Claude settings ${settingsPath}`);
  }
  const original = info ? readFileSync(settingsPath, 'utf8') : null;
  let settings = {};
  if (original !== null) {
    try {
      // PowerShell-produced JSON may have a UTF-8 BOM.
      settings = JSON.parse(original.replace(/^\uFEFF/, ''));
    } catch {
      throw invalidConfigJson('settings.json');
    }
    if (!settings || Array.isArray(settings) || typeof settings !== 'object') {
      throw new Error(`refusing to rewrite non-object Claude settings ${settingsPath}`);
    }
  }
  if (Number.isSafeInteger(settings.cleanupPeriodDays) && settings.cleanupPeriodDays >= SESSION_RETENTION_DAYS) {
    return { status: 'unchanged', settingsPath, days: settings.cleanupPeriodDays, backupPath: null };
  }

  const unique = `${safeTimestamp(options.now ?? new Date())}-${randomUUID()}`;
  const backupPath = original === null ? null : `${settingsPath}.igemini-retention-backup-${unique}`;
  const tempPath = `${settingsPath}.igemini-retention-tmp-${unique}`;
  const mode = info ? ((info.mode & 0o600) || 0o600) : 0o600;
  const payload = `${JSON.stringify({ ...settings, cleanupPeriodDays: SESSION_RETENTION_DAYS }, null, 2)}\n`;
  let descriptor;
  let tempCreated = false;
  try {
    if (backupPath) {
      descriptor = openSync(backupPath, 'wx', 0o600);
      writeFileSync(descriptor, original, 'utf8');
      fsyncSync(descriptor);
      closeSync(descriptor);
      descriptor = undefined;
    }
    descriptor = openSync(tempPath, 'wx', mode);
    tempCreated = true;
    writeFileSync(descriptor, payload, 'utf8');
    fsyncSync(descriptor);
    closeSync(descriptor);
    descriptor = undefined;
    // Detect an intervening editor before replacement. No background writer is started
    // here: all launchers run this before CloudCLI/Claude Code.
    const currentInfo = lstatSync(settingsPath, { throwIfNoEntry: false });
    if (original === null ? currentInfo !== undefined :
      (!currentInfo?.isFile() || currentInfo.ino !== info.ino || readFileSync(settingsPath, 'utf8') !== original)) {
      throw new Error(`Claude settings changed during preparation; retry safely: ${settingsPath}`);
    }
    renameSync(tempPath, settingsPath);
    tempCreated = false;
  } finally {
    if (descriptor !== undefined) closeSync(descriptor);
    if (tempCreated) { try { unlinkSync(tempPath); } catch {} }
  }
  return { status: 'configured', settingsPath, days: SESSION_RETENTION_DAYS, backupPath };
}

export function sanitizeClaudeState(configDir, options = {}) {
  if (!configDir || typeof configDir !== 'string') {
    throw new TypeError('CLAUDE_CONFIG_DIR is required');
  }

  const statePath = path.join(configDir, '.claude.json');
  if (!existsSync(statePath)) {
    return { status: 'missing', statePath, removedKeys: [], backupPath: null };
  }

  const original = readFileSync(statePath, 'utf8');
  let state;
  try {
    state = JSON.parse(original);
  } catch {
    throw invalidConfigJson('.claude.json');
  }
  if (state === null || Array.isArray(state) || typeof state !== 'object') {
    throw new Error(`refusing to rewrite non-object Claude state ${statePath}`);
  }

  const removedKeys = REMOTE_CONTROL_CACHE_KEYS.filter((key) =>
    Object.prototype.hasOwnProperty.call(state, key));
  if (removedKeys.length === 0) {
    return { status: 'clean', statePath, removedKeys, backupPath: null };
  }

  const now = options.now ?? new Date();
  const backupPath = `${statePath}.igemini-security-backup-${safeTimestamp(now)}-${process.pid}`;
  const tempPath = `${statePath}.igemini-security-tmp-${process.pid}`;
  const originalMode = statSync(statePath).mode & 0o777;
  const restrictedMode = (originalMode & 0o600) || 0o600;

  copyFileSync(statePath, backupPath);
  chmodSync(backupPath, 0o600);
  for (const key of removedKeys) delete state[key];

  const payload = `${JSON.stringify(state, null, 2)}\n`;
  let descriptor;
  try {
    descriptor = openSync(tempPath, 'wx', restrictedMode);
    writeFileSync(descriptor, payload, 'utf8');
    fsyncSync(descriptor);
    closeSync(descriptor);
    descriptor = undefined;
    renameSync(tempPath, statePath);
  } catch (error) {
    if (descriptor !== undefined) closeSync(descriptor);
    try { unlinkSync(tempPath); } catch {}
    throw error;
  }

  return { status: 'sanitized', statePath, removedKeys, backupPath };
}

function isMainModule() {
  if (!process.argv[1]) return false;
  return fileURLToPath(import.meta.url) === path.resolve(process.argv[1]);
}

if (isMainModule()) {
  try {
    const configDir = process.argv[2] || process.env.CLAUDE_CONFIG_DIR;
    const retention = ensureSessionRetention(configDir);
    const result = { ...sanitizeClaudeState(configDir), retention };
    process.stdout.write(`${JSON.stringify(result)}\n`);
  } catch (error) {
    const action = error.code === INVALID_CONFIG_JSON_CODE ? '; action=startup-refused' : '';
    process.stderr.write(`iGemini security sanitizer: ${error.message}${action}\n`);
    process.exitCode = 2;
  }
}
