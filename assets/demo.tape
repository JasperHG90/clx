# clx hero demo: list profiles, pick one from the menu, launch.
Output assets/demo.gif

Require clx
Require claude

Set Shell "bash"
Set FontSize 22
Set Width 1240
Set Height 760
Set Theme "TokyoNight"
Set Padding 24
Set WindowBar Colorful
Set TypingSpeed 55ms

# --- silent setup: demo config + fake provider, clean prompt ---
Hide
Type "export CLX_DIR=/tmp/clx-demo" Enter
Type "export PATH=/tmp/clx-demo/bin:$PATH" Enter
Type "export PS1='\[\e[38;5;209m\]❯\[\e[0m\] '" Enter
Type "clear" Enter
Show

Sleep 800ms

# 1. list configured profiles
Type "clx -l" Sleep 400ms Enter
Wait+Screen /ollama/
Sleep 2s

# 2. run clx with no args: pick from the menu
Type "clx" Sleep 400ms Enter
Wait+Screen /Choose:/
Sleep 1600ms
Type "2"
Sleep 900ms
Enter

# 3. clx swaps the profile and launches Claude Code
Wait+Screen /Ready/
Sleep 2500ms
