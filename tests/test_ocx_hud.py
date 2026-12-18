"""Render the OCX status line against isolated provider snapshots."""

import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parents[1]
HUD = ROOT / 'claude/hud/ocx-hud.mjs'


def render(accounts, *, ctx=35, color=False, windows=None, usage=None,
           model='ocx-claude-native--gpt-6.2-astra--fast'):
    with tempfile.TemporaryDirectory() as tmp:
        config = Path(tmp)
        hud = config / 'hud'
        hud.mkdir()
        (hud / 'ocx-hud-cache.json').write_text(json.dumps({
            'fetchedAt': time.time_ns() // 1_000_000, 'accounts': accounts,
            **({'windows': windows} if windows else {}),
        }))
        (config / '.claude.json').write_text('{"oauthAccount":{"emailAddress":"fixture"}}')
        session = {'model': {'id': model}, 'effort': {'level': 'max'},
                   'context_window': {'used_percentage': ctx, 'current_usage': usage}}
        return subprocess.run(
            ['node', str(HUD)], input=json.dumps(session), text=True, check=True,
            capture_output=True, env={**os.environ, 'CLAUDE_CONFIG_DIR': tmp,
                                      'NO_COLOR': '' if color else '1', 'OCX_HUD_TTL': '3600',
                                      'OCX_HUD_OMC': '0'},
        ).stdout.splitlines()


class OcxHudSetupTests(unittest.TestCase):
    def test_setup_enables_periodic_refresh_for_an_existing_hud(self):
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / '.claude'
            config.mkdir()
            settings = config / 'settings.json'
            settings.write_text(json.dumps({'statusLine': {
                'type': 'command', 'command': 'node ${CLAUDE_CONFIG_DIR:-$HOME/.claude}/hud/ocx-hud.mjs',
            }}))
            ocx = Path(tmp) / 'ocx'
            ocx.write_text('#!/bin/sh\nexit 0\n')
            ocx.chmod(0o755)
            subprocess.run(['bash', str(ROOT / 'src/setup-ocx.sh')], check=True, capture_output=True,
                           env={**os.environ, 'HOME': tmp, 'CLAUDE_CONFIG_DIR': str(config),
                                'PATH': tmp + os.pathsep + os.environ['PATH']})
            self.assertEqual(json.loads(settings.read_text())['statusLine'].get('refreshInterval'), 10)


class OcxHudTests(unittest.TestCase):
    def test_cross_blocked_pool_has_no_usable_5h_but_still_has_weekly_and_fable_balance(self):
        now = time.time_ns() // 1_000_000
        soon, week = now + 2 * 3_600_000, now + 15 * 3_600_000
        accounts = [
            {'provider': 'anthropic', 'healthy': False, 'quota': None},
            {'provider': 'anthropic', 'healthy': True, 'quota': {
                'fiveHourPercent': 0, 'weeklyPercent': 100, 'weeklyResetAt': week,
                'displayWindows': [{'label': 'Fable', 'percent': 89, 'resetAt': week}]}},
            {'provider': 'anthropic', 'healthy': True, 'quota': {
                'fiveHourPercent': 100, 'fiveHourResetAt': soon, 'weeklyPercent': 50,
                'displayWindows': [{'label': 'Fable', 'percent': 51}]}},
        ]
        top, _ = render(accounts)
        self.assertIn('claude×3', top)
        self.assertIn('5h ▁0% 33%↑/2h', top)
        self.assertIn('wk ▂≥16% 33%↑/15h', top)
        self.assertIn('fable ▃30% 45%↑/15h', top)
        self.assertNotRegex(top, '중단|평균|wk [^ ]*100%')

    def test_sum_only_includes_usable_5h_balance_but_all_slots_count_towards_capacity(self):
        accounts = [
            {'provider': 'anthropic', 'healthy': True, 'quota': {'fiveHourPercent': 20, 'weeklyPercent': 45}},
            {'provider': 'anthropic', 'healthy': True, 'quota': {'fiveHourPercent': 40, 'weeklyPercent': 30}},
            {'provider': 'anthropic', 'healthy': True, 'paused': True,
             'quota': {'fiveHourPercent': 10, 'weeklyPercent': 0}},
            {'provider': 'anthropic', 'healthy': True, 'quota': {'fiveHourPercent': 0, 'weeklyPercent': 100}},
        ]
        top, _ = render(accounts)
        self.assertIn('5h ▃35%', top)

    def test_failed_probe_is_unknown_not_free_or_exhausted(self):
        top, _ = render([
            {'provider': 'anthropic', 'healthy': True, 'quotaUnavailable': True,
             'quota': {'fiveHourPercent': 0, 'weeklyPercent': 100}},
            {'provider': 'anthropic', 'healthy': True, 'quota': {'fiveHourPercent': 20, 'weeklyPercent': 50}},
        ])
        self.assertIn('5h ▄≥40%', top)
        self.assertIn('wk ▃≥25%', top)

    def test_inactive_5h_session_counts_as_untouched_balance(self):
        # OCX omits fiveHourPercent while no session is running on the account.
        top, _ = render([
            {'provider': 'anthropic', 'healthy': True, 'quota': {'fiveHourPercent': 20, 'weeklyPercent': 50}},
            {'provider': 'anthropic', 'healthy': True, 'quota': {'weeklyPercent': 70}},
            {'provider': 'anthropic', 'healthy': True, 'quota': {'weeklyPercent': 100}},
            {'provider': 'anthropic', 'healthy': False, 'quota': {'weeklyPercent': 10}},
        ])
        self.assertIn('5h ▄45%', top)

    def test_no_readings_does_not_render_zero_percent(self):
        top, _ = render([{'provider': 'anthropic', 'healthy': True, 'quotaUnavailable': True}])
        self.assertIn('5h ? wk ?', top)

    def test_effort_and_context_share_one_cell_with_aligned_provider_separators(self):
        accounts = [
            {'provider': 'openai', 'healthy': True, 'quota': {'weeklyPercent': 12}},
            {'provider': 'anthropic', 'healthy': True, 'quota': {'fiveHourPercent': 36, 'weeklyPercent': 50}},
        ]
        for ctx, color in [(9, False), (35, True), (100, False)]:
            with self.subTest(ctx=ctx, color=color):
                rows = render(accounts, ctx=ctx, color=color)
                if color:
                    self.assertIn('\x1b[35m │ ', rows[0])
                top, bottom = [re.sub(r'\x1b\[[\d;]*m', '', row) for row in rows]
                self.assertRegex(top, r'^[ \u2800]*model: gpt-6\.2-astra-fast +│ claude×1')
                self.assertRegex(bottom, rf'^[ \u2800]*effort: max \| ctx: .{ctx}% +│ codex×1')
                self.assertIn('wk █88%', bottom)
                self.assertEqual(top.count('│'), 1)
                self.assertEqual(bottom.count('│'), 1)
                self.assertEqual(top.index('│'), bottom.index('│'))
                cells = [row.split(' │ ')[0] for row in (top, bottom)]
                for cell in cells:
                    left = len(cell) - len(cell.lstrip(' \u2800'))
                    right = len(cell) - len(cell.rstrip())
                    self.assertIn(right - left, (0, 1))
                    # A plain leading space would be trimmed by Claude Code.
                    self.assertFalse(cell.startswith(' '))

    def test_context_is_measured_against_the_window_the_proxy_reports(self):
        # Claude Code accounts an unmarked routed id at 200k, so it reports 100%
        # long before a 872k model is full.
        windows = {'gpt-6.2-astra': 872000, 'claude-fable-5-2': 1000000}
        usage = {'input_tokens': 1000, 'cache_read_input_tokens': 400000,
                 'cache_creation_input_tokens': 35000, 'output_tokens': 900}
        for model, expected in [
            ('ocx-claude-native--gpt-6.2-astra--fast', 50),
            ('ocx-claude-native--gpt-6.2-astra[1m]', 50),
            ('ocx-claude-native--gpt-unlisted', 100),
            ('claude-fable-5-2[1m]', 100),
        ]:
            with self.subTest(model=model):
                _, bottom = render([], ctx=100, windows=windows, usage=usage, model=model)
                self.assertRegex(bottom, rf'^[ \u2800]*effort: max \| ctx: .{expected}%')
        _, bottom = render([], ctx=7, windows=windows)
        self.assertRegex(bottom, r'^[ \u2800]*effort: max \| ctx: .7%')

    def test_provider_names_and_first_window_labels_align_for_different_pool_sizes(self):
        for claude_count, codex_count in [(3, 3), (12, 1), (1, 100)]:
            with self.subTest(claude_count=claude_count, codex_count=codex_count):
                accounts = ([{'provider': 'anthropic', 'healthy': True,
                              'quota': {'fiveHourPercent': 20, 'weeklyPercent': 10}}] * claude_count
                            + [{'provider': 'openai', 'healthy': True,
                                'quota': {'weeklyPercent': 12}}] * codex_count)
                top, bottom = [re.sub(r'\x1b\[[\d;]*m', '', row) for row in render(accounts, color=True)]
                self.assertEqual(top.index('claude×'), bottom.index('codex×'))
                self.assertEqual(top.index('5h '), bottom.index('wk '))

    def test_codex_without_a_reported_short_window_stays_on_its_own_row(self):
        top, bottom = render([{'provider': 'openai', 'healthy': True, 'quota': {'weeklyPercent': 100}}])
        self.assertNotIn('codex×', top)
        self.assertIn('codex×1 wk ▁0%', bottom)
        self.assertNotIn('5h', bottom)
