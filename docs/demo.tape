# Records docs/demo.gif, the demo in the README.
# Run from the repository root with an installed kelou: vhs docs/demo.tape
# It uses a throwaway database, so your own tasks never show up.

Output docs/demo.gif
Require kelou

Set Shell "bash"
Set FontFamily "JetBrainsMono Nerd Font Mono"
Set FontSize 15
Set Width 920
Set Height 600
Set Padding 18
Set Theme "Catppuccin Mocha"
Set Framerate 12
Set TypingSpeed 45ms

Hide
Type `export D=$(mktemp -d) && export XDG_DATA_HOME=$D/data XDG_CONFIG_HOME=$D/config VISUAL=$D/note PS1='$ '`
Enter
Type `printf '#!/bin/sh\necho "Start from the import example in the README." > "$1"\n' > $D/note && chmod +x $D/note`
Enter
Type `mkdir -p $D/config/kelou && echo "One thing at a time." > $D/config/kelou/quotes.txt && clear`
Enter
Sleep 300ms
Show

# Open Kelou: the heron sleeps while nothing runs.
Type "kelou"
Sleep 300ms
Enter
Sleep 2.5s

# Add three tasks. The first becomes Current.
Type "a"
Sleep 400ms
Type "Write the import example"
Sleep 300ms
Enter
Sleep 600ms
Type "a"
Sleep 300ms
Type "Reply to the packaging issue"
Enter
Sleep 500ms
Type "a"
Sleep 300ms
Type "Check Tab on an empty list"
Enter
Sleep 800ms

# Add a note saying where to start. $VISUAL writes it here.
Type "n"
Sleep 1s
Type "a"
Sleep 1.5s
Escape
Sleep 800ms

# Focus: the heron drinks, one drop per minute fills the bar.
Space
Sleep 6s

# Pause and resume.
Type "p"
Sleep 3s
Type "p"
Sleep 1.5s

# Quit. The timer keeps counting without the window.
Type "q"
Sleep 800ms
Type "kelou status"
Sleep 300ms
Enter
Sleep 2s

# Open it again: same task, same deadline. Then stop and take a break.
Type "kelou"
Sleep 300ms
Enter
Sleep 3s
Type "s"
Sleep 800ms
Type "b"
Sleep 4.5s
Type "s"
Sleep 1s
Type "q"
Sleep 600ms

Hide
Type "rm -rf $D"
Enter
