#!/bin/bash
set -uo pipefail

#==================================================#
# opencodex (ocx) model routing
#
# Keeps model delegation on real Claude Code subagents instead of `codex exec`
# or `cursor-agent` shell-outs, and stops cursor from re-serving models a
# native provider already covers.
#
# Idempotent, and `ocx sync` silently drops custom models, so update.sh re-runs
# this after every sync.
#==================================================#

if ! command -v ocx >/dev/null 2>&1; then
    echo '[setup-ocx] ocx not installed, skipping'
    exit 0
fi

#==================================================#
# cursor models
#
# openai and anthropic are registered natively, so cursor's copies of those
# models only split the quota across two providers. What cursor alone serves --
# kimi, grok, glm, gemini, composer, muse -- is kept.
#==================================================#
CURSOR_MODELS="auto,auto-balance,auto-cost,auto-intelligence,claude-4-sonnet"
CURSOR_MODELS="$CURSOR_MODELS,composer-2.5,composer-2.5-fast"
CURSOR_MODELS="$CURSOR_MODELS,gemini-3-flash,gemini-3.1-pro,gemini-3.5-flash"
CURSOR_MODELS="$CURSOR_MODELS,gemini-3.6-flash,gemini-3.7-flash,gemini-3.8-flash"
CURSOR_MODELS="$CURSOR_MODELS,glm-5.2"
CURSOR_MODELS="$CURSOR_MODELS,gpt-5-mini,gpt-5.1,gpt-5.2,gpt-5.3-codex"
CURSOR_MODELS="$CURSOR_MODELS,gpt-5.4,gpt-5.4-mini,gpt-5.4-nano,gpt-5.5-extra"
CURSOR_MODELS="$CURSOR_MODELS,grok-4.5,grok-4.6,grok-4.7"
CURSOR_MODELS="$CURSOR_MODELS,kimi-k2.7-code,kimi-k3,muse-spark-1.3"

# cursor serves grok-4.7, but its model-list endpoint does not advertise it.
if ! ocx models list-custom 2>/dev/null | grep -q 'grok-4.7'; then
    echo '[setup-ocx] registering cursor/grok-4.7'
    ocx models add cursor grok-4.7 \
        --display-name 'Grok 4.7' \
        --context-window 500000 \
        --modalities text,image \
        --reasoning-efforts low,medium,high,xhigh \
        --default-reasoning-effort high >/dev/null || true
fi

ocx provider edit cursor --retain-models grok-4.7 >/dev/null || true
ocx models selected cursor --set "$CURSOR_MODELS" >/dev/null || true

#==================================================#
# Claude Code: no codex plugin
#
# codex@openai-codex answers "spawn a gpt subagent" with a Bash `codex exec` or
# `cursor-agent` shell-out, bypassing the Agent tool and ocx usage accounting.
#==================================================#
SETTINGS="$HOME/.claude/settings.json"
if [[ -f "$SETTINGS" ]] && command -v python3 >/dev/null 2>&1; then
    python3 - "$SETTINGS" <<'PY'
import json
import sys

path = sys.argv[1]
with open(path) as handle:
    settings = json.load(handle)

plugins = settings.setdefault("enabledPlugins", {})
if plugins.get("codex@openai-codex") is not False:
    plugins["codex@openai-codex"] = False
    with open(path, "w") as handle:
        json.dump(settings, handle, indent=2, ensure_ascii=False)
    print("[setup-ocx] disabled codex@openai-codex")
PY
fi

#==================================================#
# Claude Code: opencodex HUD on the statusline
#
# One line with model, effort, context use, the claude.ai login, and the pooled
# quota of the Claude and Codex accounts. The script is linked, not copied, so
# an edit in this repo is live at once. It replaces the OMC HUD, which repeats
# model, effort and context: set "chainOmc": true in
# ~/.claude/hud/ocx-hud.config.json to print that below it.
#==================================================#
DOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
if command -v python3 >/dev/null 2>&1; then
    mkdir -p "$CLAUDE_DIR/hud"
    ln -sf "$DOT_DIR/claude/hud/ocx-hud.mjs" "$CLAUDE_DIR/hud/ocx-hud.mjs"
    python3 - "$CLAUDE_DIR/settings.json" <<'PY'
import json
import os
import sys

path = sys.argv[1]
settings = {}
if os.path.exists(path):
    with open(path) as handle:
        settings = json.load(handle)

status_line = {
    "type": "command",
    "command": "node ${CLAUDE_CONFIG_DIR:-$HOME/.claude}/hud/ocx-hud.mjs",
    "refreshInterval": 10,
}
if settings.get("statusLine") != status_line:
    settings["statusLine"] = status_line
    with open(path, "w") as handle:
        json.dump(settings, handle, indent=2, ensure_ascii=False)
    print("[setup-ocx] statusline set to the opencodex HUD")
PY
fi

ocx sync >/dev/null || echo '[setup-ocx] ocx sync failed, catalog left as-is'

#==================================================#
# Claude Code: /model picker lineup
#
# modelPicker.replaceBuiltInOptions hides the built-in rows that duplicate the
# gateway's, but it hides gateway discovery too, so the lineup is a fixed list.
# Rebuild it from the proxy's model list here, or a model opencodex picks up
# later never reaches the picker. Left as-is when the proxy does not answer.
#==================================================#
if command -v python3 >/dev/null 2>&1 && command -v curl >/dev/null 2>&1; then
    OCX_PORT="$(ocx config get port 2>/dev/null)"
    OCX_TOKEN="${OCX_API_KEY:-$(cat "$HOME/.opencodex/ocxdash.token" 2>/dev/null)}"
    if [[ "$(ocx config get unauthenticatedLoopbackListener.enabled 2>/dev/null)" == "true" ]]; then
        OCX_PORT="$(ocx config get unauthenticatedLoopbackListener.port 2>/dev/null)"
    fi
    curl -s -m 5 -H "Authorization: Bearer $OCX_TOKEN" -H 'anthropic-version: 2023-06-01' \
        "http://127.0.0.1:${OCX_PORT}/v1/models?limit=1000" 2>/dev/null |
        python3 -c '
import json
import os
import sys

path = sys.argv[1]
try:
    models = json.load(sys.stdin)["data"]
    options = [{"model": m["id"], "label": m["display_name"]} for m in models]
except (ValueError, KeyError, TypeError):
    options = []
if not options or not os.path.exists(path):
    print("[setup-ocx] proxy model list unavailable, /model picker left as-is")
    sys.exit(0)

with open(path) as handle:
    settings = json.load(handle)

picker = {"replaceBuiltInOptions": True, "options": options}
if settings.get("modelPicker") != picker:
    settings["modelPicker"] = picker
    with open(path, "w") as handle:
        json.dump(settings, handle, indent=2, ensure_ascii=False)
    print("[setup-ocx] /model picker rebuilt: %d rows" % len(options))
' "$CLAUDE_DIR/settings.json"
fi
echo '[setup-ocx] done'
