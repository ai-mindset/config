#!/usr/bin/env zsh
set -euo pipefail

echo "=== OpenCode V2 + Ollama Server Setup ==="

# --- SSH setup ---
if grep -q "^Host server$" ~/.ssh/config 2>/dev/null; then
    echo "Existing 'Host server' entry found in ~/.ssh/config."
    read "REPLY?Reuse existing SSH config? [Y/n]: "
    if [[ "$REPLY" =~ ^[Nn]$ ]]; then
        read "SERVER_IP?Server IP: "
        read "SERVER_USER?SSH username: "
        read "SSH_KEY_PATH?SSH key path [~/.ssh/id_server]: "
        SSH_KEY_PATH=${SSH_KEY_PATH:-~/.ssh/id_server}

        [[ -f "$SSH_KEY_PATH" ]] || ssh-keygen -t ed25519 -f "$SSH_KEY_PATH" -C "server"
        ssh-copy-id -i "$SSH_KEY_PATH" "${SERVER_USER}@${SERVER_IP}"

        # Replace existing entry
        sed -i '' '/^Host server$/,/^Host /{ /^Host server$/d; /^Host /!d; }' ~/.ssh/config
        cat >> ~/.ssh/config <<EOF

Host server
    HostName ${SERVER_IP}
    User ${SERVER_USER}
    IdentityFile ${SSH_KEY_PATH}
    LocalForward 127.0.0.1:11434 127.0.0.1:11434
    ServerAliveInterval 60
    ServerAliveCountMax 3
EOF
    fi
else
    read "SERVER_IP?Server IP: "
    read "SERVER_USER?SSH username: "
    read "SSH_KEY_PATH?SSH key path [~/.ssh/id_server]: "
    SSH_KEY_PATH=${SSH_KEY_PATH:-~/.ssh/id_server}

    [[ -f "$SSH_KEY_PATH" ]] || ssh-keygen -t ed25519 -f "$SSH_KEY_PATH" -C "server"
    ssh-copy-id -i "$SSH_KEY_PATH" "${SERVER_USER}@${SERVER_IP}"

    cat >> ~/.ssh/config <<EOF

Host server
    HostName ${SERVER_IP}
    User ${SERVER_USER}
    IdentityFile ${SSH_KEY_PATH}
    LocalForward 127.0.0.1:11434 127.0.0.1:11434
    ServerAliveInterval 60
    ServerAliveCountMax 3
EOF
fi

OPENCODE_CONFIG_DIR=$HOME/.opencode
AGENTS_CONFIG_DIR=$HOME/.config/agents
mkdir -p "$OPENCODE_CONFIG_DIR"
mkdir -p "$AGENTS_CONFIG_DIR"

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
if [[ $GEN_OPENCODE == true && -f $OPENCODE_CONFIG_DIR/opencode.json ]]; then
    read "REPLY?opencode.json already exists. Regenerate? [y/N]: "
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
    echo "Selected models will be validated and given dedicated 65536-token aliases on Ollama."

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

    if ! SELECTION=$(python3 - "$MODELS" "$MODEL_CHOICE" "${BUILD_IDX:-0}" "${PLAN_IDX:-0}" <<'PY'
import sys, json
import urllib.error
import urllib.request

CONTEXT = 65536
BASE_URL = 'http://127.0.0.1:11434'

def fail(message):
    print(f'ERROR: {message}', file=sys.stderr)
    sys.exit(1)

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
for mid in selected:
    info = api('/api/show', {'model': mid})
    if not {'completion', 'tools'}.issubset(info.get('capabilities', [])):
        fail(f'{mid} must advertise completion and tool support')
    model_info = info.get('model_info', {})
    architecture = model_info.get('general.architecture')
    maximum = model_info.get(f'{architecture}.context_length')
    if not isinstance(maximum, int) or maximum < CONTEXT:
        fail(f'{mid} does not report support for {CONTEXT} tokens (reported: {maximum})')
    metadata[mid] = info

aliases = {}
for mid in selected:
    name, tag = mid.rsplit(':', 1) if ':' in mid else (mid, 'latest')
    alias = mid if name.endswith('-opencode-64k') else f'{name}-opencode-64k:{tag}'
    if alias != mid:
        print(f'Preparing {alias} from {mid} with num_ctx={CONTEXT}', file=sys.stderr)
        result = api('/api/create', {
            'model': alias,
            'from': mid,
            'parameters': {'num_ctx': CONTEXT},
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
    if parameters.get('num_ctx') != str(CONTEXT):
        fail(f'{alias} did not retain num_ctx={CONTEXT}; choose the original model and retry')
    aliases[mid] = alias

build_model, plan_model = aliases[build_model], aliases[plan_model]

# Overlay native discovery using real Ollama IDs. Capabilities and output
# limits come from discovery; context matches the verified alias parameter.
models = {
    mid: {
        'limit': {'context': CONTEXT},
        'variants': [{'id': 'zero-temperature', 'body': {'temperature': 0}}],
    }
    for mid in dict.fromkeys((build_model, plan_model))
}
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
    cat > "$OPENCODE_CONFIG_DIR/opencode.json" <<EOF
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
        { "action": "shell", "resource": "git status *", "effect": "allow" },
        { "action": "shell", "resource": "git diff *", "effect": "allow" },
        { "action": "shell", "resource": "git pull *", "effect": "allow" },
        { "action": "shell", "resource": "git commit *", "effect": "deny" },
        { "action": "shell", "resource": "git push *", "effect": "ask" },
        { "action": "shell", "resource": "git checkout *", "effect": "ask" },
        { "action": "shell", "resource": "git reset *", "effect": "deny" },
        { "action": "shell", "resource": "git rebase *", "effect": "ask" },
        { "action": "shell", "resource": "rm *", "effect": "deny" },
        { "action": "shell", "resource": "rm -rf", "effect": "deny" },
        { "action": "shell", "resource": "mv *", "effect": "ask" },
        { "action": "shell", "resource": "cp *", "effect": "ask" },
        { "action": "shell", "resource": "grep *", "effect": "allow" },
        { "action": "shell", "resource": "rg *", "effect": "allow" },
        { "action": "shell", "resource": "cat *", "effect": "allow" },
        { "action": "shell", "resource": "ls *", "effect": "allow" },
        { "action": "shell", "resource": "find *", "effect": "allow" },
        { "action": "shell", "resource": "head *", "effect": "allow" },
        { "action": "shell", "resource": "tail *", "effect": "allow" },
        { "action": "shell", "resource": "wc *", "effect": "allow" },
        { "action": "read", "resource": "*", "effect": "allow" },
        { "action": "read", "resource": "*.env", "effect": "deny" },
        { "action": "read", "resource": "*.env.*", "effect": "deny" },
        { "action": "webfetch", "resource": "*", "effect": "ask" },
        { "action": "external_directory", "resource": "*", "effect": "deny" }
    ],
    "agents": {
        "build": {
            "model": "ollama/${BUILD_KEY}#zero-temperature",
            "mode": "primary",
            "description": "Development agent with safety guardrails",
            "steps": 100,
            "permissions": [
                { "action": "shell", "resource": "git push *", "effect": "deny" }
            ]
        },
        "plan": {
            "model": "ollama/${PLAN_KEY}#zero-temperature",
            "mode": "primary",
            "description": "Read-only analysis and planning",
            "steps": 100,
            "permissions": [
                { "action": "edit", "resource": "*", "effect": "deny" },
                { "action": "shell", "resource": "*", "effect": "deny" },
                { "action": "shell", "resource": "grep *", "effect": "allow" },
                { "action": "shell", "resource": "rg *", "effect": "allow" },
                { "action": "shell", "resource": "cat *", "effect": "allow" },
                { "action": "shell", "resource": "ls *", "effect": "allow" },
                { "action": "shell", "resource": "find *", "effect": "allow" },
                { "action": "shell", "resource": "git status *", "effect": "allow" },
                { "action": "shell", "resource": "git diff *", "effect": "allow" },
                { "action": "shell", "resource": "git log *", "effect": "allow" }
            ]
        }
    }
}
EOF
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
