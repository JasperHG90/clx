<p align="center">
  <img src="assets/logo.png" alt="clx logo: a terminal prompt fanning out to three provider endpoints" width="200">
</p>

<h1 align="center">clx</h1>

<p align="center">
  Launch Claude Code against any provider by switching a profile —
  without touching your <code>~/.claude</code> setup.
</p>

<p align="center">
  <a href="https://github.com/JasperHG90/clx/actions/workflows/ci.yml"><img src="https://github.com/JasperHG90/clx/actions/workflows/ci.yml/badge.svg" alt="CI status"></a>
  <img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="MIT license">
  <img src="https://img.shields.io/badge/shell-bash-1f425f.svg" alt="Bash">
</p>

<p align="center">
  <img src="assets/demo.gif" alt="clx lists three provider profiles, then launches Claude Code on the one you pick" width="760">
</p>

## Why this exists

Claude Code reads its provider from a handful of `ANTHROPIC_*` environment
variables. Point it at the Anthropic API, a [Bifrost](https://github.com/maximhq/bifrost)
gateway, or a local Ollama-compatible endpoint, and each one wants a different
base URL, token, and model set.

Editing those vars by hand is fiddly and easy to get wrong. Worse, a stale
`ANTHROPIC_API_KEY` left in your shell can silently send traffic straight to
Anthropic, bypassing the gateway you meant to use.

`clx` keeps each provider as a named **profile** and launches Claude Code with
exactly that profile's vars — nothing inherited, nothing leaked. Your skills,
plugins, and MCP servers in `~/.claude` are never touched.

## Features

- **Switch providers with one word.** `clx bifrost` launches Claude Code on the
  `bifrost` profile. No env juggling.
- **Your `~/.claude` stays put.** Profiles only set `ANTHROPIC_*` vars; skills,
  plugins, and MCP servers are left alone.
- **No key leaks past the gateway.** `clx` unsets every inherited `ANTHROPIC_*`
  var — including `ANTHROPIC_API_KEY` — before applying a profile, so a stale
  direct-API key can't bypass your gateway.
- **Secrets stay out of the file.** A token can be a literal, a `$VAR`
  reference expanded from your environment at launch, or a command that
  prints a fresh token whenever the old one expires.
- **Interactive or scripted.** Pick from a menu, run the create/edit wizard, or
  name a profile directly for headless use.
- **Forward anything to `claude`.** `clx bifrost -- -v` passes `-v` straight
  through.
- **Locked-down config.** The config dir is `700`, the file `600`.

## Quick start

Install, then run:

```bash
curl -fsSL https://raw.githubusercontent.com/JasperHG90/clx/main/install.sh | bash
clx
```

The first run with no config walks you through a short wizard, writes your first
profile, and launches Claude Code on it.

## Installation

`clx` needs [`python3`](https://www.python.org/) 3.11+ (to read its TOML config)
and the [`claude`](https://docs.claude.com/en/docs/claude-code) CLI.

**Install script** (puts `clx` in `~/.local/bin`):

```bash
curl -fsSL https://raw.githubusercontent.com/JasperHG90/clx/main/install.sh | bash
```

If `~/.local/bin` is not on your `PATH`, add it:

```bash
echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc
```

**Pick the install directory** with `--to`:

```bash
curl -fsSL https://raw.githubusercontent.com/JasperHG90/clx/main/install.sh \
  | bash -s -- --to /usr/local/bin
```

**Or clone and install locally:**

```bash
git clone https://github.com/JasperHG90/clx.git
cd clx && ./install.sh
```

## How to use

```bash
clx                  # pick a profile, create one, or edit
clx bifrost          # launch with the `bifrost` profile
clx -n               # create a profile, then launch it
clx -e bifrost       # edit `bifrost`, then launch
clx -d bifrost       # delete `bifrost`, after confirmation
clx -l               # list profiles
clx bifrost -- -v    # forward `-v` to claude
```

### Create a profile

Run `clx -n` (or just `clx` with no profiles yet). The wizard fills in sensible
defaults; press Enter to accept each one. It writes the profile, then launches
Claude Code on it.

<p align="center">
  <img src="assets/wizard.gif" alt="The clx wizard prompts for a base URL, token, and model names, writes the profile, then launches Claude Code" width="760">
</p>

### Config format

Profiles live in `~/.clx/config.toml`, one table per provider:

```toml
[bifrost]
ANTHROPIC_BASE_URL = "http://localhost:8080/anthropic"
ANTHROPIC_AUTH_TOKEN = "$MY_BIFROST_TOKEN"   # expanded from env at launch
ANTHROPIC_DEFAULT_HAIKU_MODEL = "claude-haiku-4-5"
ANTHROPIC_DEFAULT_SONNET_MODEL = "claude-sonnet-5"
ANTHROPIC_DEFAULT_OPUS_MODEL = "claude-opus-4-8"
ANTHROPIC_DEFAULT_FABLE_MODEL = "claude-fable-5"
```

`ANTHROPIC_BASE_URL` is required, plus one of `ANTHROPIC_AUTH_TOKEN` or
`apiKeyHelper` (see below). The model fields are optional.

A value containing `$VAR` or `${VAR}` is expanded from your environment when
`clx` launches. An unset reference is an error, so a missing secret fails loudly
instead of launching against the wrong place.

### Keeping `/model` out of your other sessions

Claude Code saves a `/model` pick to `~/.claude/settings.json`, which every
claude session reads. So `clx` notes the `model` value there before it starts
claude and puts it back when claude exits. Only that key is touched. While a
clx session runs, the file can still show its model to other terminals; to
avoid that, set `model = "..."` in the profile instead of using `/model`.

Override the config location with `$CLX_CONFIG_FILE` or `$CLX_DIR`.

### Short-lived tokens

If your gateway issues tokens that expire, give the profile a command that
prints a fresh one instead of a fixed token:

```toml
[gateway]
ANTHROPIC_BASE_URL = "https://gateway.example.com/anthropic"
apiKeyHelper = "my-cli token print"
CLAUDE_CODE_API_KEY_HELPER_TTL_MS = "3600000"   # optional: rerun every hour
```

`clx` passes the command to Claude Code as its
[`apiKeyHelper`](https://docs.claude.com/en/docs/claude-code/settings) setting
(with `--settings`). Claude Code runs it at start and again when the token
expires or the gateway rejects it, so a long session keeps working. Set
`CLAUDE_CODE_API_KEY_HELPER_TTL_MS` to rerun it on a fixed schedule too.

A profile sets either `ANTHROPIC_AUTH_TOKEN` or `apiKeyHelper`, not both:
Claude Code prefers the fixed token, so the helper would never run. `clx` does
not expand `$VAR` inside `apiKeyHelper`; the shell that runs the command does.
In the wizard, answer `h` at the `Auth:` prompt.

### Why the gateway can't be bypassed

Every launch reads its provider from one profile, and `clx` clears the slate
before applying it:

```bash
unset ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY \
      ANTHROPIC_DEFAULT_HAIKU_MODEL ANTHROPIC_DEFAULT_SONNET_MODEL \
      ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_FABLE_MODEL \
      CLAUDE_CODE_API_KEY_HELPER_TTL_MS
```

The profile is the single source of truth for where traffic goes. Without this,
a leftover `ANTHROPIC_API_KEY` in your shell would let Claude Code reach
Anthropic directly and skip a gateway like Bifrost entirely.

## Contributing

Issues and pull requests are welcome at
[github.com/JasperHG90/clx](https://github.com/JasperHG90/clx).

Development uses [`uv`](https://github.com/astral-sh/uv) and
[`pre-commit`](https://pre-commit.com/):

```bash
uv run pytest                # run the test suite
pre-commit run --all-files   # shellcheck, ruff, and the rest
```

## Uninstall

```bash
rm -f ~/.local/bin/clx && rm -rf ~/.clx
```

## License

MIT. See [LICENSE](LICENSE).
