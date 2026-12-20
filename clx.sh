#!/usr/bin/env bash
# clx — launch Claude Code with a provider profile from ~/.clx/config.toml.
#
# A profile sets the ANTHROPIC_* env vars that point Claude Code at a
# provider (Anthropic, Bifrost, an Ollama-compatible gateway, ...). Skills,
# plugins, and MCP servers in ~/.claude are unaffected.

set -euo pipefail

CLX_DIR="${CLX_DIR:-$HOME/.clx}"
CONFIG_FILE="${CLX_CONFIG_FILE:-$CLX_DIR/config.toml}"

PROFILE=""
NEW=0
EDIT=0
DELETE=0
LIST=0
CLAUDE_ARGS=()

usage() {
  cat <<EOF
Usage: clx [PROFILE] [options] [-- claude args...]

Launch Claude Code with a provider profile from $CONFIG_FILE.
A profile sets the ANTHROPIC_* env vars that point Claude Code at a
provider (Anthropic, Bifrost, an Ollama-compatible gateway, ...).
Skills, plugins, and MCP servers in ~/.claude are unaffected.

Options:
  -l, --list       List configured profiles and exit
  -n, --new        Run the create-profile wizard, then launch with it
  -e, --edit [P]   Edit profile P (or pick one) in the wizard, then launch
  -d, --delete [P] Delete profile P (or pick one), after confirmation
  -h, --help       Show this help

Behavior:
  clx               Interactive: pick a profile, create a new one, or edit
  clx bifrost       Launch with profile 'bifrost'
  clx -e bifrost    Edit profile 'bifrost' (pre-filled), then launch
  clx -e            Pick a profile to edit
  clx -d bifrost    Delete profile 'bifrost', after confirmation
  clx -d            Pick a profile to delete
  clx bifrost -- -v Forward '-v' to claude
  clx -- --flag     Pick a profile, forward --flag to claude

Config: $CONFIG_FILE  (override with \$CLX_CONFIG_FILE or \$CLX_DIR)
Format: TOML, one [profile] table per provider. Any UPPER_SNAKE key is
exported as an env var; any other key (apiKeyHelper, model, ...) is a Claude
Code setting, passed with --settings:

  [bifrost]
  ANTHROPIC_BASE_URL = "http://localhost:8080/anthropic"
  ANTHROPIC_AUTH_TOKEN = "\$MY_BIFROST_TOKEN"   # expanded from env at launch
  ANTHROPIC_DEFAULT_HAIKU_MODEL = "haiku"
  ANTHROPIC_DEFAULT_SONNET_MODEL = "sonnet"
  ANTHROPIC_DEFAULT_OPUS_MODEL = "opus"
  ANTHROPIC_DEFAULT_FABLE_MODEL = "fable"
  CLAUDE_CODE_AUTO_MODE_MODEL = "haiku"         # any env var works
  model = "sonnet"                              # any settings key works

A value containing \$VAR or \${VAR} is expanded from your environment at
launch; an unresolved reference is an error. ANTHROPIC_BASE_URL is
required; the model fields are optional.

Auth takes one of two forms. ANTHROPIC_AUTH_TOKEN is a fixed token.
apiKeyHelper is a shell command that prints a token; Claude Code runs it
at start and again when the token expires or is rejected, so short-lived
tokens refresh on their own:

  [gateway]
  ANTHROPIC_BASE_URL = "https://gateway.example.com/anthropic"
  apiKeyHelper = "my-cli token print"
  CLAUDE_CODE_API_KEY_HELPER_TTL_MS = "3600000"   # optional: rerun every hour

Set one of ANTHROPIC_AUTH_TOKEN or apiKeyHelper, not both. clx passes
apiKeyHelper to claude with --settings and does not expand \$VAR in it:
the shell that runs the command does.
EOF
}

need() {
  command -v "$1" >/dev/null 2>&1 \
    || { echo "clx: required command not found: $1" >&2; exit 1; }
}

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Refuse cleanly when there is no controlling terminal. The wizard and the
# profile menus read from /dev/tty; without one, every read fails and the
# script would crash with cryptic unbound-variable errors instead of a
# message. Direct `clx <profile>` does not call this — it launches headless.
require_tty() {
  if ! { : </dev/tty ; } 2>/dev/null; then
    echo "clx: this action needs an interactive terminal (no controlling tty)." >&2
    exit 1
  fi
}

ensure_config_dir() {
  mkdir -p "$CLX_DIR"
  chmod 700 "$CLX_DIR" 2>/dev/null || true
}
# Emit existing profile names, one per line. No output (exit 0) if the file
# is missing or has no profiles; exit 2 on a parse error.
profile_names() {
  CONFIG_FILE="$CONFIG_FILE" python3 <<'PY'
import os, sys
try:
    import tomllib
except ModuleNotFoundError:
    sys.stderr.write("clx: requires Python 3.11+ (tomllib) to read TOML\n")
    sys.exit(1)
path = os.environ["CONFIG_FILE"]
if not os.path.isfile(path):
    sys.exit(0)
try:
    with open(path, "rb") as f:
        data = tomllib.load(f)
except tomllib.TOMLDecodeError as e:
    sys.stderr.write(f"clx: failed to parse {path}: {e}\n")
    sys.exit(2)
for n in data:
    if isinstance(data[n], dict):
        print(n)
PY
}

list_profiles() {
  CONFIG_FILE="$CONFIG_FILE" python3 <<'PY'
import os, sys
try:
    import tomllib
except ModuleNotFoundError:
    sys.stderr.write("clx: requires Python 3.11+ (tomllib) to read TOML\n")
    sys.exit(1)
path = os.environ["CONFIG_FILE"]
if not os.path.isfile(path):
    print(f"clx: no config at {path}")
    sys.exit(0)
try:
    with open(path, "rb") as f:
        data = tomllib.load(f)
except tomllib.TOMLDecodeError as e:
    sys.stderr.write(f"clx: failed to parse {path}: {e}\n")
    sys.exit(2)
names = [n for n in data if isinstance(data[n], dict)]
if not names:
    print(f"clx: no profiles defined in {path}")
    sys.exit(0)
print(f"Profiles in {path}:")
for n in names:
    base = data[n].get("ANTHROPIC_BASE_URL", "")
    print(f"  [{n}]  {base}")
PY
}

# Emit `export KEY='value'` lines for a profile, expanding $VAR / ${VAR}
# from the environment. Exits non-zero with a message on any problem.
load_profile() {
  local name="$1"
  CONFIG_FILE="$CONFIG_FILE" PROFILE_NAME="$name" python3 <<'PY'
import os, sys, re
try:
    import tomllib
except ModuleNotFoundError:
    sys.stderr.write("clx: requires Python 3.11+ (tomllib) to read TOML\n")
    sys.exit(1)
path = os.environ["CONFIG_FILE"]
name = os.environ["PROFILE_NAME"]
import json
# Claude Code settings key, passed with --settings rather than as an env var.
HELPER = "apiKeyHelper"
# A key spelled like an env var (UPPER_SNAKE) is exported; any other key is a
# Claude Code settings key and goes into the --settings JSON.
# Env vars clx itself reads after loading, so they are exported in its shell.
SHELL_VARS = ("ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN")
def is_env(k):
    return re.fullmatch(r"[A-Z][A-Z0-9_]*", k) is not None
if not os.path.isfile(path):
    sys.stderr.write(f"clx: config file not found: {path}\n")
    sys.exit(1)
try:
    with open(path, "rb") as f:
        data = tomllib.load(f)
except tomllib.TOMLDecodeError as e:
    sys.stderr.write(f"clx: failed to parse {path}: {e}\n")
    sys.exit(2)
if name not in data:
    avail = ", ".join(sorted(k for k in data if isinstance(data[k], dict))) or "(none)"
    sys.stderr.write(f"clx: profile '{name}' not found. Available: {avail}\n")
    sys.exit(3)
sec = data[name]
if not isinstance(sec, dict):
    sys.stderr.write(f"clx: profile '{name}' is not a table\n")
    sys.exit(2)
def present(k):
    return k in sec and str(sec[k]).strip() != ""
if not present("ANTHROPIC_BASE_URL"):
    sys.stderr.write(f"clx: profile '{name}' is missing required field 'ANTHROPIC_BASE_URL'\n")
    sys.exit(2)
has_token, has_helper = present("ANTHROPIC_AUTH_TOKEN"), present(HELPER)
if has_token and has_helper:
    # Claude Code prefers ANTHROPIC_AUTH_TOKEN, so the helper would never run.
    sys.stderr.write(f"clx: profile '{name}' sets both ANTHROPIC_AUTH_TOKEN and {HELPER}; keep one\n")
    sys.exit(2)
if not has_token and not has_helper:
    sys.stderr.write(f"clx: profile '{name}' needs ANTHROPIC_AUTH_TOKEN or {HELPER}\n")
    sys.exit(2)
if present("CLAUDE_CODE_API_KEY_HELPER_TTL_MS") and not has_helper:
    sys.stderr.write(f"clx: profile '{name}' sets CLAUDE_CODE_API_KEY_HELPER_TTL_MS without {HELPER}\n")
    sys.exit(2)
def expand(val, key):
    def repl(m):
        var = m.group(1) or m.group(2)
        if var not in os.environ or os.environ[var] == "":
            sys.stderr.write(f"clx: profile '{name}' field '{key}' references ${var} which is not set\n")
            sys.exit(4)
        return os.environ[var]
    return re.sub(r'\$\{([A-Za-z_][A-Za-z0-9_]*)\}|\$([A-Za-z_][A-Za-z0-9_]*)', repl, val)
out = []
settings = {}
for k, raw in sec.items():
    if not is_env(k):
        # Not expanded: the shell that runs a command resolves its own $VARs.
        if not (isinstance(raw, str) and raw.strip() == ""):
            settings[k] = raw
        continue
    if isinstance(raw, (dict, list)):
        sys.stderr.write(f"clx: profile '{name}' field '{k}' is an env var and must be a string, number or boolean\n")
        sys.exit(2)
    if not present(k):
        continue
    sval = str(raw).lower() if isinstance(raw, bool) else str(raw)
    ev = expand(sval, k)
    if k == "CLAUDE_CODE_API_KEY_HELPER_TTL_MS":
        ev = ev.strip()
    esc = ev.replace("'", "'\\''")
    if k in SHELL_VARS:
        out.append(f"export {k}='{esc}'")
    else:
        # Handed to claude with `env`, never assigned in this shell, so a key
        # named like one of clx's own variables (PATH, UID, ...) cannot break it.
        out.append(f"CLX_ENV+=('{k}={esc}')")
if present("CLAUDE_CODE_API_KEY_HELPER_TTL_MS"):
    ttl = expand(str(sec["CLAUDE_CODE_API_KEY_HELPER_TTL_MS"]), "CLAUDE_CODE_API_KEY_HELPER_TTL_MS")
    if not re.fullmatch(r"[1-9][0-9]*", ttl.strip()):
        sys.stderr.write(f"clx: profile '{name}' field 'CLAUDE_CODE_API_KEY_HELPER_TTL_MS' must be a positive whole number of milliseconds\n")
        sys.exit(2)
if settings:
    try:
        js = json.dumps(settings)
    except TypeError as e:
        sys.stderr.write(f"clx: profile '{name}' has a settings value that is not plain data: {e}\n")
        sys.exit(2)
    esc = js.replace("'", "'\\''")
    out.append(f"CLX_SETTINGS_JSON='{esc}'")
sys.stdout.write("\n".join(out))
PY
}

# Append a [profile] section to the config file.
write_profile() {
  local name="$1" base="$2" token="$3" haiku="$4" sonnet="$5" opus="$6" fable="$7" \
        helper="$8" ttl="$9"
  ensure_config_dir
  CONFIG_FILE="$CONFIG_FILE" PROFILE_NAME="$name" \
  V_BASE_URL="$base" V_AUTH_TOKEN="$token" V_HAIKU="$haiku" V_SONNET="$sonnet" \
  V_OPUS="$opus" V_FABLE="$fable" V_HELPER="$helper" V_TTL="$ttl" python3 <<'PY'
import os
path = os.environ["CONFIG_FILE"]
name = os.environ["PROFILE_NAME"]
def esc(s):
    return (s.replace("\\", "\\\\")
             .replace('"', '\\"')
             .replace("\n", "\\n")
             .replace("\r", "\\r")
             .replace("\t", "\\t"))
fields = [
    ("ANTHROPIC_BASE_URL", os.environ["V_BASE_URL"]),
    ("ANTHROPIC_AUTH_TOKEN", os.environ["V_AUTH_TOKEN"]),
    ("ANTHROPIC_DEFAULT_HAIKU_MODEL", os.environ["V_HAIKU"]),
    ("ANTHROPIC_DEFAULT_SONNET_MODEL", os.environ["V_SONNET"]),
    ("ANTHROPIC_DEFAULT_OPUS_MODEL", os.environ["V_OPUS"]),
    ("ANTHROPIC_DEFAULT_FABLE_MODEL", os.environ["V_FABLE"]),
    ("apiKeyHelper", os.environ["V_HELPER"]),
    ("CLAUDE_CODE_API_KEY_HELPER_TTL_MS", os.environ["V_TTL"]),
]
lines = [f'["{esc(name)}"]']
for k, v in fields:
    if v != "":
        lines.append(f'{k} = "{esc(v)}"')
content = "\n".join(lines) + "\n"
need_sep = os.path.isfile(path) and os.path.getsize(path) > 0
with open(path, "a") as f:
    if need_sep:
        f.write("\n")
    f.write(content)
PY
  chmod 600 "$CONFIG_FILE" 2>/dev/null || true
}

has_profile() {
  local n
  [[ ${#PROFILE_NAMES[@]} -eq 0 ]] && return 1
  for n in "${PROFILE_NAMES[@]}"; do
    [[ "$n" == "$1" ]] && return 0
  done
  return 1
}

# Prompt for the profile fields, using $1..$8 as defaults (raw, may be empty):
# base, token, haiku, sonnet, opus, fable, helper, ttl. Sets globals BASE
# TOKEN HAIKU SONNET OPUS FABLE HELPER TTL. Auth is either a fixed token or an
# apiKeyHelper command; the one not chosen is left empty so the writers drop
# it. A non-empty token default is kept on Enter and is NEVER echoed.
prompt_fields() {
  local d_base="${1:-}" d_token="${2:-}" d_haiku="${3:-}" \
        d_sonnet="${4:-}" d_opus="${5:-}" d_fable="${6:-}" \
        d_helper="${7:-}" d_ttl="${8:-}" d_mode="t" mode
  # Init the globals we set via `read`. A failed read (no tty, EOF) would
  # otherwise leave them unset and trip `set -u` on the lines below.
  BASE="" TOKEN="" HAIKU="" SONNET="" OPUS="" FABLE="" HELPER="" TTL=""
  while :; do
    read -r -p "ANTHROPIC_BASE_URL [${d_base}]: " BASE </dev/tty
    BASE="$(trim "${BASE:-$d_base}")"
    [[ -n "$BASE" ]] && break
    echo "  base URL required" >&2
  done
  [[ -n "$d_helper" ]] && d_mode="h"
  while :; do
    mode=""
    read -r -p "Auth: (t) fixed token, (h) helper command that prints a token [${d_mode}]: " mode </dev/tty
    mode="$(trim "${mode:-$d_mode}")"
    case "$mode" in
      t|T) mode="t"; break ;;
      h|H) mode="h"; break ;;
    esac
    echo "  enter t or h" >&2
  done
  if [[ "$mode" == "h" ]]; then
    while :; do
      read -r -p "apiKeyHelper (shell command) [${d_helper}]: " HELPER </dev/tty
      HELPER="$(trim "${HELPER:-$d_helper}")"
      [[ -n "$HELPER" ]] && break
      echo "  command required" >&2
    done
    while :; do
      read -r -p "CLAUDE_CODE_API_KEY_HELPER_TTL_MS (optional) [${d_ttl}]: " TTL </dev/tty
      TTL="$(trim "${TTL:-$d_ttl}")"
      # Accept a $VAR reference too; load_profile checks its value at launch.
      [[ -z "$TTL" || "$TTL" =~ ^[1-9][0-9]*$ \
         || "$TTL" =~ ^\$\{?[A-Za-z_][A-Za-z0-9_]*\}?$ ]] && break
      echo "  use a positive whole number of milliseconds, or \$VAR" >&2
    done
    prompt_models "$d_haiku" "$d_sonnet" "$d_opus" "$d_fable"
    return
  fi
  if [[ -n "$d_token" ]]; then
    # -s: do not echo the typed token. The kept default is never shown either.
    # echo advances the line since -s also swallows the Enter newline. It must
    # go to stderr: create_profile echoes the profile NAME on stdout for capture
    # by $(...), so a stray stdout newline here would corrupt the captured name.
    read -rs -p "ANTHROPIC_AUTH_TOKEN (literal or \$VAR) [Enter to keep current]: " TOKEN </dev/tty
    echo >&2
    TOKEN="$(trim "$TOKEN")"
    [[ -z "$TOKEN" ]] && TOKEN="$d_token"
  else
    while :; do
      read -rs -p "ANTHROPIC_AUTH_TOKEN (literal or \$VAR): " TOKEN </dev/tty
      echo >&2
      TOKEN="$(trim "$TOKEN")"
      [[ -n "$TOKEN" ]] && break
      echo "  token required (use \$VAR to reference an env var)" >&2
    done
  fi
  prompt_models "$d_haiku" "$d_sonnet" "$d_opus" "$d_fable"
}

# Prompt for the four optional model names, using $1..$4 as defaults. Sets
# globals HAIKU SONNET OPUS FABLE.
prompt_models() {
  local d_haiku="$1" d_sonnet="$2" d_opus="$3" d_fable="$4"
  read -r -p "ANTHROPIC_DEFAULT_HAIKU_MODEL  [${d_haiku}]: " HAIKU </dev/tty
  HAIKU="$(trim "${HAIKU:-$d_haiku}")"
  read -r -p "ANTHROPIC_DEFAULT_SONNET_MODEL [${d_sonnet}]: " SONNET </dev/tty
  SONNET="$(trim "${SONNET:-$d_sonnet}")"
  read -r -p "ANTHROPIC_DEFAULT_OPUS_MODEL   [${d_opus}]: " OPUS </dev/tty
  OPUS="$(trim "${OPUS:-$d_opus}")"
  read -r -p "ANTHROPIC_DEFAULT_FABLE_MODEL  [${d_fable}]: " FABLE </dev/tty
  FABLE="$(trim "${FABLE:-$d_fable}")"
}

create_profile() {
  local default_name="${1:-}" name
  echo "" >&2
  echo "Create a new profile." >&2
  while :; do
    read -r -p "Profile name${default_name:+ [$default_name]}: " name </dev/tty
    name="$(trim "${name:-$default_name}")"
    if [[ -z "$name" ]]; then
      echo "  name required" >&2; continue
    fi
    if [[ ! "$name" =~ ^[A-Za-z0-9_-]+$ ]]; then
      echo "  use only letters, digits, underscore, dash" >&2; continue
    fi
    if [[ "$name" =~ ^[0-9]+$ ]]; then
      echo "  a purely-numeric name clashes with menu indices — add a letter" >&2; continue
    fi
    if has_profile "$name"; then
      echo "  '$name' already exists — choose another" >&2; continue
    fi
    break
  done
  prompt_fields "https://api.anthropic.com" "" \
                "claude-haiku-4-5" "claude-sonnet-5" "claude-opus-4-8" "claude-fable-5" \
                "" ""
  write_profile "$name" "$BASE" "$TOKEN" "$HAIKU" "$SONNET" "$OPUS" "$FABLE" \
                "$HELPER" "$TTL"
  echo "clx: wrote profile '$name' to $CONFIG_FILE" >&2
  echo "$name"
}

# Emit the raw (unexpanded) field values for a profile, NUL-delimited in
# fixed order: base, token, haiku, sonnet, opus, fable, helper, ttl. Used to
# pre-fill edit.
# NUL-delimited (not newline) so a value containing a newline cannot desync
# the reader in edit_profile; the reader uses `read -rd ''`.
read_profile_raw() {
  local name="$1"
  CONFIG_FILE="$CONFIG_FILE" PROFILE_NAME="$name" python3 <<'PY'
import os, sys
try:
    import tomllib
except ModuleNotFoundError:
    sys.stderr.write("clx: requires Python 3.11+ (tomllib) to read TOML\n")
    sys.exit(1)
path = os.environ["CONFIG_FILE"]
name = os.environ["PROFILE_NAME"]
ORDER = ("ANTHROPIC_BASE_URL", "ANTHROPIC_AUTH_TOKEN",
         "ANTHROPIC_DEFAULT_HAIKU_MODEL", "ANTHROPIC_DEFAULT_SONNET_MODEL",
         "ANTHROPIC_DEFAULT_OPUS_MODEL", "ANTHROPIC_DEFAULT_FABLE_MODEL",
         "apiKeyHelper", "CLAUDE_CODE_API_KEY_HELPER_TTL_MS")
if not os.path.isfile(path):
    sys.stderr.write(f"clx: config file not found: {path}\n")
    sys.exit(1)
try:
    with open(path, "rb") as f:
        data = tomllib.load(f)
except tomllib.TOMLDecodeError as e:
    sys.stderr.write(f"clx: failed to parse {path}: {e}\n")
    sys.exit(2)
if name not in data or not isinstance(data[name], dict):
    sys.stderr.write(f"clx: profile '{name}' not found\n")
    sys.exit(3)
sec = data[name]
for k in ORDER:
    sys.stdout.write(str(sec.get(k, "")) + "\0")
PY
}

# Surgically update one [profile] section: rewrite the known profile keys in
# place and leave every other line in the file (other sections,
# comments inside or outside this section, blank lines, unknown keys) alone.
rewrite_profile() {
  local name="$1" base="$2" token="$3" haiku="$4" sonnet="$5" opus="$6" fable="$7" \
        helper="$8" ttl="$9"
  CONFIG_FILE="$CONFIG_FILE" PROFILE_NAME="$name" \
  V_BASE_URL="$base" V_AUTH_TOKEN="$token" V_HAIKU="$haiku" V_SONNET="$sonnet" \
  V_OPUS="$opus" V_FABLE="$fable" V_HELPER="$helper" V_TTL="$ttl" python3 <<'PY'
import os, sys, re
path = os.environ["CONFIG_FILE"]
name = os.environ["PROFILE_NAME"]
def esc(s):
    # Escape for a TOML basic string. Backslash and quote first, then control
    # chars so a value containing a newline round-trips as "\n", not a raw
    # newline (which is illegal inside a basic string).
    return (s.replace("\\", "\\\\")
             .replace('"', '\\"')
             .replace("\n", "\\n")
             .replace("\r", "\\r")
             .replace("\t", "\\t"))
# Ordered so keys typed during this edit land in a stable position if appended.
ORDER = [
    ("ANTHROPIC_BASE_URL", os.environ["V_BASE_URL"]),
    ("ANTHROPIC_AUTH_TOKEN", os.environ["V_AUTH_TOKEN"]),
    ("ANTHROPIC_DEFAULT_HAIKU_MODEL", os.environ["V_HAIKU"]),
    ("ANTHROPIC_DEFAULT_SONNET_MODEL", os.environ["V_SONNET"]),
    ("ANTHROPIC_DEFAULT_OPUS_MODEL", os.environ["V_OPUS"]),
    ("ANTHROPIC_DEFAULT_FABLE_MODEL", os.environ["V_FABLE"]),
    ("apiKeyHelper", os.environ["V_HELPER"]),
    ("CLAUDE_CODE_API_KEY_HELPER_TTL_MS", os.environ["V_TTL"]),
]
known = dict(ORDER)
def header_name(line):
    s = line.strip()
    if "#" in s:
        s = s[:s.index("#")].strip()  # tolerate a trailing comment on the header
    if s.startswith("[") and s.endswith("]") and len(s) > 2:
        key = s[1:-1].strip()
        if len(key) >= 2 and key[0] == key[-1] and key[0] in ('"', "'"):
            key = key[1:-1]
        return key
    return None
def assign_key(line):
    m = re.match(r'^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=', line)
    return m.group(1) if m else None
with open(path, "r") as f:
    lines = f.read().splitlines()
start = None
for i, ln in enumerate(lines):
    if header_name(ln) == name:
        start = i
        break
if start is None:
    sys.stderr.write(f"clx: could not locate profile '{name}' in {path}\n")
    sys.exit(3)
end = len(lines)
for i in range(start + 1, len(lines)):
    if header_name(lines[i]) is not None:
        end = i
        break
# Rebuild the section: keep the header, then walk the existing body. Known
# keys are rewritten in place (dropped if the new value is empty); comments,
# blanks, and unknown keys are preserved verbatim. Known keys not already
# present are appended at the end.
new_body = [f'["{esc(name)}"]']
written = set()
for ln in lines[start + 1:end]:
    k = assign_key(ln)
    if k in known:
        v = known[k]
        if v != "":
            new_body.append(f'{k} = "{esc(v)}"')
        written.add(k)
    else:
        new_body.append(ln)
for k, v in ORDER:
    if k not in written and v != "":
        new_body.append(f'{k} = "{esc(v)}"')
result = lines[:start] + new_body + lines[end:]
with open(path, "w") as f:
    f.write("\n".join(result) + "\n")
PY
  chmod 600 "$CONFIG_FILE" 2>/dev/null || true
}

edit_profile() {
  local name="$1" d_base d_token d_haiku d_sonnet d_opus d_fable d_helper d_ttl
  if [[ ${#PROFILE_NAMES[@]} -eq 0 ]] || ! has_profile "$name"; then
    echo "clx: profile '$name' not found." >&2
    list_profiles >&2
    return 1
  fi
  # Read the NUL-delimited fields straight from the function. Not via $():
  # command substitution truncates at the first NUL. read -rd '' reads up to
  # each NUL, so a value containing a newline is preserved exactly.
  { IFS= read -rd '' d_base;   IFS= read -rd '' d_token;  IFS= read -rd '' d_haiku;
    IFS= read -rd '' d_sonnet; IFS= read -rd '' d_opus;   IFS= read -rd '' d_fable;
    IFS= read -rd '' d_helper; IFS= read -rd '' d_ttl; \
  } < <(read_profile_raw "$name")
  echo "" >&2
  echo "Edit profile '$name' (press Enter to keep current)." >&2
  prompt_fields "$d_base" "$d_token" "$d_haiku" "$d_sonnet" "$d_opus" "$d_fable" \
                "$d_helper" "$d_ttl"
  rewrite_profile "$name" "$BASE" "$TOKEN" "$HAIKU" "$SONNET" "$OPUS" "$FABLE" \
                  "$HELPER" "$TTL"
  echo "clx: updated profile '$name' in $CONFIG_FILE" >&2
}

# Confirm, then remove a [profile] section (its header, every line in its
# body, and one blank separator line before it, if present) from the config
# file. Refuses on anything but an explicit y/yes so a stray Enter never
# deletes a profile.
delete_profile() {
  local name="$1" confirm
  read -r -p "Delete profile '$name'? This can't be undone. [y/N]: " confirm </dev/tty
  confirm="$(trim "$confirm")"
  if [[ ! "$confirm" =~ ^[Yy]([Ee][Ss])?$ ]]; then
    echo "clx: cancelled — '$name' was not deleted." >&2
    return 1
  fi
  CONFIG_FILE="$CONFIG_FILE" PROFILE_NAME="$name" python3 <<'PY'
import os, sys
path = os.environ["CONFIG_FILE"]
name = os.environ["PROFILE_NAME"]
def header_name(line):
    s = line.strip()
    if "#" in s:
        s = s[:s.index("#")].strip()  # tolerate a trailing comment on the header
    if s.startswith("[") and s.endswith("]") and len(s) > 2:
        key = s[1:-1].strip()
        if len(key) >= 2 and key[0] == key[-1] and key[0] in ('"', "'"):
            key = key[1:-1]
        return key
    return None
with open(path, "r") as f:
    lines = f.read().splitlines()
start = None
for i, ln in enumerate(lines):
    if header_name(ln) == name:
        start = i
        break
if start is None:
    sys.stderr.write(f"clx: could not locate profile '{name}' in {path}\n")
    sys.exit(3)
def table_root(key):
    # First segment of a (possibly quoted) dotted table key.
    if key and key[0] in ('"', "'"):
        end = key.find(key[0], 1)
        return key[1:end] if end > 0 else key
    return key.split(".", 1)[0].strip()
# Drop the profile's own table and any nested tables ([name.sub], placed
# anywhere in the file), each with the blank line above it.
result = []
dropping = False
for ln in lines:
    h = header_name(ln)
    if h is not None:
        dropping = table_root(h) == name
        if dropping and result and result[-1].strip() == "":
            result.pop()
    if not dropping:
        result.append(ln)
text = ("\n".join(result) + "\n") if result else ""
with open(path, "w") as f:
    f.write(text)
PY
  chmod 600 "$CONFIG_FILE" 2>/dev/null || true
  echo "clx: deleted profile '$name' from $CONFIG_FILE" >&2
}

# List existing profiles and read a choice; echo the chosen name. No create
# option — used for picking a target to edit or delete. $1 is the verb shown
# in the prompt and the empty-list message (defaults to "edit").
pick_existing() {
  local verb="${1:-edit}" sel i n cap
  if [[ ${#PROFILE_NAMES[@]} -eq 0 ]]; then
    echo "clx: no profiles to $verb — use 'clx -n' to create one." >&2
    return 1
  fi
  cap="$(tr '[:lower:]' '[:upper:]' <<<"${verb:0:1}")${verb:1}"
  while :; do
    echo "" >&2
    echo "Profiles:" >&2
    i=1
    for n in "${PROFILE_NAMES[@]}"; do
      printf '  %2d) %s\n' "$i" "$n" >&2
      i=$((i+1))
    done
    read -r -p "$cap which: " sel </dev/tty
    sel="$(trim "$sel")"
    if [[ -z "$sel" ]]; then echo "  empty input" >&2; continue; fi
    if [[ "$sel" =~ ^[0-9]+$ ]]; then
      sel="${sel#"${sel%%[!0]*}"}"; sel="${sel:-0}"
      if (( sel >= 1 && sel <= ${#PROFILE_NAMES[@]} )); then
        echo "${PROFILE_NAMES[$((sel-1))]}"
        return
      fi
      echo "  out of range" >&2; continue
    fi
    if has_profile "$sel"; then echo "$sel"; return; fi
    echo "  no profile named '$sel'" >&2
  done
}

choose_profile() {
  local sel i n new_idx edit_idx delete_idx target names line
  if [[ ${#PROFILE_NAMES[@]} -eq 0 ]]; then
    create_profile
    return
  fi
  while :; do
    echo "" >&2
    echo "Available profiles:" >&2
    i=1
    for n in "${PROFILE_NAMES[@]}"; do
      printf '  %2d) %s\n' "$i" "$n" >&2
      i=$((i+1))
    done
    new_idx="$i"           # create
    edit_idx=$((i+1))      # edit
    delete_idx=$((i+2))    # delete
    printf '  %2d) create a new profile\n' "$new_idx" >&2
    printf '  %2d) edit an existing profile\n' "$edit_idx" >&2
    printf '  %2d) delete an existing profile\n' "$delete_idx" >&2
    read -r -p "Choose: " sel </dev/tty
    sel="$(trim "$sel")"
    if [[ -z "$sel" ]]; then echo "  empty input" >&2; continue; fi
    if [[ "$sel" =~ ^[0-9]+$ ]]; then
      # Strip leading zeros so (( )) reads decimal, not octal (avoids
      # "value too great for base" noise on input like 08/09).
      sel="${sel#"${sel%%[!0]*}"}"
      sel="${sel:-0}"
      if (( sel == new_idx )); then
        create_profile
        return
      elif (( sel == edit_idx )); then
        target="$(pick_existing edit)" || continue
        edit_profile "$target" || continue
        echo "$target"; return
      elif (( sel == delete_idx )); then
        target="$(pick_existing delete)" || continue
        delete_profile "$target" || continue
        # Refresh PROFILE_NAMES: the deleted name must not linger in the
        # menu or in has_profile lookups for the rest of this loop.
        names="$(profile_names)" || continue
        PROFILE_NAMES=()
        if [[ -n "$names" ]]; then
          while IFS= read -r line; do
            [[ -n "$line" ]] && PROFILE_NAMES+=("$line")
          done <<<"$names"
        fi
        if [[ ${#PROFILE_NAMES[@]} -eq 0 ]]; then
          create_profile
          return
        fi
        continue
      elif (( sel >= 1 && sel < new_idx )); then
        echo "${PROFILE_NAMES[$((sel-1))]}"
        return
      else
        echo "  out of range" >&2; continue
      fi
    fi
    if has_profile "$sel"; then
      echo "$sel"; return
    fi
    echo "  no profile named '$sel'" >&2
  done
}

# --- arg parsing ---------------------------------------------------------

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)    usage; exit 0 ;;
    -l|--list)    LIST=1; shift ;;
    -n|--new)     NEW=1; shift ;;
    -e|--edit)    EDIT=1; shift ;;
    -d|--delete)  DELETE=1; shift ;;
    --)           shift; CLAUDE_ARGS+=("$@"); break ;;
    -*)           echo "clx: unknown option: $1 (use -- to forward args to claude)" >&2; exit 1 ;;
    *)            PROFILE="$1"; shift
                   # Forward remaining args to claude, stripping a single
                   # leading "--" separator so `clx bifrost -- --flag` works.
                   [[ "${1:-}" == "--" ]] && shift
                   CLAUDE_ARGS+=("$@"); break ;;
  esac
done

need python3

if [[ "$LIST" -eq 1 ]]; then
  list_profiles
  exit 0
fi

# claude is needed for everything below (wizard + launch), but not for
# --list above. Check before profile resolution so a missing claude fails
# before the wizard writes a profile to disk.
need claude

# --- resolve profile -----------------------------------------------------

# The interactive branches (edit, new, or no profile given) read from
# /dev/tty; refuse cleanly if there is no controlling terminal. A direct
# `clx <profile>` skips this and launches headless.
if (( EDIT || NEW || DELETE )) || [[ -z "$PROFILE" ]]; then
  require_tty
fi

names="$(profile_names)" || exit $?
PROFILE_NAMES=()
if [[ -n "$names" ]]; then
  while IFS= read -r line; do
    [[ -n "$line" ]] && PROFILE_NAMES+=("$line")
  done <<<"$names"
fi

if [[ "$DELETE" -eq 1 ]]; then
  if [[ -z "$PROFILE" ]]; then
    PROFILE="$(pick_existing delete)" || exit $?
  elif ! has_profile "$PROFILE"; then
    echo "clx: profile '$PROFILE' not found." >&2
    list_profiles >&2
    exit 1
  fi
  delete_profile "$PROFILE" || exit $?
  exit 0
elif [[ "$EDIT" -eq 1 ]]; then
  if [[ -z "$PROFILE" ]]; then
    PROFILE="$(pick_existing edit)" || exit $?
  fi
  edit_profile "$PROFILE" || exit $?
elif [[ "$NEW" -eq 1 ]]; then
  PROFILE="$(create_profile "${PROFILE:-}")"
elif [[ -n "$PROFILE" ]]; then
  if ! has_profile "$PROFILE"; then
    echo "clx: profile '$PROFILE' not found." >&2
    list_profiles >&2
    exit 1
  fi
elif [[ ${#PROFILE_NAMES[@]} -eq 0 ]]; then
  echo "clx: no profiles found at $CONFIG_FILE — let's create one." >&2
  PROFILE="$(create_profile)"
else
  PROFILE="$(choose_profile)"
fi

# --- load + launch -------------------------------------------------------

profile_env="$(load_profile "$PROFILE")" || exit $?
# Start from a clean slate so the profile — not inherited env — is authoritative.
# ANTHROPIC_API_KEY is unset too: a stale direct-API key would otherwise let
# Claude Code bypass the profile's gateway (e.g. Bifrost) and hit Anthropic.
unset ANTHROPIC_BASE_URL ANTHROPIC_AUTH_TOKEN ANTHROPIC_API_KEY \
      ANTHROPIC_DEFAULT_HAIKU_MODEL ANTHROPIC_DEFAULT_SONNET_MODEL \
      ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_FABLE_MODEL \
      CLAUDE_CODE_API_KEY_HELPER_TTL_MS
# load_profile sets CLX_SETTINGS_JSON (not exported) when the profile has
# Claude Code settings keys (apiKeyHelper, model, ...). They go to claude
# with --settings.
CLX_SETTINGS_JSON=""
CLX_ENV=()
eval "$profile_env"
if [[ -n "$CLX_SETTINGS_JSON" ]]; then
  # claude keeps only one --settings, so a forwarded one would drop the profile's.
  for a in ${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"}; do
    if [[ "$a" == --settings || "$a" == --settings=* ]]; then
      echo "clx: profile '$PROFILE' has settings keys, which clx passes with --settings;" \
           "put them in your settings file instead, or drop --settings" >&2
      exit 2
    fi
  done
  CLAUDE_ARGS=(--settings "$CLX_SETTINGS_JSON" ${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"})
fi

TOKEN_LOG="<unset>"
if [[ -n "${ANTHROPIC_AUTH_TOKEN:-}" ]]; then
  if (( ${#ANTHROPIC_AUTH_TOKEN} > 8 )); then
    TOKEN_LOG="${ANTHROPIC_AUTH_TOKEN:0:4}…"
  else
    TOKEN_LOG="<set>"
  fi
elif [[ -n "$CLX_SETTINGS_JSON" ]]; then
  TOKEN_LOG="apiKeyHelper"
fi
echo "clx: profile=$PROFILE  base=${ANTHROPIC_BASE_URL:-<unset>}  auth=$TOKEN_LOG" >&2

# Claude Code's /model saves its pick to the shared user settings file, so a
# model chosen in this session (say a local gateway model) would break every
# other claude session. Snapshot the user-level `model` now and put it back
# when claude exits. Only that one key is touched.
CLAUDE_SETTINGS_FILE="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/settings.json"

# Print the `model` value in the user settings file as JSON, or nothing if the
# file or the key is missing. Exit non-zero if the file is not valid JSON.
read_user_model() {
  SETTINGS_FILE="$CLAUDE_SETTINGS_FILE" python3 <<'PY'
import json, os, sys
path = os.environ["SETTINGS_FILE"]
if not os.path.isfile(path):
    sys.exit(0)
try:
    with open(path) as f:
        data = json.load(f)
except ValueError:
    sys.exit(1)
if isinstance(data, dict) and "model" in data:
    sys.stdout.write(json.dumps(data["model"]))
PY
}

# Set the user-level `model` back to the JSON in $1 (empty means remove it),
# but only when it differs from now. Leaves every other key as claude wrote it.
restore_user_model() {
  SETTINGS_FILE="$CLAUDE_SETTINGS_FILE" WANT="$1" python3 <<'PY'
import json, os, sys
path = os.environ["SETTINGS_FILE"]
want = os.environ["WANT"]
if not os.path.isfile(path):
    sys.exit(0)
try:
    with open(path) as f:
        data = json.load(f)
except ValueError:
    sys.exit(0)
if not isinstance(data, dict):
    sys.exit(0)
has = "model" in data
if want == "":
    if not has:
        sys.exit(0)
    del data["model"]
else:
    value = json.loads(want)
    if has and data["model"] == value:
        sys.exit(0)
    data["model"] = value
tmp = path + ".clx-tmp"
with open(tmp, "w") as f:
    json.dump(data, f, indent=2)
    f.write("\n")
os.replace(tmp, path)
sys.stderr.write("clx: restored the model in " + path + "\n")
PY
}

if SAVED_MODEL="$(read_user_model)"; then
  # claude runs as a child so this shell can restore the model after it exits.
  # `:` handlers (not ignore) keep Ctrl-C reaching claude and still let us run
  # the restore afterwards.
  trap ':' INT TERM HUP
  rc=0
  env ${CLX_ENV[@]+"${CLX_ENV[@]}"} claude ${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"} || rc=$?
  restore_user_model "$SAVED_MODEL" || true
  exit "$rc"
fi
# Settings file is unreadable JSON: do not touch it, just launch.
exec env ${CLX_ENV[@]+"${CLX_ENV[@]}"} claude ${CLAUDE_ARGS[@]+"${CLAUDE_ARGS[@]}"}
