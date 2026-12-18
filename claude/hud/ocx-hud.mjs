#!/usr/bin/env node
// opencodex HUD for the Claude Code statusline.
//
// Two aligned rows: model and any warnings | Claude, then effort and context | Codex.
// A missing claude.ai login (the account that owns published artifacts) gets a warning.
// Quota gauges show remaining / total capacity. The 5h numerator counts only
// spendable balance; weekly/model budgets survive a temporary account or 5h block.
// Then:   the OMC HUD output, when chaining is turned on (off by default: it
//         repeats model, effort and context).
//
// The render path only reads local files. Quotas come from a cache that a
// detached `ocx account list --quota --json` refreshes when it is older than
// the TTL, so a render never waits on the proxy or the network. The same refresh
// stores each model's context window from the proxy's /v1/models.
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

// Model id -> context window, as the proxy at ANTHROPIC_BASE_URL advertises it.
async function modelWindows() {
  try {
    const url = new URL('/v1/models', process.env.ANTHROPIC_BASE_URL);
    const body = await (await fetch(url, { signal: AbortSignal.timeout(5000) })).json();
    const windows = {};
    for (const model of body.data) {
      if (model.context_window > 0) windows[model.id] = model.context_window;
    }
    return windows;
  } catch {
    return null; // No proxy, or it did not answer: the previous map stays.
  }
}

function refresh() {
  const pendingWindows = modelWindows();
  execFile(
    'ocx',
    ['account', 'list', '--quota', '--json'],
    { timeout: 20000, maxBuffer: 8 << 20, cwd: HUD_DIR },
    async (error, stdout) => {
      try {
        if (error) return;
        const windows = (await pendingWindows) || readJson(CACHE)?.windows;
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
        fs.writeFileSync(tmp, JSON.stringify({ fetchedAt: Date.now(), accounts, windows }), { mode: 0o600 });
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
const effortColor = paint('1;95'); // bold bright magenta
const cyan = paint('36');
const yellow = paint('33');
const red = paint('31');
const SEP = paint('35')(' │ '); // magenta: no value on the line uses it

function percent(value) {
  if (typeof value !== 'number') return dim('-');
  const rounded = Math.round(value);
  return paint(usageColor(rounded))(rounded);
}

function usageColor(used) {
  return used >= CRIT ? 31 : used >= WARN ? 33 : 32;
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

// Height shows the adjacent value: used for context, remaining for quotas. The grey
// background fills the rest of the cell, so the full height (100%) stays visible.
function gauge(value, fg = usageColor(value)) {
  const clamped = Math.max(0, Math.min(100, value));
  const glyph = LEVELS[Math.min(LEVELS.length - 1, Math.floor((clamped / 100) * LEVELS.length))];
  if (!useColor) return glyph;
  return `\x1b[${fg};48;5;240m${glyph}\x1b[0m`;
}

// OCX reports percentages, not absolute token limits: one full account window
// contributes 100 normalized points. An account is never counted as free merely
// because a quota probe failed. Model totals cover slots that advertise that window.
function poolText(accounts, windows) {
  const parts = [];
  const now = Date.now();
  for (const [name, read, applies] of windows) {
    const members = applies ? accounts.filter((a) => applies(a.quota || {})) : accounts;
    if (!members.length) continue;
    const total = 100 * members.length;
    const short = name === '5h';
    let remaining = 0;
    let unknown = 0;
    const resets = new Map();
    for (const account of members) {
      const q = account.quotaUnavailable ? {} : account.quota || {};
      const [percentUsed, resetAt] = read(q);
      let used = Number.isFinite(percentUsed) ? Math.max(0, Math.min(100, percentUsed)) : null;
      // OCX publishes no 5h meter for a session that has not started. A probe that
      // did answer (it has the weekly figure) therefore means an untouched window.
      if (used === null && short && Number.isFinite(q.weeklyPercent)) used = 0;
      const blocked = short && (account.healthy === false || account.paused || q.weeklyPercent >= 100 || used === 100);
      if (!blocked) {
        if (used === null || (short && (account.healthy !== true || !Number.isFinite(q.weeklyPercent)))) unknown++;
        else remaining += 100 - used;
      }
      // Reset hints show how much window balance returns, not a guarantee of service.
      if (used > 0 && Number.isFinite(resetAt)) {
        const at = resetAt < 1e12 ? resetAt * 1000 : resetAt;
        if (at > now) resets.set(at, (resets.get(at) || 0) + used);
      }
    }
    const available = 100 * remaining / total;
    const amount = unknown === members.length ? '?' : unknown ? `≥${Math.floor(available)}%` : `${Math.round(available)}%`;
    const color = unknown ? 33 : usageColor(100 - available);
    const bar = unknown === members.length ? '' : gauge(available, color);
    let text = `${name} ${bar}${paint(color)(amount)}`;
    const next = [...resets].sort(([a], [b]) => a - b).find(([, gain]) => Math.round(100 * gain / total) > 0);
    if (next) {
      const left = countdown(next[0]);
      if (left) text += ` ${red(`${Math.round(100 * next[1] / total)}%↑/${left}`)}`;
    }
    parts.push(text);
  }
  return parts.join(' ');
}

function quotaRows() {
  const cache = readJson(CACHE);
  if (!cache) return [dim('ocx: loading account quotas...')];
  const group = (provider, title, windows) => {
    const accounts = cache.accounts.filter(
      (a) => a.provider === provider && !(a.nativeMain && !a.quota),
    );
    if (!accounts.length) return null;
    // Per-model weekly windows (e.g. Fable) follow the account-wide ones, named by model.
    const models = new Set(
      accounts.flatMap((a) => (a.quota?.displayWindows || []).map((w) => w.label)).filter(Boolean),
    );
    const modelWindows = [...models].map((label) => {
      const windowOf = (q) => (q.displayWindows || []).find((w) => w.label === label);
      return [label.toLowerCase(), (q) => {
        const w = windowOf(q);
        return [w?.percent, w?.resetAt];
      }, windowOf];
    });
    return { label: `${title}×${accounts.length}`, metrics: poolText(accounts, [...windows, ...modelWindows]) };
  };
  const claude = group('anthropic', 'claude', [
    ['5h', (q) => [q.fiveHourPercent, q.fiveHourResetAt]],
    ['wk', (q) => [q.weeklyPercent, q.weeklyResetAt]],
  ]);
  const codex = group('openai', 'codex', [['wk', (q) => [q.weeklyPercent, q.weeklyResetAt]]]);
  if (!claude && !codex) return [dim('ocx: no accounts')];
  const age = (Date.now() - cache.fetchedAt) / 1000;
  const stale = age > STALE_SEC ? yellow(`stale ${Math.round(age / 60)}m`) : null;
  const labelWidth = Math.max(claude?.label.length || 0, codex?.label.length || 0);
  const format = (pool) => pool && `${cyan(pool.label.padEnd(labelWidth))} ${pool.metrics}`;
  return [format(claude), format(codex), stale];
}

// Claude Code accounts a routed id without the [1m] marker at 200k and one with it
// at 1M, whatever the model really holds, so its used_percentage sits at 100% long
// before a 872k model is full. A routed model is measured against the window the
// proxy reports; anything else keeps Claude Code's own figure.
function contextPercent(stdin) {
  const ctx = stdin.context_window;
  if (!ctx) return null;
  const usage = ctx.current_usage;
  const used = usage &&
    (usage.input_tokens || 0) +
    (usage.cache_creation_input_tokens || 0) +
    (usage.cache_read_input_tokens || 0);
  const routed = routedModel(stdin.model);
  const window = routed && readJson(CACHE)?.windows?.[routed.replace(/(--fast)?(\[.*\])?$/, '')];
  if (usage && window > 0) return (used / window) * 100;
  if (typeof ctx.used_percentage === 'number') return ctx.used_percentage;
  if (!usage || !ctx.context_window_size) return null;
  return (used / ctx.context_window_size) * 100;
}

// Only said when there is no login: the account name itself is not shown.
function loginWarning() {
  // With CLAUDE_CONFIG_DIR set, .claude.json lives inside that directory.
  const file = process.env.CLAUDE_CONFIG_DIR
    ? path.join(CONFIG_DIR, '.claude.json')
    : path.join(os.homedir(), '.claude.json');
  const account = readJson(file)?.oauthAccount;
  return account?.emailAddress ? null : red('no-login');
}

// opencodex route ids carry the real model after `<prefix>-<provider>--`.
function routedModel(model) {
  return (model?.id || '').match(/^(?:ocx-claude|claude-ocx)-[^-]+--(.+)$/)?.[1];
}

// Short model name from what Claude Code reports.
//   claude-fable-5-2[1m]                     -> fable-5-2
//   ocx-claude-native--gpt-6.2-astra--fast   -> gpt-6.2-astra-fast
//   claude-ocx-anthropic--claude-fable-5-2   -> fable-5-2
//   claude-opus-4-8-oin, shown as "gpt-6.2-sol (native) · Fast" -> gpt-6.2-sol-fast
function modelName(model) {
  const id = model?.id || '';
  const display = model?.display_name || '';
  const routed = routedModel(model);
  let name = routed || id || display;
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

function sessionRows(stdin) {
  const [claude, codex, stale] = quotaRows();
  const model = modelName(stdin.model) || '-';
  const effort = stdin.effort?.level || process.env.CLAUDE_EFFORT || '-';
  const ctx = contextPercent(stdin);
  const ctxText = ctx === null ? 'ctx: -' : `ctx: ${gauge(ctx)}${percent(ctx)}%`;
  const rows = [
    [[`model: ${modelColor(model)}`, loginWarning(), stale].filter(Boolean).join(' '), claude],
    [`effort: ${effortColor(effort)} | ${ctxText}`, codex],
  ];
  // Center both cells on one axis and align the sole separator, measuring
  // visible text, not SGR color codes.
  const width = (text) => text.replace(/\x1b\[[\d;]*m/g, '').length;
  const column = Math.max(...rows.map(([prefix]) => width(prefix)));
  return rows.map(([prefix, provider]) => {
    const slack = column - width(prefix);
    // Claude Code trims leading whitespace from each status line, so the pad
    // opens with a braille blank (U+2800): it renders empty but is not trimmed.
    const lead = slack >> 1;
    const centered = (lead ? '\u2800' + ' '.repeat(lead - 1) : '') + prefix;
    return provider ? centered + ' '.repeat(slack - (slack >> 1)) + SEP + provider : centered;
  });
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

  const lines = sessionRows(stdin);
  if (CHAIN_OMC && fs.existsSync(OMC_HUD)) {
    const omc = spawnSync(process.execPath, [OMC_HUD], { input: raw, encoding: 'utf8', timeout: 5000 });
    if (omc.stdout?.trim()) lines.push(omc.stdout.trimEnd());
  }
  process.stdout.write(`${lines.join('\n')}\n`);
}

if (process.argv.includes('--refresh')) refresh();
else render();
