set -eu
export SDL_VIDEODRIVER=x11
unset NO_AT_BRIDGE GTK_A11Y
# Sample media: a 1080p clip with stereo audio, an audio file, and a file that is not media.
clips=$(mktemp -d)
ffmpeg -v error -f lavfi -i testsrc2=size=1920x1080:rate=24:duration=3 -f lavfi -i sine=duration=3 -ac 2 -c:v libx264 -pix_fmt yuv420p -c:a aac "$clips/Interview A.mp4"
ffmpeg -v error -f lavfi -i sine=frequency=220:duration=95 -ar 48000 "$clips/Room tone.wav"
printf 'not media' > "$clips/Notes.mp4"
zig-out/bin/cutl1ne "$clips/Interview A.mp4" "$clips/Room tone.wav" "$clips/Notes.mp4" &
editor=$!
trap 'kill "$editor" 2>/dev/null || true; wait "$editor" || true; rm -rf "$clips"' EXIT
python tests/atspi.py
