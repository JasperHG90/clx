# clx

Launch Claude Code against any provider (Anthropic, Bifrost, an
Ollama-compatible gateway) by switching an `ANTHROPIC_*` profile. Your
`~/.claude` skills, plugins, and MCP servers stay untouched.

## Install

    curl -fsSL https://raw.githubusercontent.com/JasperHG90/clx/main/install.sh | bash

This puts `clx` in `~/.local/bin`. Add it to `PATH` if it is not there:

    echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc

Pick the install directory with `--to`:

    curl -fsSL https://raw.githubusercontent.com/JasperHG90/clx/main/install.sh \
      | bash -s -- --to /usr/local/bin

Or clone and run locally:

    git clone https://github.com/JasperHG90/clx.git
    cd clx && ./install.sh

Requires `python3` 3.11+ and the `claude` CLI.

## Use

    clx                  # pick a profile, create one, or edit
    clx bifrost          # launch with the `bifrost` profile
    clx -n               # create a profile
    clx -e bifrost       # edit `bifrost`, then launch
    clx -l               # list profiles
    clx bifrost -- -v    # forward `-v` to claude

Profiles live in `~/.clx/config.toml`, one table per provider:

    [bifrost]
    ANTHROPIC_BASE_URL = "http://localhost:8080/anthropic"
    ANTHROPIC_AUTH_TOKEN = "$MY_BIFROST_TOKEN"   # expanded from env at launch
    ANTHROPIC_DEFAULT_HAIKU_MODEL = "claude-haiku-4-5"
    ANTHROPIC_DEFAULT_SONNET_MODEL = "claude-sonnet-5"
    ANTHROPIC_DEFAULT_OPUS_MODEL = "claude-opus-4-8"
    ANTHROPIC_DEFAULT_FABLE_MODEL = "claude-fable-5"

A token can be a literal or `$VAR`/`${VAR}`. The reference is expanded from your
environment when `clx` launches; an unset reference is an error. The first run
with no config walks you through a wizard. The config dir is `700`, the file
`600`.

`clx` unsets inherited `ANTHROPIC_*` vars, including `ANTHROPIC_API_KEY`, before
applying a profile, so a stale direct-API key cannot silently bypass your
gateway (for example Bifrost).

## Uninstall

    rm -f ~/.local/bin/clx && rm -rf ~/.clx

## License

MIT. See [LICENSE](LICENSE).