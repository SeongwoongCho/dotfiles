#!/usr/bin/env node
// opencodex HUD for the Claude Code statusline.
//
// One line: model, effort, context use, the claude.ai login (the account that
// owns published artifacts), then the pooled quota of the opencodex accounts:
// one group for Claude and one for Codex. Each gauge is the mean percent used
// over that provider's accounts; `2/3 +16h` means 2 of 3 accounts can serve
// and the next one returns in 16 hours.
// Then:   the OMC HUD output, when chaining is turned on (off by default: it
//         repeats model, effort and context).
//
// The render path only reads local files. Quotas come from a cache that a
// detached `ocx account list --quota --json` refreshes when it is older than
// the TTL, so a render never waits on the proxy or the network.
//
// Optional config: <config dir>/hud/ocx-hud.config.json
//   { "ttlSec": 120, "chainOmc": false }
// Env overrides: OCX_HUD_TTL=<seconds>, OCX_HUD_OMC=0|1, NO_COLOR=1.

import { execFile, spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const SELF = fileURLToPath(import.meta.url);
const CONFIG_DIR = process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude');
const HUD_DIR = path.join(CONFIG_DIR, 'hud');
const CACHE = path.join(HUD_DIR, 'ocx-hud-cache.json');
const LOCK = `${CACHE}.lock`;
const OMC_HUD = path.join(HUD_DIR, 'omc-hud.mjs');

const WARN = 70; // percent: yellow from here
const CRIT = 90; // percent: red from here
const LOCK_SEC = 30; // one refresh at a time; a dead refresh frees the lock after this
const STALE_SEC = 600; // cache older than this is flagged in the output

function readJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    return null;
  }
}

const config = readJson(path.join(HUD_DIR, 'ocx-hud.config.json')) || {};
const TTL_SEC = Number(process.env.OCX_HUD_TTL) || config.ttlSec || 120;
const CHAIN_OMC = process.env.OCX_HUD_OMC
  ? process.env.OCX_HUD_OMC !== '0'
  : config.chainOmc === true;

// ---------- refresh (detached child: `ocx-hud.mjs --refresh`) ----------

function refresh() {
  execFile(
    'ocx',
    ['account', 'list', '--quota', '--json'],
    { timeout: 20000, maxBuffer: 8 << 20, cwd: HUD_DIR },
    (error, stdout) => {
      try {
        if (error) return;
        // The JSON document can be followed by trailing text.
        const data = JSON.parse(stdout.slice(0, stdout.lastIndexOf('}') + 1));
        const accounts = (data.accounts || []).map((a) => ({
          provider: a.provider,
          id: a.id,
          label: a.label,
          email: a.email,
          active: a.active === true,
          healthy: a.health === 'Healthy' && a.needsReauth !== true,
          paused: a.paused === true,
          nativeMain: a.slotKind === 'native-main',
          quotaUnavailable: a.quotaUnavailable === true,
          quota: a.quota || null,
        }));
        const tmp = `${CACHE}.${process.pid}.tmp`;
        fs.writeFileSync(tmp, JSON.stringify({ fetchedAt: Date.now(), accounts }), { mode: 0o600 });
        fs.renameSync(tmp, CACHE);
      } catch {
        // Keep the previous cache; the next render retries after the lock expires.
      } finally {
        fs.rmSync(LOCK, { force: true });
      }
    },
  );
}

function ageSec(file) {
  try {
    return (Date.now() - fs.statSync(file).mtimeMs) / 1000;
  } catch {
    return Infinity;
  }
}

function refreshIfDue() {
  if (ageSec(CACHE) < TTL_SEC || ageSec(LOCK) < LOCK_SEC) return;
  try {
    fs.writeFileSync(LOCK, String(process.pid));
    spawn(process.execPath, [SELF, '--refresh'], { detached: true, stdio: 'ignore' }).unref();
  } catch {
    // No refresh this render.
  }
}

// ---------- render ----------

const useColor = !process.env.NO_COLOR;
const paint = (code) => (text) => (useColor ? `\x1b[${code}m${text}\x1b[0m` : String(text));
const dim = paint('2');
const modelColor = paint('1;96'); // bold bright cyan
const cyan = paint('36');
const green = paint('32');
const yellow = paint('33');
const red = paint('31');
const SEP = dim(' | ');

function percent(value) {
  if (typeof value !== 'number') return dim('-');
  const rounded = Math.round(value);
  return (rounded >= CRIT ? red : rounded >= WARN ? yellow : green)(rounded);
}

// Reset stamps come in seconds (Codex) or milliseconds (Claude).
function countdown(resetAt) {
  if (typeof resetAt !== 'number') return '';
  const minutes = Math.round(((resetAt < 1e12 ? resetAt * 1000 : resetAt) - Date.now()) / 60000);
  if (minutes <= 0) return '';
  if (minutes < 60) return `${minutes}m`;
  if (minutes < 2880) return `${Math.round(minutes / 60)}h`;
  return `${Math.round(minutes / 1440)}d`;
}

const LEVELS = '▁▂▃▄▅▆▇█';

// One-cell gauge: the glyph height is the share used. The grey background
// fills the rest of the cell, so the full height (100%) stays visible.
function gauge(value) {
  const clamped = Math.max(0, Math.min(100, value));
  const glyph = LEVELS[Math.min(LEVELS.length - 1, Math.floor((clamped / 100) * LEVELS.length))];
  if (!useColor) return glyph;
  const fg = clamped >= CRIT ? 31 : clamped >= WARN ? 33 : 32;
  return `\x1b[${fg};48;5;240m${glyph}\x1b[0m`;
}

// Share of the pool that is used: the mean over the accounts that report the
// window. Every account counts the same, so this assumes equal plans.
function pooled(accounts, read) {
  const values = accounts.map((a) => read(a.quota || {})).filter((v) => typeof v === 'number');
  if (!values.length) return null;
  return values.reduce((sum, v) => sum + Math.min(v, 100), 0) / values.length;
}

// Reset time of the window that blocks the account, or null when it can serve.
function blockedUntil(account) {
  const q = account.quota || {};
  const windows = [
    [q.fiveHourPercent, q.fiveHourResetAt],
    [q.weeklyPercent, q.weeklyResetAt],
    ...(q.displayWindows || []).map((w) => [w.percent, w.resetAt]),
  ].filter(([value]) => typeof value === 'number' && value >= 100);
  if (!account.healthy || account.paused) return Infinity;
  if (!windows.length) return null;
  return Math.max(...windows.map(([, resetAt]) => (resetAt < 1e12 ? resetAt * 1000 : resetAt) || Infinity));
}

function poolText(title, accounts, windows) {
  const parts = [cyan(title)];
  for (const [name, read] of windows) {
    const value = pooled(accounts, read);
    if (value === null) continue;
    parts.push(`${name} ${gauge(value)} ${percent(value)}%`);
  }
  // Only said when part of the pool cannot serve: how many can, and when the next one returns.
  const blocked = accounts.map(blockedUntil).filter((until) => until !== null);
  if (blocked.length) {
    const usable = accounts.length - blocked.length;
    const next = countdown(Math.min(...blocked));
    const text = `${usable}/${accounts.length}${next ? ` +${next}` : ''}`;
    parts.push((usable === 0 ? red : yellow)(text));
  }
  return parts.join(' ');
}

function quotaLine() {
  const cache = readJson(CACHE);
  if (!cache) return dim('ocx: loading account quotas...');
  const group = (provider, title, windows) => {
    const accounts = cache.accounts.filter(
      (a) => a.provider === provider && !(a.nativeMain && !a.quota),
    );
    if (!accounts.length) return null;
    // Per-model weekly windows (e.g. Fable) follow the account-wide ones, named by model.
    const models = new Set(
      accounts.flatMap((a) => (a.quota?.displayWindows || []).map((w) => w.label)).filter(Boolean),
    );
    const modelWindows = [...models].map((label) => [
      label.toLowerCase(),
      (q) => (q.displayWindows || []).find((w) => w.label === label)?.percent,
    ]);
    return poolText(`${title}×${accounts.length}`, accounts, [...windows, ...modelWindows]);
  };
  const groups = [
    group('anthropic', 'claude', [['5h', (q) => q.fiveHourPercent], ['wk', (q) => q.weeklyPercent]]),
    group('openai', 'codex', [['wk', (q) => q.weeklyPercent]]),
  ].filter(Boolean);
  if (!groups.length) return dim('ocx: no accounts');
  const age = (Date.now() - cache.fetchedAt) / 1000;
  if (age > STALE_SEC) groups.push(yellow(`stale ${Math.round(age / 60)}m`));
  return groups.join(SEP);
}

function contextPercent(stdin) {
  const ctx = stdin.context_window;
  if (!ctx) return null;
  if (typeof ctx.used_percentage === 'number') return ctx.used_percentage;
  const usage = ctx.current_usage;
  if (!usage || !ctx.context_window_size) return null;
  const used =
    (usage.input_tokens || 0) +
    (usage.cache_creation_input_tokens || 0) +
    (usage.cache_read_input_tokens || 0);
  return (used / ctx.context_window_size) * 100;
}

function loginText() {
  // With CLAUDE_CONFIG_DIR set, .claude.json lives inside that directory.
  const file = process.env.CLAUDE_CONFIG_DIR
    ? path.join(CONFIG_DIR, '.claude.json')
    : path.join(os.homedir(), '.claude.json');
  const account = readJson(file)?.oauthAccount;
  if (!account?.emailAddress) return red('no-login');
  return account.emailAddress.split('@')[0];
}

// Short model name from what Claude Code reports.
//   claude-fable-5-2[1m]                     -> fable-5-2
//   ocx-claude-native--gpt-6.2-astra--fast   -> gpt-6.2-astra-fast
//   claude-ocx-anthropic--claude-fable-5-2   -> fable-5-2
//   claude-opus-4-8-oin, shown as "gpt-6.2-sol (native) · Fast" -> gpt-6.2-sol-fast
function modelName(model) {
  const id = model?.id || '';
  const display = model?.display_name || '';
  // opencodex route ids carry the real model after `<prefix>-<provider>--`.
  const routed = id.match(/^(?:ocx-claude|claude-ocx)-[^-]+--(.+)$/);
  let name = routed ? routed[1] : id || display;
  // Slot aliases (`claude-opus-4-8-xxx`) hide the model; the display name has it.
  if (!routed && /^claude-opus-4-8-[a-z0-9]{3}(--fast)?$/.test(id) && display) {
    name = display.replace(/\s*\([^)]*\)/g, '').replace(/\s*·\s*1M/i, '').replace(/\s*·\s*Fast/i, '-fast');
  }
  return name
    .replace(/--fast$/, '-fast')
    .replace(/\[.*\]$/, '')
    .replace(/^claude-/, '')
    .trim();
}

function sessionLine(stdin) {
  const parts = [];
  const model = modelName(stdin.model);
  const effort = stdin.effort?.level || process.env.CLAUDE_EFFORT;
  // `model (effort)`: the model is the brightest text on the line.
  const head = [model && modelColor(model), effort && `(${effort})`].filter(Boolean).join(' ');
  if (head) parts.push(head);
  const ctx = contextPercent(stdin);
  if (ctx !== null) parts.push(`ctx ${gauge(ctx)} ${percent(ctx)}%`);
  parts.push(loginText());
  return parts.join(SEP);
}

function render() {
  let raw = '';
  try {
    raw = fs.readFileSync(0, 'utf8');
  } catch {
    // No stdin: render with what the files give.
  }
  let stdin = {};
  try {
    stdin = JSON.parse(raw) || {};
  } catch {
    // Same.
  }

  refreshIfDue();

  const lines = [sessionLine(stdin) + SEP + quotaLine()];
  if (CHAIN_OMC && fs.existsSync(OMC_HUD)) {
    const omc = spawnSync(process.execPath, [OMC_HUD], { input: raw, encoding: 'utf8', timeout: 5000 });
    if (omc.stdout?.trim()) lines.push(omc.stdout.trimEnd());
  }
  process.stdout.write(`${lines.join('\n')}\n`);
}

if (process.argv.includes('--refresh')) refresh();
else render();
