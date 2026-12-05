set -eu
export SDL_VIDEODRIVER=x11 SDL_AUDIO_DRIVER=dummy
unset NO_AT_BRIDGE GTK_A11Y
work=$(mktemp -d)
editor=
trap 'if [ -n "$editor" ]; then kill "$editor" 2>/dev/null || true; wait "$editor" || true; fi; rm -rf "$work"' EXIT

# Sample media: a 1080p clip with stereo audio, an audio file, and a file that is not media.
ffmpeg -v error -f lavfi -i testsrc2=size=1920x1080:rate=24:duration=3 -f lavfi -i sine=duration=3 -ac 2 -c:v libx264 -pix_fmt yuv420p -c:a aac "$work/Interview A.mp4"
ffmpeg -v error -f lavfi -i sine=frequency=220:duration=95 -ar 48000 "$work/Room tone.wav"
printf 'not media' > "$work/Notes.mp4"

# The recent projects list goes in the work folder, not the user's.
export XDG_DATA_HOME="$work/data"

# A stand-in code editor that records the file it was asked to open.
export XDG_CONFIG_HOME="$work/config"
mkdir -p "$XDG_CONFIG_HOME/cutl1ne"
cat > "$work/code-editor" <<EOF
#!/bin/sh
printf '%s\n' "\$1" > "$work/opened"
EOF
chmod +x "$work/code-editor"
printf '%s\n' "$work/code-editor" > "$XDG_CONFIG_HOME/cutl1ne/editor"

cutl1ne=zig-out/bin/cutl1ne
$cutl1ne new "$work/demo.c1"
$cutl1ne import "$work/demo.c1" "$work/Interview A.mp4" "$work/Room tone.wav" "$work/Notes.mp4"
$cutl1ne check "$work/demo.c1"

$cutl1ne "$work/demo.c1" &
editor=$!
CUTL1NE_WORK="$work" python tests/atspi.py
kill "$editor"
wait "$editor" || true
editor=
grep -qx "$(realpath "$work/demo.c1")" "$XDG_DATA_HOME/cutl1ne/recent" || { echo "recent projects: demo.c1 wasn't recorded" >&2; exit 1; }
echo "cutl1ne recent projects: opening a project records it"

# The project the editor saved renders the same way from the command line.
rm "$work/demo.mp4"
$cutl1ne render "$work/demo.c1" > /dev/null
streams=$(ffprobe -v error -show_entries stream=codec_type -of csv=p=0 "$work/demo.mp4" | sort | tr '\n' ' ')
[ "$streams" = "audio video " ] || { echo "render: expected audio and video streams, got: $streams" >&2; exit 1; }
echo "cutl1ne render: the saved project exports with video and audio"
