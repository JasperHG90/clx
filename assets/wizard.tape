# clx wizard demo: create a new provider profile, then launch.
Output assets/wizard.gif

Require clx
Require claude

Set Shell "bash"
Set FontSize 22
Set Width 1240
Set Height 820
Set Theme "TokyoNight"
Set Padding 24
Set WindowBar Colorful
Set TypingSpeed 55ms

# --- silent setup: empty config dir, fake provider, demo token, clean prompt ---
Hide
Type "export CLX_DIR=/tmp/clx-wizard" Enter
Type "export PATH=/tmp/clx-demo/bin:$PATH" Enter
Type "export BIFROST_TOKEN=bfr-demo-secret" Enter
Type "export PS1='\[\e[38;5;209m\]❯\[\e[0m\] '" Enter
Type "clear" Enter
Show

Sleep 800ms

# start the create-profile wizard
Type "clx -n" Sleep 400ms Enter
Sleep 1400ms
Type "bifrost"
Sleep 700ms
Enter
Sleep 1200ms

Type "http://localhost:8080/anthropic"
Sleep 700ms
Enter
Sleep 1200ms

# token is read hidden; type a $VAR reference (expanded from env at launch)
Type "$BIFROST_TOKEN"
Sleep 700ms
Enter
Sleep 1200ms

# accept the model defaults (haiku, sonnet, opus, fable)
Enter
Sleep 500ms
Enter
Sleep 500ms
Enter
Sleep 500ms
Enter

# profile written, then Claude Code launches on it
Sleep 2800ms
