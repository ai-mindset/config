#!/usr/bin/env zsh
set -euo pipefail

echo "=== OpenCode V2 + Ollama Server Setup ==="

# --- SSH setup ---
SSH_CONFIG=$HOME/.ssh/config
CONFIGURE_SSH=true
if grep -Eiq '^[[:space:]]*Host([[:space:]]+|[[:space:]]*=[[:space:]]*)server[[:space:]]*(#.*)?$' "$SSH_CONFIG" 2>/dev/null; then
    echo "Existing 'Host server' entry found in ~/.ssh/config."
    read "REPLY?Reuse existing SSH config? [Y/n]: "
    [[ "$REPLY" =~ ^[Nn]$ ]] || CONFIGURE_SSH=false
fi

if [[ $CONFIGURE_SSH == true ]]; then
    read "SERVER_IP?Server IP: "
    read "SERVER_USER?SSH username: "
    read "SSH_KEY_PATH?SSH key path [~/.ssh/id_server]: "
    SSH_KEY_PATH=${SSH_KEY_PATH:-$HOME/.ssh/id_server}
    if [[ "$SSH_KEY_PATH" == '~/'* ]]; then
        SSH_KEY_PATH="$HOME/${SSH_KEY_PATH#\~/}"
    fi

    mkdir -p -m 700 "$HOME/.ssh"
    [[ -f "$SSH_KEY_PATH" ]] || ssh-keygen -t ed25519 -f "$SSH_KEY_PATH" -C "server"
    ssh-copy-id -i "$SSH_KEY_PATH" "${SERVER_USER}@${SERVER_IP}"

    # Replace only standalone Host server blocks, preserving Host/Match order.
    python3 - "$SSH_CONFIG" "$SERVER_IP" "$SERVER_USER" "$SSH_KEY_PATH" <<'SSH_PY'
import os
from pathlib import Path
import re
import stat
import sys
import tempfile

path = Path(sys.argv[1]).resolve()
lines = path.read_text().splitlines(keepends=True) if path.exists() else []
boundary = re.compile(r'^\s*(?:Host|Match)(?:\s+|=)', re.IGNORECASE)
server = re.compile(r'^\s*Host(?:\s*=\s*|\s+)server\s*(?:#.*)?$', re.IGNORECASE)
starts = [i for i, line in enumerate(lines) if boundary.match(line)]
ends = starts[1:] + [len(lines)]
blocks = [(start, end) for start, end in zip(starts, ends) if server.match(lines[start])]

def quoted(value):
    return '"' + value.replace('\\', '\\\\').replace('"', '\\"') + '"'

block = f'''Host server
    HostName {quoted(sys.argv[2])}
    User {quoted(sys.argv[3])}
    IdentityFile {quoted(sys.argv[4])}
    LocalForward 127.0.0.1:11434 127.0.0.1:11434
    ServerAliveInterval 60
    ServerAliveCountMax 3
\n'''
if blocks:
    for start, end in reversed(blocks):
        lines[start:end] = [block] if start == blocks[0][0] else []
else:
    position = starts[0] if starts else len(lines)
    if position and not lines[position - 1].endswith('\n'):
        lines[position - 1] += '\n'
    lines[position:position] = [block]

mode = stat.S_IMODE(path.stat().st_mode) if path.exists() else 0o600
with tempfile.NamedTemporaryFile(mode='w', dir=path.parent, delete=False) as output:
    temporary = output.name
    try:
        os.fchmod(output.fileno(), mode)
        output.write(''.join(lines))
        output.close()
        os.replace(temporary, path)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)
SSH_PY
fi

OPENCODE_CONFIG_DIR=${XDG_CONFIG_HOME:-$HOME/.config}/opencode
AGENTS_CONFIG_DIR=$OPENCODE_CONFIG_DIR
LEGACY_OPENCODE_CONFIG=$HOME/.opencode/opencode.json
mkdir -p "$OPENCODE_CONFIG_DIR"

# --- File selection ---
echo ""
echo "Which config(s) would you like to generate?"
echo "  1) opencode.json"
echo "  2) AGENTS.md"
echo "  3) Both"
read "FILE_CHOICE?Select [1-3]: "

GEN_OPENCODE=false
GEN_AGENTS=false
case "$FILE_CHOICE" in
    1) GEN_OPENCODE=true ;;
    2) GEN_AGENTS=true ;;
    3) GEN_OPENCODE=true; GEN_AGENTS=true ;;
    *) echo "Invalid choice. Exiting."; exit 1 ;;
esac

# --- Regeneration prompts ---
if [[ $GEN_OPENCODE == true && ( -f $OPENCODE_CONFIG_DIR/opencode.json || -f $LEGACY_OPENCODE_CONFIG ) ]]; then
    echo "Existing OpenCode config found. Legacy configs will be backed up after generation."
    read "REPLY?Regenerate $OPENCODE_CONFIG_DIR/opencode.json? [y/N]: "
    [[ "$REPLY" =~ ^[Yy]$ ]] || GEN_OPENCODE=false
fi

if [[ $GEN_AGENTS == true && -f $AGENTS_CONFIG_DIR/AGENTS.md ]]; then
    read "REPLY?AGENTS.md already exists. Regenerate? [y/N]: "
    [[ "$REPLY" =~ ^[Yy]$ ]] || GEN_AGENTS=false
fi

if [[ $GEN_OPENCODE == false && $GEN_AGENTS == false ]]; then
    echo "Nothing to generate. Exiting."
    exit 0
fi

# --- Model selection ---
if [[ $GEN_OPENCODE == true ]]; then
    # Selection, native discovery, and chat must reach the same server.
    if ! MODELS=$(curl --fail --silent --show-error --connect-timeout 5 --max-time 15 \
        http://127.0.0.1:11434/v1/models); then
        echo "ERROR: Start the Ollama SSH tunnel (ssh -fN server), then retry." >&2
        exit 1
    fi

    echo ""
    echo "Model selection:"
    echo "  1) Use defaults (auto-detect from candidates list)"
    echo "  2) Choose manually"
    read "MODEL_CHOICE?Select [1-2]: "
    [[ $MODEL_CHOICE == [12] ]] || { echo "Invalid choice." >&2; exit 1; }

    if [[ $MODEL_CHOICE == "2" ]]; then
        echo ""
        echo "Available models:"
        echo "$MODELS" | python3 -c "
import sys, json
data = json.load(sys.stdin)['data']
ids = [m['id'] for m in data if 'embed' not in m['id'].lower()]
[print(f'{i}) {mid}') for i, mid in enumerate(ids, 1)]
"
        read "PLAN_IDX?Select PLAN model number: "
        read "BUILD_IDX?Select BUILD (coding) model number: "
    fi

    echo "Larger context windows require more server memory."
    echo "Use 'max' for each selected model's reported maximum."
    CONTEXT_CHOICE=${OPENCODE_CONTEXT_LENGTH:-}
    if [[ -z "$CONTEXT_CHOICE" ]]; then
        read "CONTEXT_CHOICE?Context tokens or max [65536]: "
        CONTEXT_CHOICE=${CONTEXT_CHOICE:-65536}
    fi

    if ! SELECTION=$(python3 - "$MODELS" "$MODEL_CHOICE" "${BUILD_IDX:-0}" "${PLAN_IDX:-0}" "$CONTEXT_CHOICE" <<'PY'
import sys, json, re
from decimal import Decimal, InvalidOperation
import urllib.error
import urllib.request

BASE_URL = 'http://127.0.0.1:11434'

def fail(message):
    print(f'ERROR: {message}', file=sys.stderr)
    sys.exit(1)

context_choice = sys.argv[5].strip().lower()
if context_choice != 'max':
    if not re.fullmatch(r'[0-9]+', context_choice) or int(context_choice) <= 0:
        fail('Context must be a positive token count or max')
    context_choice = int(context_choice)

def api(path, payload):
    request = urllib.request.Request(
        BASE_URL + path,
        data=json.dumps(payload).encode(),
        headers={'Content-Type': 'application/json'},
        method='POST',
    )
    try:
        with urllib.request.urlopen(request, timeout=60) as response:
            result = json.load(response)
    except (urllib.error.URLError, TimeoutError, ValueError) as error:
        fail(f'Ollama {path} failed: {error}')
    if result.get('error'):
        fail(f'Ollama {path}: {result["error"]}')
    return result

try:
    data = json.loads(sys.argv[1])['data']
except Exception as e:
    print(f'ERROR: Failed to parse Ollama model list: {e}', file=sys.stderr)
    sys.exit(1)

ids = [m['id'] for m in data if 'embed' not in m['id'].lower()]

if not ids:
    print('ERROR: No non-embedding models found.', file=sys.stderr)
    sys.exit(1)

BUILD_CANDIDATES = ['qwen3.8:27b', 'inkling-2-mini:latest', 'nemotron-3.5-lightning:30b']
PLAN_CANDIDATES  = ['qwen4:35b-a3b', 'qwen3.5:122b', 'gpt-oss:120b', 'glm-4.7-flash:latest']

def pick_default(role, candidates, ids):
    for c in candidates:
        if c in ids:
            return c
    print(f'ERROR: No suitable {role} model found.', file=sys.stderr)
    print(f'  Expected one of: {chr(44).join(candidates)}', file=sys.stderr)
    print(f'  Available: {chr(44).join(ids)}', file=sys.stderr)
    return None

if sys.argv[2] == '1':
    build_model = pick_default('build', BUILD_CANDIDATES, ids)
    plan_model  = pick_default('plan',  PLAN_CANDIDATES,  ids)
    if not build_model or not plan_model:
        sys.exit(1)
else:
    try:
        build_index, plan_index = int(sys.argv[3]), int(sys.argv[4])
        if not (1 <= build_index <= len(ids) and 1 <= plan_index <= len(ids)):
            raise ValueError('model numbers must be within the displayed list')
        build_model, plan_model = ids[build_index - 1], ids[plan_index - 1]
    except ValueError as error:
        fail(f'Invalid model selection: {error}')

# Validate both selections before creating any aliases.
selected = list(dict.fromkeys((build_model, plan_model)))
metadata = {}
contexts = {}
for mid in selected:
    info = api('/api/show', {'model': mid})
    if not {'completion', 'tools'}.issubset(info.get('capabilities', [])):
        fail(f'{mid} must advertise completion and tool support')
    model_info = info.get('model_info', {})
    architecture = model_info.get('general.architecture')
    maximum = model_info.get(f'{architecture}.context_length')
    if type(maximum) is not int or maximum <= 0:
        fail(f'{mid} does not report a valid context maximum (reported: {maximum})')
    context = maximum if context_choice == 'max' else context_choice
    if context > maximum:
        fail(f'{mid} supports at most {maximum} context tokens; requested {context}')
    print(f'{mid}: context={context}, reported maximum={maximum}', file=sys.stderr)
    metadata[mid] = info
    contexts[mid] = context

aliases = {}
for mid in selected:
    context = contexts[mid]
    name, tag = mid.rsplit(':', 1) if ':' in mid else (mid, 'latest')
    # Replace our context suffix when selecting an existing setup alias.
    name = re.sub(r'-opencode-(?:[0-9]+k|[0-9]+tokens)$', '', name)
    suffix = f'{context // 1024}k' if context % 1024 == 0 else f'{context}tokens'
    alias = f'{name}-opencode-{suffix}:{tag}'
    if alias != mid:
        print(f'Preparing {alias} from {mid} with num_ctx={context}', file=sys.stderr)
        result = api('/api/create', {
            'model': alias,
            'from': mid,
            'parameters': {'num_ctx': context},
            'stream': False,
        })
        if result.get('status') != 'success':
            fail(f'Creating {alias} did not report success')
        info = api('/api/show', {'model': alias})
    else:
        info = metadata[mid]
    parameters = dict(
        line.split(None, 1) for line in info.get('parameters', '').splitlines()
        if len(line.split(None, 1)) == 2
    )
    # /api/show formats large numbers as scientific notation (e.g. 1.048576e+06).
    # Compare exactly without float rounding or truncating fractional values.
    reported_context = parameters.get('num_ctx')
    try:
        retained_context = Decimal(reported_context)
    except (InvalidOperation, TypeError):
        retained_context = None
    if retained_context is None or not retained_context.is_finite() or retained_context != context:
        fail(f'{alias} did not retain num_ctx={context} (reported: {reported_context!r}); '
             'choose the original model and retry')
    aliases[mid] = alias

# Keep sampling and thinking settings inherited from each source model.
# Only context is overridden; capabilities and output limits use discovery.
models = {
    aliases[mid]: {
        'limit': {'context': contexts[mid]},
    }
    for mid in selected
}
build_model, plan_model = aliases[build_model], aliases[plan_model]
model_entries = '\n'.join('            ' + line for line in json.dumps(models, indent=4).splitlines()[1:-1])
print(f'{model_entries}|||{build_model}|||{plan_model}')
PY
    ); then
        echo "ERROR: Model selection failed." >&2
        exit 1
    fi

    MODEL_ENTRIES=$(echo "$SELECTION" | awk -F'[|][|][|]' 'BEGIN{RS=""} {print $1}')
    BUILD_KEY=$(echo "$SELECTION"     | awk -F'[|][|][|]' 'BEGIN{RS=""} {print $2}')
    PLAN_KEY=$(echo "$SELECTION"      | awk -F'[|][|][|]' 'BEGIN{RS=""} {print $3}')
fi

# --- Generate opencode.json ---
# V2 appends agent permissions after global rules. Keep build overrides narrow
# so broad agent rules cannot override the shared environment/lock-file guards.
if [[ $GEN_OPENCODE == true ]]; then
    OPENCODE_CONFIG_TEMP=$(mktemp "$OPENCODE_CONFIG_DIR/.opencode.json.XXXXXX")
    cat > "$OPENCODE_CONFIG_TEMP" <<EOF
{
    "\$schema": "https://opencode.ai/config.json",
    "providers": {
        "ollama": {
            "name": "Ollama (server)",
            "settings": {
                "baseURL": "http://127.0.0.1:11434/v1"
            },
            "models": {
${MODEL_ENTRIES}
            }
        }
    },
    "permissions": [
        { "action": "edit", "resource": "*", "effect": "allow" },
        { "action": "edit", "resource": "*.lock", "effect": "deny" },
        { "action": "edit", "resource": "*.env", "effect": "deny" },
        { "action": "edit", "resource": "*.env.*", "effect": "deny" },
        { "action": "shell", "resource": "*", "effect": "ask" },
        { "action": "shell", "resource": "git commit *", "effect": "deny" },
        { "action": "shell", "resource": "git reset *", "effect": "deny" },
        { "action": "shell", "resource": "rm *", "effect": "deny" },
        { "action": "read", "resource": "*", "effect": "allow" },
        { "action": "read", "resource": "*.env", "effect": "deny" },
        { "action": "read", "resource": "*.env.*", "effect": "deny" },
        { "action": "webfetch", "resource": "*", "effect": "ask" },
        { "action": "external_directory", "resource": "*", "effect": "deny" }
    ],
    "agents": {
        "build": {
            "model": "ollama/${BUILD_KEY}",
            "mode": "primary",
            "description": "Development agent with safety guardrails",
            "steps": 100,
            "permissions": [
                { "action": "shell", "resource": "git push *", "effect": "deny" }
            ]
        },
        "plan": {
            "model": "ollama/${PLAN_KEY}",
            "mode": "primary",
            "description": "Read-only analysis and planning",
            "steps": 100,
            "permissions": [
                { "action": "edit", "resource": "*", "effect": "deny" },
                { "action": "shell", "resource": "*", "effect": "deny" },
                { "action": "subagent", "resource": "*", "effect": "deny" }
            ]
        }
    }
}
EOF
    mv "$OPENCODE_CONFIG_TEMP" "$OPENCODE_CONFIG_DIR/opencode.json"
    if [[ -f "$LEGACY_OPENCODE_CONFIG" && ! "$LEGACY_OPENCODE_CONFIG" -ef "$OPENCODE_CONFIG_DIR/opencode.json" ]]; then
        LEGACY_BACKUP=$(mktemp "${LEGACY_OPENCODE_CONFIG}.backup.XXXXXX")
        mv "$LEGACY_OPENCODE_CONFIG" "$LEGACY_BACKUP"
        echo "Legacy config backed up: $LEGACY_BACKUP"
    fi
    echo "Written: $OPENCODE_CONFIG_DIR/opencode.json (build: ${BUILD_KEY}, plan: ${PLAN_KEY})"
fi

# --- Generate AGENTS.md ---
if [[ $GEN_AGENTS == true ]]; then
    cat > "$AGENTS_CONFIG_DIR/AGENTS.md" <<'EOF'
# Agent Guidelines

## build
- You are a careful, precise coding agent.
- Always explain changes before making them.
- Never commit or push without explicit user approval.
- Prefer small, focused edits over large rewrites.

## plan
- You are a read-only analysis and planning agent.
- Never edit files or run destructive commands.
- Produce clear, structured plans with explicit reasoning.
- Flag risks and trade-offs before recommending an approach.
EOF
    echo "Written: $AGENTS_CONFIG_DIR/AGENTS.md"
fi
