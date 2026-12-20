#!/usr/bin/env python3
"""Regression tests for clx.sh.

Standalone (stdlib only). Run:  python3 tests/test_clx.py

Covers the edit path the adversarial review poked at:
  - the no-tty gate refuses cleanly (not a crash)
  - an edit that keeps every default preserves within-section comments,
    unknown fields, other sections, and a raw $VAR token (unexpanded)
  - an edit that changes one field lands the change and preserves the rest
  - a field value containing a newline does not desync the parser or corrupt
    other fields (the NUL-delimited read_profile_raw fix)
"""

import json
import os
import pty
import select
import time
import subprocess
import tempfile
import tomllib
import shutil

import pytest

CLX = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "clx.sh"))


def write_config(path, text):
    with open(path, "w") as f:
        f.write(text)


def load(path):
    with open(path, "rb") as f:
        return tomllib.load(f)


def make_shim(tmp):
    """A fake `claude` so `need claude` passes and exec is harmless."""
    b = os.path.join(tmp, "bin")
    os.makedirs(b)
    p = os.path.join(b, "claude")
    with open(p, "w") as f:
        f.write('#!/usr/bin/env bash\necho SHIM "$*"\nexit 0\n')
    os.chmod(p, 0o755)
    return b


def run_pty(args, env, inputs, timeout=8):
    """Run clx in a pty; feed inputs[i] each time a prompt (': ') appears."""
    pid, fd = pty.fork()
    if pid == 0:
        os.execvpe(args[0], args, env)
        os._exit(127)
    buf = b""
    sent = 0
    deadline = time.time() + timeout
    while time.time() < deadline:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
            while sent < len(inputs) and b": " in chunk:
                os.write(fd, inputs[sent].encode())
                sent += 1
                time.sleep(0.05)
                break
        try:
            w, _ = os.waitpid(pid, os.WNOHANG)
            if w == pid:
                break
        except ChildProcessError:
            break
    time.sleep(0.2)
    try:
        os.waitpid(pid, 0)
    except ChildProcessError:
        pass
    return buf.decode(errors="replace")


def run_pty_prompts(args, env, steps, timeout=15):
    """Run in a pty; send each step's input once its prompt is on screen.

    ``steps`` is a list of ``(needle, text)`` pairs. ``text`` is written once
    ``needle`` first appears in the cumulative output, in order. Gating on the
    specific prompt (not just "a chunk arrived") keeps the driver robust when
    several prompts coalesce into one read, which is what made a ``": "``-per-
    chunk feeder flake under CI's buffering.
    """
    pid, fd = pty.fork()
    if pid == 0:
        os.execvpe(args[0], args, env)
        os._exit(127)
    buf = b""
    i = 0
    deadline = time.time() + timeout
    while time.time() < deadline:
        r, _, _ = select.select([fd], [], [], 0.2)
        if r:
            try:
                chunk = os.read(fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            buf += chunk
        while i < len(steps) and steps[i][0].encode() in buf:
            os.write(fd, steps[i][1].encode())
            i += 1
            time.sleep(0.05)
        try:
            w, _ = os.waitpid(pid, os.WNOHANG)
            if w == pid:
                # Child gone. Drain output still buffered in the pty (the launch
                # banner is written just before exec and would otherwise be lost
                # if we returned the instant the child exited).
                while True:
                    r, _, _ = select.select([fd], [], [], 0.1)
                    if not r:
                        break
                    try:
                        c = os.read(fd, 4096)
                    except OSError:
                        c = b""
                    if not c:
                        break
                    buf += c
                break
        except ChildProcessError:
            break
    try:
        os.waitpid(pid, 0)
    except ChildProcessError:
        pass
    return buf.decode(errors="replace")


def env_for(cfg, shim):
    env = dict(os.environ)
    env["CLX_CONFIG_FILE"] = cfg
    env["PATH"] = shim + os.pathsep + env["PATH"]
    return env


def config_with_extras(cfg):
    write_config(
        cfg,
        (
            "# top comment - keep me\n"
            '["bifrost"]\n'
            "# base url note\n"
            'ANTHROPIC_BASE_URL = "http://x"\n'
            'ANTHROPIC_AUTH_TOKEN = "$MY_TOKEN"\n'
            'ANTHROPIC_DEFAULT_HAIKU_MODEL = "haiku"\n'
            'ANTHROPIC_DEFAULT_SONNET_MODEL = "sonnet"\n'
            'ANTHROPIC_DEFAULT_OPUS_MODEL = "opus"\n'
            'ANTHROPIC_DEFAULT_FABLE_MODEL = "fable"\n'
            'ANTHROPIC_BETAS = "extra-field"\n'  # unknown field - must survive
            "\n"
            '["anthropic"]\n'
            'ANTHROPIC_BASE_URL = "https://api.anthropic.com"\n'
            'ANTHROPIC_AUTH_TOKEN = "sk-lit"\n'
        ),
    )


def test_no_tty_gate():
    tmp = tempfile.mkdtemp()
    try:
        cfg = os.path.join(tmp, "config.toml")
        write_config(
            cfg,
            '["bifrost"]\nANTHROPIC_BASE_URL = "http://x"\n'
            'ANTHROPIC_AUTH_TOKEN = "tok"\n',
        )
        shim = make_shim(tmp)
        env = env_for(cfg, shim)
        r = subprocess.run(
            [CLX, "-e", "bifrost"],
            env=env,
            start_new_session=True,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            timeout=10,
        )
        assert r.returncode == 1, f"expected exit 1, got {r.returncode}: {r.stderr!r}"
        assert b"interactive terminal" in r.stderr, r.stderr
    finally:
        shutil.rmtree(tmp)


def test_edit_noop_preserves_everything():
    tmp = tempfile.mkdtemp()
    try:
        cfg = os.path.join(tmp, "config.toml")
        config_with_extras(cfg)
        env = env_for(cfg, make_shim(tmp))
        env["MY_TOKEN"] = "expandedtok"  # must NOT be substituted at edit time
        run_pty([CLX, "-e", "bifrost"], env, ["\n"] * 7)
        after = open(cfg).read()
        assert "# top comment - keep me" in after, "top comment lost:\n" + after
        assert "# base url note" in after, "within-section comment lost:\n" + after
        assert 'ANTHROPIC_BETAS = "extra-field"' in after, "extra field lost:\n" + after
        assert "$MY_TOKEN" in after, "$VAR token expanded at edit time:\n" + after
        assert "sk-lit" in after and '["anthropic"]' in after, (
            "other section lost:\n" + after
        )
        d = load(cfg)
        assert d["bifrost"]["ANTHROPIC_AUTH_TOKEN"] == "$MY_TOKEN"
        assert d["bifrost"]["ANTHROPIC_BETAS"] == "extra-field"
        assert d["bifrost"]["ANTHROPIC_DEFAULT_FABLE_MODEL"] == "fable"
    finally:
        shutil.rmtree(tmp)


def test_edit_change_preserves_rest():
    tmp = tempfile.mkdtemp()
    try:
        cfg = os.path.join(tmp, "config.toml")
        config_with_extras(cfg)
        env = env_for(cfg, make_shim(tmp))
        # keep base, auth mode, token; change haiku; keep sonnet/opus/fable
        run_pty(
            [CLX, "-e", "bifrost"],
            env,
            ["\n", "\n", "\n", "NEW-HAIKU\n", "\n", "\n", "\n"],
        )
        after = open(cfg).read()
        assert "# top comment - keep me" in after, "top comment lost:\n" + after
        assert "# base url note" in after, "within-section comment lost:\n" + after
        assert 'ANTHROPIC_BETAS = "extra-field"' in after, "extra field lost:\n" + after
        assert "$MY_TOKEN" in after, "$VAR token expanded:\n" + after
        d = load(cfg)
        assert d["bifrost"]["ANTHROPIC_DEFAULT_HAIKU_MODEL"] == "NEW-HAIKU", d[
            "bifrost"
        ]
        assert d["bifrost"]["ANTHROPIC_DEFAULT_SONNET_MODEL"] == "sonnet"
        assert d["bifrost"]["ANTHROPIC_BETAS"] == "extra-field"
        assert d["anthropic"]["ANTHROPIC_AUTH_TOKEN"] == "sk-lit"
    finally:
        shutil.rmtree(tmp)


def test_multiline_value_no_corruption():
    tmp = tempfile.mkdtemp()
    try:
        cfg = os.path.join(tmp, "config.toml")
        # A token with an embedded newline (basic string + \n escape).
        write_config(
            cfg,
            (
                '["bifrost"]\n'
                'ANTHROPIC_BASE_URL = "http://x"\n'
                'ANTHROPIC_AUTH_TOKEN = "line1\\nline2"\n'
                'ANTHROPIC_DEFAULT_HAIKU_MODEL = "haiku"\n'
                'ANTHROPIC_DEFAULT_SONNET_MODEL = "sonnet"\n'
                'ANTHROPIC_DEFAULT_OPUS_MODEL = "opus"\n'
                'ANTHROPIC_DEFAULT_FABLE_MODEL = "fable"\n'
            ),
        )
        env = env_for(cfg, make_shim(tmp))
        run_pty([CLX, "-e", "bifrost"], env, ["\n"] * 7)
        d = load(cfg)
        assert d["bifrost"]["ANTHROPIC_AUTH_TOKEN"] == "line1\nline2", (
            f"token corrupted: {d['bifrost']['ANTHROPIC_AUTH_TOKEN']!r}"
        )
        # Pre-fix this was 'f' - the parser desynced and the last field was lost.
        assert d["bifrost"]["ANTHROPIC_DEFAULT_FABLE_MODEL"] == "fable", (
            f"fable corrupted (parser desync): {d['bifrost']}"
        )
    finally:
        shutil.rmtree(tmp)


def test_delete_confirmed_removes_only_target():
    """A confirmed -d removes the target section and leaves the rest intact."""
    tmp = tempfile.mkdtemp()
    try:
        cfg = os.path.join(tmp, "config.toml")
        config_with_extras(cfg)
        env = env_for(cfg, make_shim(tmp))
        out = run_pty_prompts([CLX, "-d", "bifrost"], env, [("[y/N]", "y\n")])
        assert "deleted profile 'bifrost'" in out, out
        d = load(cfg)
        assert "bifrost" not in d, d
        assert d["anthropic"]["ANTHROPIC_AUTH_TOKEN"] == "sk-lit"
        after = open(cfg).read()
        assert "# top comment - keep me" in after, "top comment lost:\n" + after
    finally:
        shutil.rmtree(tmp)


def test_delete_declined_keeps_profile():
    """Anything but y/yes at the confirm prompt leaves the config untouched."""
    tmp = tempfile.mkdtemp()
    try:
        cfg = os.path.join(tmp, "config.toml")
        config_with_extras(cfg)
        before = open(cfg).read()
        env = env_for(cfg, make_shim(tmp))
        out = run_pty_prompts([CLX, "-d", "bifrost"], env, [("[y/N]", "\n")])
        assert "cancelled" in out, out
        assert open(cfg).read() == before
    finally:
        shutil.rmtree(tmp)


def test_delete_last_profile_leaves_empty_file():
    """Deleting the only profile in the file leaves it empty, not a stray blank line."""
    tmp = tempfile.mkdtemp()
    try:
        cfg = os.path.join(tmp, "config.toml")
        write_config(
            cfg,
            '["bifrost"]\nANTHROPIC_BASE_URL = "http://x"\n'
            'ANTHROPIC_AUTH_TOKEN = "tok"\n',
        )
        env = env_for(cfg, make_shim(tmp))
        run_pty_prompts([CLX, "-d", "bifrost"], env, [("[y/N]", "y\n")])
        assert open(cfg).read() == ""
    finally:
        shutil.rmtree(tmp)


def test_delete_middle_profile_keeps_neighbors_valid():
    """Deleting a middle profile in a 3-profile file keeps both neighbors intact and the file valid TOML."""
    tmp = tempfile.mkdtemp()
    try:
        cfg = os.path.join(tmp, "config.toml")
        write_config(
            cfg,
            (
                '["a"]\n'
                'ANTHROPIC_BASE_URL = "http://a"\n'
                'ANTHROPIC_AUTH_TOKEN = "ta"\n'
                "\n"
                '["b"]\n'
                'ANTHROPIC_BASE_URL = "http://b"\n'
                'ANTHROPIC_AUTH_TOKEN = "tb"\n'
                "\n"
                '["c"]\n'
                'ANTHROPIC_BASE_URL = "http://c"\n'
                'ANTHROPIC_AUTH_TOKEN = "tc"\n'
            ),
        )
        env = env_for(cfg, make_shim(tmp))
        run_pty_prompts([CLX, "-d", "b"], env, [("[y/N]", "y\n")])
        d = load(cfg)
        assert set(d) == {"a", "c"}, d
        assert d["a"]["ANTHROPIC_AUTH_TOKEN"] == "ta"
        assert d["c"]["ANTHROPIC_AUTH_TOKEN"] == "tc"
    finally:
        shutil.rmtree(tmp)


def test_delete_last_of_several_drops_trailing_blank():
    """Deleting the last profile of several leaves the remaining ones valid, with no trailing blank line."""
    tmp = tempfile.mkdtemp()
    try:
        cfg = os.path.join(tmp, "config.toml")
        write_config(
            cfg,
            (
                '["a"]\n'
                'ANTHROPIC_BASE_URL = "http://a"\n'
                'ANTHROPIC_AUTH_TOKEN = "ta"\n'
                "\n"
                '["b"]\n'
                'ANTHROPIC_BASE_URL = "http://b"\n'
                'ANTHROPIC_AUTH_TOKEN = "tb"\n'
            ),
        )
        env = env_for(cfg, make_shim(tmp))
        run_pty_prompts([CLX, "-d", "b"], env, [("[y/N]", "y\n")])
        d = load(cfg)
        assert set(d) == {"a"}, d
        assert d["a"]["ANTHROPIC_AUTH_TOKEN"] == "ta"
        after = open(cfg).read()
        assert not after.endswith("\n\n"), repr(after)
    finally:
        shutil.rmtree(tmp)


def test_delete_empty_config_uses_delete_verb():
    """The empty-profile-list message says 'delete', not 'edit', when reached via -d."""
    tmp = tempfile.mkdtemp()
    try:
        cfg = os.path.join(tmp, "config.toml")  # never created
        env = env_for(cfg, make_shim(tmp))
        out = run_pty([CLX, "-d"], env, [])
        assert "no profiles to delete" in out, out
        assert "no profiles to edit" not in out, out
    finally:
        shutil.rmtree(tmp)


def test_interactive_menu_delete_option():
    """The bare `clx` menu can delete a profile, then launch one of the survivors."""
    tmp = tempfile.mkdtemp()
    try:
        cfg = os.path.join(tmp, "config.toml")
        config_with_extras(cfg)  # profiles: bifrost, anthropic (in that order)
        env = env_for(cfg, make_shim(tmp))
        out = run_pty_prompts(
            [CLX],
            env,
            [
                ("Choose: ", "5\n"),  # 2 profiles -> create=3, edit=4, delete=5
                ("Delete which: ", "1\n"),  # bifrost is #1
                ("[y/N]", "y\n"),
                ("1) anthropic", "1\n"),  # refreshed menu: only anthropic left
            ],
        )
        assert "SHIM" in out, f"expected the shimmed claude to launch:\n{out}"
        d = load(cfg)
        assert set(d) == {"anthropic"}, d
    finally:
        shutil.rmtree(tmp)


def test_delete_unknown_profile_errors():
    """-d on a name that doesn't exist fails without touching the file."""
    tmp = tempfile.mkdtemp()
    try:
        cfg = os.path.join(tmp, "config.toml")
        config_with_extras(cfg)
        before = open(cfg).read()
        env = env_for(cfg, make_shim(tmp))
        out = run_pty([CLX, "-d", "nope"], env, [])
        assert "not found" in out, out
        assert open(cfg).read() == before
    finally:
        shutil.rmtree(tmp)


def test_create_then_launch():
    """`clx -n` creates a profile and launches it without a name corruption.

    Regression: create_profile echoes the new profile NAME on stdout for the
    caller's `$(...)` capture, but the `echo` that advanced past the hidden
    token read also went to stdout, prepending a newline. The captured name
    became "\\nbifrost", so the immediate launch failed with "profile not
    found". The advancing echo now goes to stderr.
    """
    tmp = tempfile.mkdtemp()
    try:
        cfg = os.path.join(tmp, "config.toml")  # does not exist yet
        env = env_for(cfg, make_shim(tmp))
        env["CLX_DIR"] = tmp  # keep ensure_config_dir out of the real ~/.clx
        # name, base (accept default), token, haiku/sonnet/opus/fable (accept).
        out = run_pty_prompts(
            [CLX, "-n"],
            env,
            [
                ("Profile name", "bifrost\n"),
                ("ANTHROPIC_BASE_URL", "\n"),
                ("Auth: ", "\n"),
                ("ANTHROPIC_AUTH_TOKEN", "sk-test\n"),
                ("HAIKU_MODEL", "\n"),
                ("SONNET_MODEL", "\n"),
                ("OPUS_MODEL", "\n"),
                ("FABLE_MODEL", "\n"),
            ],
        )
        assert "not found" not in out, f"launch saw a corrupted name:\n{out}"
        assert "SHIM" in out, f"expected the shimmed claude to launch:\n{out}"
        d = load(cfg)
        assert "bifrost" in d, f"profile not written: {list(d)}"
        assert d["bifrost"]["ANTHROPIC_AUTH_TOKEN"] == "sk-test", d["bifrost"]
    finally:
        shutil.rmtree(tmp)


HELPER_CMD = (
    'curl -sS -H "X-Vault-Token: $(vault-cli token)" https://vault.example/v1/x'
    " | grep -o 'eyJ[A-Za-z0-9._-]*'"
)


def make_arg_shim(tmp: str) -> str:
    """Write a fake `claude` that prints each argument and the auth env vars.

    Parameters
    ----------
    tmp :
        Directory to create the ``bin`` folder in.

    Returns
    -------
    str
        Path of the ``bin`` folder holding the shim.
    """
    b = os.path.join(tmp, "bin")
    os.makedirs(b)
    p = os.path.join(b, "claude")
    with open(p, "w") as f:
        f.write(
            "#!/usr/bin/env bash\n"
            'for a in "$@"; do printf "ARG=%s\\n" "$a"; done\n'
            'echo "TOKEN=${ANTHROPIC_AUTH_TOKEN-<unset>}"\n'
            'echo "TTL=${CLAUDE_CODE_API_KEY_HELPER_TTL_MS-<unset>}"\n'
            'echo "AUTO=${CLAUDE_CODE_AUTO_MODE_MODEL-<unset>}"\n'
            'echo "HINT=${CLAUDE_CODE_GATEWAY_HINT_HEADERS-<unset>}"\n'
        )
    os.chmod(p, 0o755)
    return b


def helper_config(cfg: str, ttl: str | None = "3600000") -> None:
    """Write a config whose ``gw`` profile authenticates with ``apiKeyHelper``.

    Parameters
    ----------
    cfg :
        Path of the config file to write.
    ttl :
        Value for ``CLAUDE_CODE_API_KEY_HELPER_TTL_MS``, or ``None`` to omit it.
    """
    esc = HELPER_CMD.replace("\\", "\\\\").replace('"', '\\"')
    text = (
        '["gw"]\n'
        'ANTHROPIC_BASE_URL = "https://gw.example/anthropic"\n'
        f'apiKeyHelper = "{esc}"\n'
        'ANTHROPIC_DEFAULT_HAIKU_MODEL = "small"\n'
    )
    if ttl is not None:
        text += f'CLAUDE_CODE_API_KEY_HELPER_TTL_MS = "{ttl}"\n'
    write_config(cfg, text)


def test_helper_profile_passes_settings_to_claude(tmp_path: os.PathLike) -> None:
    """A helper profile launches claude with --settings and no fixed token."""
    cfg = os.path.join(tmp_path, "config.toml")
    helper_config(cfg)
    env = env_for(cfg, make_arg_shim(str(tmp_path)))
    env["ANTHROPIC_AUTH_TOKEN"] = "stale-inherited-token"
    r = subprocess.run(
        [CLX, "gw", "--", "-p", "hi"],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r.returncode == 0, r.stderr
    args = [ln[4:] for ln in r.stdout.splitlines() if ln.startswith("ARG=")]
    assert args[0] == "--settings", args
    assert json.loads(args[1]) == {"apiKeyHelper": HELPER_CMD}
    assert args[2:] == ["-p", "hi"], args
    assert "TOKEN=<unset>" in r.stdout, r.stdout
    assert "TTL=3600000" in r.stdout, r.stdout
    assert "auth=apiKeyHelper" in r.stderr, r.stderr


def test_token_profile_passes_no_settings(tmp_path: os.PathLike) -> None:
    """A fixed-token profile adds no --settings and clears an inherited TTL."""
    cfg = os.path.join(tmp_path, "config.toml")
    write_config(
        cfg, '["a"]\nANTHROPIC_BASE_URL = "http://x"\nANTHROPIC_AUTH_TOKEN = "tok"\n'
    )
    env = env_for(cfg, make_arg_shim(str(tmp_path)))
    env["CLAUDE_CODE_API_KEY_HELPER_TTL_MS"] = "5"
    r = subprocess.run(
        [CLX, "a"],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r.returncode == 0, r.stderr
    assert "ARG=" not in r.stdout, r.stdout
    assert "TOKEN=tok" in r.stdout and "TTL=<unset>" in r.stdout, r.stdout


def test_any_env_var_and_settings_key_pass_through(tmp_path: os.PathLike) -> None:
    """UPPER_SNAKE keys become env vars; other keys go into --settings."""
    cfg = os.path.join(tmp_path, "config.toml")
    write_config(
        cfg,
        '["a"]\nANTHROPIC_BASE_URL = "http://x"\nANTHROPIC_AUTH_TOKEN = "tok"\n'
        'CLAUDE_CODE_AUTO_MODE_MODEL = "haiku"\nCLAUDE_CODE_GATEWAY_HINT_HEADERS = true\n'
        'model = "sonnet"\neffortLevel = "high"\n'
        '[a.permissions]\nallow = ["Bash(ls:*)"]\n',
    )
    env = env_for(cfg, make_arg_shim(str(tmp_path)))
    r = subprocess.run(
        [CLX, "a"],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r.returncode == 0, r.stderr
    args = [ln[4:] for ln in r.stdout.splitlines() if ln.startswith("ARG=")]
    assert args[0] == "--settings", args
    assert json.loads(args[1]) == {
        "model": "sonnet",
        "effortLevel": "high",
        "permissions": {"allow": ["Bash(ls:*)"]},
    }
    assert "AUTO=haiku" in r.stdout and "HINT=true" in r.stdout, r.stdout
    assert "auth=<set>" in r.stderr, r.stderr


@pytest.mark.parametrize(
    ("before", "expected"),
    [
        ({"model": "sonnet", "theme": "dark"}, "sonnet"),
        ({"theme": "dark"}, None),
    ],
)
def test_clx_session_model_is_not_left_in_user_settings(
    tmp_path: os.PathLike, before: dict[str, str], expected: str | None
) -> None:
    """A /model pick made inside clx is undone on exit; other changes stay."""
    cfg = os.path.join(tmp_path, "config.toml")
    write_config(
        cfg, '["a"]\nANTHROPIC_BASE_URL = "http://x"\nANTHROPIC_AUTH_TOKEN = "tok"\n'
    )
    conf = os.path.join(tmp_path, "claude-home")
    os.makedirs(conf)
    settings = os.path.join(conf, "settings.json")
    with open(settings, "w") as f:
        json.dump(before, f)
    b = os.path.join(tmp_path, "bin")
    os.makedirs(b)
    shim = os.path.join(b, "claude")
    with open(shim, "w") as f:
        f.write(
            "#!/usr/bin/env python3\n"
            "import json, os\n"
            "p = os.environ['CLAUDE_CONFIG_DIR'] + '/settings.json'\n"
            "d = json.load(open(p))\n"
            "d['model'] = 'local/qwen'\n"
            "d['effortLevel'] = 'high'\n"
            "json.dump(d, open(p, 'w'))\n"
            "raise SystemExit(7)\n"
        )
    os.chmod(shim, 0o755)
    env = env_for(cfg, b)
    env["CLAUDE_CONFIG_DIR"] = conf
    r = subprocess.run(
        [CLX, "a"],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r.returncode == 7, r.stderr
    with open(settings) as f:
        after = json.load(f)
    assert after.get("model") == expected, after
    assert after["effortLevel"] == "high", after
    assert after["theme"] == "dark", after


def test_env_key_named_like_script_variable_is_harmless(tmp_path: os.PathLike) -> None:
    """Env keys such as CLAUDE_ARGS or UID reach claude without breaking clx."""
    cfg = os.path.join(tmp_path, "config.toml")
    write_config(
        cfg,
        '["a"]\nANTHROPIC_BASE_URL = "http://x"\nANTHROPIC_AUTH_TOKEN = "tok"\n'
        'CLAUDE_ARGS = "x"\nUID = "5"\n',
    )
    env = env_for(cfg, make_arg_shim(str(tmp_path)))
    r = subprocess.run(
        [CLX, "a", "--", "-p", "hi"],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r.returncode == 0, r.stderr
    args = [ln[4:] for ln in r.stdout.splitlines() if ln.startswith("ARG=")]
    assert args == ["-p", "hi"], args


def test_non_plain_settings_value_is_a_clean_error(tmp_path: os.PathLike) -> None:
    """A TOML date in a settings key gives a clx error, not a traceback."""
    cfg = os.path.join(tmp_path, "config.toml")
    write_config(
        cfg,
        '["a"]\nANTHROPIC_BASE_URL = "http://x"\nANTHROPIC_AUTH_TOKEN = "tok"\n'
        "when = 1979-05-27\n",
    )
    env = env_for(cfg, make_arg_shim(str(tmp_path)))
    r = subprocess.run(
        [CLX, "a"],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r.returncode == 2, r.stderr
    assert "not plain data" in r.stderr and "Traceback" not in r.stderr, r.stderr


def test_delete_removes_nested_tables(tmp_path: os.PathLike) -> None:
    """Deleting a profile also removes its [name.sub] tables, wherever they sit."""
    cfg = os.path.join(tmp_path, "config.toml")
    write_config(
        cfg,
        '["a"]\nANTHROPIC_BASE_URL = "http://x"\nANTHROPIC_AUTH_TOKEN = "t"\n\n'
        '["a".permissions]\nallow = ["Bash(ls)"]\n\n'
        '["b"]\nANTHROPIC_BASE_URL = "http://y"\nANTHROPIC_AUTH_TOKEN = "t"\n\n'
        "[a.extra]\nx = 1\n",
    )
    env = env_for(cfg, make_arg_shim(str(tmp_path)))
    out = run_pty_prompts([CLX, "-d", "a"], env, [("[y/N]", "y\n")])
    assert "deleted profile 'a'" in out, out
    assert list(load(cfg)) == ["b"], load(cfg)


@pytest.mark.parametrize(
    ("body", "message"),
    [
        (
            'ANTHROPIC_AUTH_TOKEN = "tok"\napiKeyHelper = "echo t"\n',
            "sets both ANTHROPIC_AUTH_TOKEN and apiKeyHelper",
        ),
        ("", "needs ANTHROPIC_AUTH_TOKEN or apiKeyHelper"),
        (
            'ANTHROPIC_AUTH_TOKEN = "tok"\nCLAUDE_CODE_API_KEY_HELPER_TTL_MS = "10"\n',
            "CLAUDE_CODE_API_KEY_HELPER_TTL_MS without apiKeyHelper",
        ),
        (
            'apiKeyHelper = "echo t"\nCLAUDE_CODE_API_KEY_HELPER_TTL_MS = "soon"\n',
            "must be a positive whole number",
        ),
        (
            'apiKeyHelper = "echo t"\nCLAUDE_CODE_API_KEY_HELPER_TTL_MS = "\u00b2"\n',
            "must be a positive whole number",
        ),
    ],
)
def test_bad_auth_config_refused(
    tmp_path: os.PathLike, body: str, message: str
) -> None:
    """Launch refuses a profile whose auth fields conflict or are invalid."""
    cfg = os.path.join(tmp_path, "config.toml")
    write_config(cfg, '["a"]\nANTHROPIC_BASE_URL = "http://x"\n' + body)
    env = env_for(cfg, make_arg_shim(str(tmp_path)))
    r = subprocess.run(
        [CLX, "a"],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r.returncode != 0
    assert message in r.stderr, r.stderr
    assert "ARG=" not in r.stdout and "TOKEN=" not in r.stdout, r.stdout


def test_create_helper_profile(tmp_path: os.PathLike) -> None:
    """The wizard writes a helper profile with no token, then launches it."""
    cfg = os.path.join(tmp_path, "config.toml")
    env = env_for(cfg, make_arg_shim(str(tmp_path)))
    env["CLX_DIR"] = str(tmp_path)
    out = run_pty_prompts(
        [CLX, "-n"],
        env,
        [
            ("Profile name", "gw\n"),
            ("ANTHROPIC_BASE_URL", "https://gw.example\n"),
            ("Auth: ", "h\n"),
            ("apiKeyHelper", HELPER_CMD + "\n"),
            ("TTL_MS", "60000\n"),
            ("HAIKU_MODEL", "\n"),
            ("SONNET_MODEL", "\n"),
            ("OPUS_MODEL", "\n"),
            ("FABLE_MODEL", "\n"),
        ],
    )
    assert "ARG=--settings" in out, out
    d = load(cfg)["gw"]
    assert d["apiKeyHelper"] == HELPER_CMD, d
    assert d["CLAUDE_CODE_API_KEY_HELPER_TTL_MS"] == "60000", d
    assert "ANTHROPIC_AUTH_TOKEN" not in d, d


def test_edit_switches_token_to_helper(tmp_path: os.PathLike) -> None:
    """Editing a token profile into a helper profile drops the old token."""
    cfg = os.path.join(tmp_path, "config.toml")
    config_with_extras(cfg)
    env = env_for(cfg, make_shim(str(tmp_path)))
    run_pty_prompts(
        [CLX, "-e", "anthropic"],
        env,
        [
            ("ANTHROPIC_BASE_URL", "\n"),
            ("Auth: ", "h\n"),
            ("apiKeyHelper", "echo tok\n"),
            ("TTL_MS", "\n"),
            ("HAIKU_MODEL", "\n"),
            ("SONNET_MODEL", "\n"),
            ("OPUS_MODEL", "\n"),
            ("FABLE_MODEL", "\n"),
        ],
    )
    d = load(cfg)
    assert d["anthropic"].get("apiKeyHelper") == "echo tok", d["anthropic"]
    assert "ANTHROPIC_AUTH_TOKEN" not in d["anthropic"], d["anthropic"]
    assert d["bifrost"]["ANTHROPIC_AUTH_TOKEN"] == "$MY_TOKEN", d["bifrost"]


def test_edit_helper_profile_keeps_defaults(tmp_path: os.PathLike) -> None:
    """Pressing Enter through an edit keeps a helper profile unchanged."""
    cfg = os.path.join(tmp_path, "config.toml")
    helper_config(cfg)
    before = load(cfg)
    env = env_for(cfg, make_shim(str(tmp_path)))
    run_pty_prompts(
        [CLX, "-e", "gw"],
        env,
        [
            ("ANTHROPIC_BASE_URL", "\n"),
            ("Auth: (t) fixed token, (h) helper command that prints a token [h]", "\n"),
            ("apiKeyHelper", "\n"),
            ("TTL_MS", "\n"),
            ("HAIKU_MODEL", "\n"),
            ("SONNET_MODEL", "\n"),
            ("OPUS_MODEL", "\n"),
            ("FABLE_MODEL", "\n"),
        ],
    )
    assert load(cfg) == before, open(cfg).read()


def test_blank_fields_not_exported(tmp_path: os.PathLike) -> None:
    """Blank token or TTL values are skipped rather than exported as-is."""
    cfg = os.path.join(tmp_path, "config.toml")
    write_config(
        cfg,
        '["a"]\nANTHROPIC_BASE_URL = "http://x"\napiKeyHelper = "echo t"\n'
        'ANTHROPIC_AUTH_TOKEN = ""\nCLAUDE_CODE_API_KEY_HELPER_TTL_MS = "  "\n',
    )
    env = env_for(cfg, make_arg_shim(str(tmp_path)))
    r = subprocess.run(
        [CLX, "a"],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r.returncode == 0, r.stderr
    assert "TOKEN=<unset>" in r.stdout and "TTL=<unset>" in r.stdout, r.stdout


@pytest.mark.parametrize("flag", [["--settings", "my.json"], ["--settings=my.json"]])
def test_helper_refuses_forwarded_settings(
    tmp_path: os.PathLike, flag: list[str]
) -> None:
    """A forwarded --settings is refused because it would drop the helper."""
    cfg = os.path.join(tmp_path, "config.toml")
    helper_config(cfg)
    env = env_for(cfg, make_arg_shim(str(tmp_path)))
    r = subprocess.run(
        [CLX, "gw", "--", *flag],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=10,
    )
    assert r.returncode == 2, r.stderr
    assert "has settings keys" in r.stderr, r.stderr
    assert "ARG=" not in r.stdout, r.stdout


def test_edit_keeps_var_ttl(tmp_path: os.PathLike) -> None:
    """Pressing Enter at the TTL prompt keeps a $VAR reference."""
    cfg = os.path.join(tmp_path, "config.toml")
    helper_config(cfg, ttl="$MY_TTL")
    env = env_for(cfg, make_shim(str(tmp_path)))
    out = run_pty_prompts(
        [CLX, "-e", "gw"],
        env,
        [
            ("ANTHROPIC_BASE_URL", "\n"),
            ("Auth: ", "\n"),
            ("apiKeyHelper", "\n"),
            ("TTL_MS", "\n"),
            ("HAIKU_MODEL", "\n"),
            ("SONNET_MODEL", "\n"),
            ("OPUS_MODEL", "\n"),
            ("FABLE_MODEL", "\n"),
        ],
    )
    assert "use a positive whole number" not in out, out
    assert load(cfg)["gw"]["CLAUDE_CODE_API_KEY_HELPER_TTL_MS"] == "$MY_TTL"


def main():
    tests = [
        test_no_tty_gate,
        test_edit_noop_preserves_everything,
        test_edit_change_preserves_rest,
        test_multiline_value_no_corruption,
        test_delete_confirmed_removes_only_target,
        test_delete_declined_keeps_profile,
        test_delete_last_profile_leaves_empty_file,
        test_delete_middle_profile_keeps_neighbors_valid,
        test_delete_last_of_several_drops_trailing_blank,
        test_delete_empty_config_uses_delete_verb,
        test_interactive_menu_delete_option,
        test_delete_unknown_profile_errors,
        test_create_then_launch,
    ]
    for t in tests:
        t()
        print(f"PASS {t.__name__}")
    print(f"\n{len(tests)} tests passed.")


if __name__ == "__main__":
    main()
