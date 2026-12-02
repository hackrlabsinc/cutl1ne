set -eu
export SDL_VIDEODRIVER=x11
unset NO_AT_BRIDGE GTK_A11Y
zig-out/bin/cutl1ne &
editor=$!
trap 'kill "$editor" 2>/dev/null || true; wait "$editor" || true' EXIT
python tests/atspi.py
