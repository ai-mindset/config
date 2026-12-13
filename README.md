# config

A set of utilities and configurations that make my life easier

## `opencode_setup.sh`

Set up OpenCode V2 to use an Ollama server over SSH. Requires Zsh, Python 3,
curl, and SSH.

Keep an SSH tunnel to Ollama at `127.0.0.1:11434` open during model selection
and use. If the `server` SSH host is already configured, start it with
`ssh -fN server`.

1. From this repository, run `zsh opencode_setup.sh`.
2. Choose `opencode.json` or both files. Confirm regeneration when prompted.
3. Select the Build and Plan models, then choose a context size:

| Context input | Result                             |
| ------------- | ---------------------------------- |
| Enter         | Keep the 65,536-token default      |
| `131072`      | Use 131,072 tokens for both models |
| `max`         | Use each model's reported maximum  |

Any positive token count is accepted if both models support it. Larger contexts
need more server memory; setup checks model support, not available memory.

To skip the context prompt, set the size when starting setup:

```sh
OPENCODE_CONTEXT_LENGTH=max zsh opencode_setup.sh
```

Setup creates model aliases such as `qwen3.8-opencode-128k:27b`, keeping Ollama
and OpenCode context limits aligned. Original models and old aliases remain
available. These aliases override the server context default.

After setup, select the new alias in OpenCode's `/models` picker. Once it loads,
run `ollama ps` on the server and check that `CONTEXT` matches your choice. To
change the size later, rerun setup and select the new alias.

Both files are saved in `~/.config/opencode/` (or `$XDG_CONFIG_HOME/opencode/`
when set). After generating `opencode.json`, setup moves any old
`~/.opencode/opencode.json` to a uniquely named backup so it cannot override
the new settings. Existing files require confirmation before regeneration.

Build allows ordinary edits and asks before running shell commands. Plan uses
native read/search tools; shell commands and delegation are disabled. Native
file reads of `.env` and `.env.*` are blocked, as are edits to those files and
`*.lock` files. Review shell commands before approving them, since file rules
do not restrict shell access.
Both agents use the selected Ollama model's saved sampling and thinking
defaults, with a 100-step limit. Setup changes only the model's context size.
Choose the original published model to inherit its packaged defaults; custom
models retain their own settings. For example, the published
[Qwen3.8](https://huggingface.co/Qwen/Qwen3.8-27B#best-practices) and
[Qwen4](https://huggingface.co/Qwen/Qwen4-35B-A3B#best-practices) thinking-mode
recommendations use temperature `1.0`, `top_p=0.95`, and `top_k=20`.

Regenerate `opencode.json` to remove an older zero-temperature variant. In an
existing OpenCode session, select the model again through `/models`.

**If you need to prompt `continue`:**

- After many tool calls, the agent may have reached its
  [100-step limit](https://opencode.ai/docs/agents/#steps). New user input
  resets it.
- If a response cuts off, check `finish_reason` (or Ollama's `done_reason`).
  `length` indicates a length limit; `stop` can mean the model ended its turn or
  hit a stop sequence.
- Check `ollama show --parameters <alias>` for a `num_predict` output limit, and
  check any output limit set by the client. Increasing context alone may not fix
  early stopping.

Run setup regression checks with `python3 -B -m unittest discover -s tests -v`.
Tests use temporary files and mocked SSH/Ollama calls.

## `ocr.sh`[^1]

Small shell script that extracts text from images using "llama 3.2". Requires
[ollama](https://ollama.com/) and
[llama3.2-vision](https://ollama.com/library/llama3.2-vision)

## `stt.sh`[^1]

Transcribe video or audio. Requires
[whisper-standalone-win](https://github.com/Purfview/whisper-standalone-win)

## `tts.sh`

Convert text to speech using voice models. Requires
[Piper TTS](https://github.com/rhasspy/piper) and optionally
[ffmpeg](https://ffmpeg.org/) for MP3 conversion.

## `todo.sh`

Create a simple to-do list. `.zshrc` already contains a simple function
([thanks to Chris Albon](https://bsky.app/profile/chrisalbon.com/post/3ld24aoq4ik2p))
that does a simpler form of what `todo.sh` can do. It's always a good idea to
[keep a work log](https://www.youtube.com/watch?v=HiF83i1OLOM).

## `cmdollama.sh`

Generate Unix commands using [ollama](https://ollama.com/) with
[granite3.1-dense:8b](https://www.ollama.com/library/granite3.1-dense). Inspired
by [llmpeg](https://github.com/jjcm/llmpeg)

## `.tmux.conf`

[tmux](https://github.com/tmux/tmux/wiki) colour configuration for Neovim
sessions. Save it under `$HOME`.

## `.zshrc`

[Zsh](https://www.zsh.org/) configuration with
[asdf](https://github.com/asdf-vm/asdf), [nvm](https://github.com/nvm-sh/nvm),
and [uv](https://docs.astral.sh/uv/) settings. Requires
[Oh My Zsh](https://ohmyz.sh/); [Glow](https://github.com/charmbracelet/glow) is
optional. The `yt-dlp` helpers require Node.js 22 or newer. Save it under
`$HOME`.

## `kitty.conf`

[kitty](https://sw.kovidgoyal.net/kitty/) terminal. Requires
[Fira Code](https://github.com/tonsky/FiraCode). It can be saved under
`$HOME/.config/kitty/` or `$HOME`

## Modelfile

Example of an [ollama](https://ollama.com/) model file for creating a coder
model based on quantised "Qwen 2.5 coder"
[qwen2.5-coder:14b-instruct-q4_K_M](https://ollama.com/library/qwen2.5-coder:14b-instruct-q4_K_M)

## `settings.json`

My settings for [Zed](https://zed.dev/) editor

## `.gitconfig`

Convenient configuration for git

---

[^1]:
    Note that small shell scripts could be converted to shell functions that can
    live under `.zshrc`
