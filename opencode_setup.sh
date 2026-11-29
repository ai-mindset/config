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

# --- Optional Inkling 2 Mini GGUF import on the server ---
# Requires the server's llama.cpp runtime with inkling2_loop support (we used
# b12613 + Vulkan). The stock Ollama 0.40.17 runtime could not load this GGUF.
if [[ $GEN_OPENCODE == true ]]; then
    echo ""
    read "REPLY?Prepare Inkling 2 Mini GGUF on server (up to 18 GB download)? [y/N]: "
    if [[ "$REPLY" =~ ^[Yy]$ ]]; then
        ssh -T server 'bash -s' <<'INKLING_SETUP'
set -euo pipefail
export OLLAMA_HOST=http://127.0.0.1:11434
curl --noproxy '*' --fail --silent --show-error --max-time 10 \
    "$OLLAMA_HOST/api/version" >/dev/null

if /usr/local/bin/ollama show inkling2-gguf >/dev/null 2>&1; then
    echo "Using existing inkling2-gguf model."
else
    inkling_stage=$(mktemp -d /var/tmp/inkling-gguf-import.XXXXXXXX)
    trap 'rm -rf -- "$inkling_stage"' EXIT
    cd "$inkling_stage"

    curl --fail --location --retry 3 \
        --output inkling2-q4_k_m.gguf \
        'https://huggingface.co/bartowski/thinkingmachines_Inkling-2-Mini-GGUF/resolve/76d57028717ed7c63f5e90de75234cae0bc9b360/thinkingmachines_Inkling-2-Mini-Q4_K_M.gguf'
    printf '%s  %s\n' \
        ed38ac618a24ee65142c27073783a80aa3b100546a21212d59690c9081945a9b \
        inkling2-q4_k_m.gguf | sha256sum --check

    cat > Modelfile <<'INKLING_MODELFILE'
FROM ./inkling2-q4_k_m.gguf
RENDERER inkling2
PARSER inkling2
PARAMETER num_ctx 8192
PARAMETER num_batch 256
PARAMETER num_gpu 99
PARAMETER stop "<|content_model_end_sampling|>"
INKLING_MODELFILE
    /usr/local/bin/ollama create inkling2-gguf -f Modelfile
fi

# Close stdin so the CLI cannot consume the remaining SSH script as a prompt.
/usr/local/bin/ollama run --think=false inkling2-gguf \
    "What is 2 + 2? Reply with the number only." </dev/null
/usr/local/bin/ollama ps
INKLING_SETUP
    fi
fi

# --- Fetch model list ---
MODELS=$(curl -s http://127.0.0.1:11434/v1/models)
if [[ -z "$MODELS" ]]; then
    MODELS=$(ssh server "curl -s http://127.0.0.1:11434/v1/models")
fi
if [[ -z "$MODELS" ]]; then
    echo "ERROR: Could not reach Ollama locally or via SSH tunnel." >&2
    exit 1
fi

# --- Model selection ---
if [[ $GEN_OPENCODE == true ]]; then
    echo ""
    echo "Model selection:"
    echo "  1) Use defaults (auto-detect from candidates list)"
    echo "  2) Choose manually"
    read "MODEL_CHOICE?Select [1-2]: "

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

    SELECTION=$(echo "$MODELS" | python3 -c "
import sys, json, re

try:
    data = json.load(sys.stdin)['data']
except Exception as e:
    print(f'ERROR: Failed to parse Ollama model list: {e}', file=sys.stderr)
    sys.exit(1)

ids = [m['id'] for m in data if 'embed' not in m['id'].lower()]

if not ids:
    print('ERROR: No non-embedding models found.', file=sys.stderr)
    sys.exit(1)

BUILD_CANDIDATES = ['qwen3.8:27b', 'inkling2-gguf:latest', 'nemotron-cascade-2:30b']
PLAN_CANDIDATES  = ['nemotron-3-super:latest', 'qwen3.5:122b', 'gpt-oss:120b', 'glm-4.7-flash:latest']

def sanitise(mid): return re.sub(r'[^a-zA-Z0-9]', '_', mid)
def pretty_name(mid): return re.sub(r'[_:\.\-]+', ' ', mid).title()

def pick_default(role, candidates, ids):
    for c in candidates:
        if c in ids:
            return c
    print(f'ERROR: No suitable {role} model found.', file=sys.stderr)
    print(f'  Expected one of: {chr(44).join(candidates)}', file=sys.stderr)
    print(f'  Available: {chr(44).join(ids)}', file=sys.stderr)
    return None

mode = sys.argv[1]
if mode == 'default':
    build_model = pick_default('build', BUILD_CANDIDATES, ids)
    plan_model  = pick_default('plan',  PLAN_CANDIDATES,  ids)
    if not build_model or not plan_model:
        sys.exit(1)
else:
    build_model = ids[int(sys.argv[2]) - 1]
    plan_model  = ids[int(sys.argv[3]) - 1]

# V2 applies sampling settings on models/variants, not on agents.
models = {
    sanitise(mid): {
        'modelID': mid,
        'name': pretty_name(mid),
        'capabilities': {'tools': True},
        'body': {'think': True},
        'variants': [{'id': 'zero-temperature', 'body': {'temperature': 0}}],
    }
    for mid in ids
}
model_entries = '\n'.join('            ' + line for line in json.dumps(models, indent=4).splitlines()[1:-1])
print(f'{model_entries}|||{sanitise(build_model)}|||{sanitise(plan_model)}')
" "$( [[ $MODEL_CHOICE == "2" ]] && echo manual || echo default )" \
  "$( [[ $MODEL_CHOICE == "2" ]] && echo $BUILD_IDX || echo 0 )" \
  "$( [[ $MODEL_CHOICE == "2" ]] && echo $PLAN_IDX  || echo 0 )")

    PYTHON_EXIT=$?
    if [[ $PYTHON_EXIT -ne 0 ]]; then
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
            "package": "aisdk:@ai-sdk/openai-compatible",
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
        { "action": "edit", "resource": "*", "effect": "ask" },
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
            "steps": 15,
            "permissions": [
                { "action": "shell", "resource": "git push *", "effect": "deny" }
            ]
        },
        "plan": {
            "model": "ollama/${PLAN_KEY}#zero-temperature",
            "mode": "primary",
            "description": "Read-only analysis and planning",
            "steps": 10,
            "permissions": [
                { "action": "edit", "resource": "*", "effect": "deny" },
                { "action": "shell", "resource": "*", "effect": "deny" },
                { "action": "shell", "resource": "grep *", "effect": "allow" },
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
