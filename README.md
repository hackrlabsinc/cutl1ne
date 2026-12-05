# cutl1ne

A native video editor for Linux, built in Zig on [ChezUI](https://github.com/hackrlabsinc/chezui). It renders with SDL3's GPU renderer and exposes its interface to assistive technology over AT-SPI.

Projects are `.c1` files written in [Luau](https://luau.org) with types. Edit a project in the editor, in your code editor, or both: each picks up the other's changes.

![The editor in the dark theme](design/previews/editor-dark-1x.png)

## Platforms

cutl1ne runs on Linux today. Windows and macOS builds are planned. SDL3, FFmpeg, and Luau already support both, so these Linux-specific parts need counterparts first:

| Part | Linux today | Windows and macOS |
| --- | --- | --- |
| Accessibility | AT-SPI, in ChezUI | UI Automation and NSAccessibility, in ChezUI |
| Opening a code editor | fork, `xdg-open`, and Linux terminals (`src/code_editor.zig`) | The system's default app or a terminal on each OS |
| Opening `.c1` from file managers | A desktop entry and a MIME type (`data/`) | A registry file association, and a document type in the app bundle's `Info.plist` |
| Packaging and checks | Nix flake, and the AT-SPI suite in `tests/` | The Nix flake for development builds. Releases need a signed and notarized app bundle on macOS, and a signed installer on Windows. An accessibility suite on each OS |

## Requirements

- Zig 0.17.0
- SDL 3.4 and SDL3_ttf development files
- FFmpeg development files (libavformat, libavcodec, libavutil, libswscale, libswresample, libavfilter)
- On Linux, `pkg-config` and the GLib, ATK, and ATK bridge development files
- A ChezUI checkout next to this one, at `../chezui`

```sh
git clone git@github.com:hackrlabsinc/chezui.git ../chezui
zig build run
```

If SDL3 is outside the default search paths, pass `-Dsdl-include=DIR -Dsdl-lib=DIR -Dttf-prefix=DIR` to `zig build`. Zig fetches Luau on the first build. Installing puts a desktop entry and a MIME type for `.c1` files under `share/`, so file managers open projects with cutl1ne.

### With Nix

The flake pins the toolchain, SDL3, and FFmpeg. Its shell includes `luau-lsp` for checking project files. `nix run .` builds and opens the packaged editor, using the ChezUI revision in `flake.lock`; `nix flake update chezui` moves it to the latest `main`. `nix develop` opens a shell with the tools. With nix-direnv, run `direnv allow` once instead.

From the repository root, these commands build against your `../chezui` checkout:

| Command | Purpose |
| --- | --- |
| `nix run .#dev` | Build and open the editor; arguments go to the editor |
| `nix run .#build` | Build into `zig-out` |
| `nix run .#test` | Run the unit tests |
| `nix run .#test-atspi` | Create a project, then edit, play, and export it on an isolated display through the accessibility bus |
| `nix run .#fmt` / `.#fmt-check` | Format or check Zig and Nix files |
| `nix run .#check` | Check formatting, run the tests, and render one frame headlessly |
| `nix flake check` | Build and check the package in the Nix sandbox |

### Checking on a desktop

The automated suite runs on a virtual display, which has no file dialogs, drag and drop, file manager, or real screen. Check these by hand on each platform before a release:

- **New project…**, **Open project…**, and **Import** open the system's file dialogs.
- Dropping media files on the window imports them, and dropping a `.c1` file opens it.
- Double-clicking a `.c1` file in the file manager opens it in cutl1ne.
- **Edit as code** opens the project in your code editor, and saving there updates the editor.
- Dragging clips and files, trimming, and scrubbing keep up with the pointer.
- Playback has sound, and J plays backward.
- **Cancel** stops an export.

## Projects

```sh
cutl1ne new film.c1                  # create a project
cutl1ne import film.c1 a.mov b.wav   # add media files
cutl1ne film.c1                      # open it in the editor
cutl1ne check film.c1                # report errors
cutl1ne render film.c1               # export without the editor
```

Running `cutl1ne` with no arguments shows a window to create or open a project. Creating a project also writes `cutl1ne.d.luau` and `.luaurc` beside it, so `luau-lsp` type-checks the file.

A project returns `cutl1ne.project { ... }` with:

- `name`, `width`, `height`, and `fps`, which is a number or a string such as `"30000/1001"`.
- `media`: names for files, relative to the project folder.
- `timeline`: `video` and `audio` lists of tracks. Each track has `clips`, and optionally `speed`, `height`, and `expanded`. A clip has `media`, `at`, `from`, and `to`. Times are timecodes (`"00:01:02:12"`), durations such as `"1m30s"`, `"2.5s"`, or `"48f"`, or numbers of seconds.
- Clip properties, optionally: `volume` for audio clips, from 0 to 2; `opacity`, from 0 to 1, and `brightness`, from -1 to 1, for video clips. Each is a number, or a list of any number of `{ time, value }` points, such as `volume = { { "00:00:01:00", 1 }, { "00:00:03:00", 0 } }`, which glides from one to the next. Point times are in the clip's media, so a curve stays on the same pictures and sounds when the clip is trimmed, cut, or sped up.
- `export`: `path`, `video` (`"h264"`, `"hevc"`, `"av1"`, `"vp9"`, or `"prores"`), `audio` (`"aac"`, `"opus"`, `"flac"`, or `"mp3"`), and `quality`, from 0 (best) to 51.

The file is ordinary code, so it can compute the timeline with functions and loops. The editor keeps your comments and formatting when it saves. If the timeline is built by code, the editor leaves it alone and asks you to change it in the file.

## Using the editor

The start screen lists the 16 most recently opened projects; click one or press Enter on it to open it.

Every change is saved to the project file at once. Ctrl+Z and Ctrl+Shift+Z undo and redo, including changes made in a code editor.

On macOS, use Command (⌘) in place of Ctrl for the shortcuts below, except Ctrl+scroll.

| Action | How |
| --- | --- |
| Import | Drop files on the window, click **Import**, or press Ctrl+I |
| Place a clip | Drag a file onto a track, double-click it, or press Enter in Media. Video goes on a video track, with its sound on an audio track |
| Scrub | Click or drag on the ruler; ← and → step a frame, Shift steps a second; Home and End |
| Play | The buttons under the Viewer play backward or forward, jump back or forward, and set the playback speed. Right-click a jump button, or press Shift+F10 in the Viewer, to choose how far it jumps; Alt+← and Alt+→ jump too. Space plays and pauses; J, K, and L play backward, pause, and play forward, and pressing J or L again plays faster |
| Cut | S cuts the clips under the playhead, on the selected track or on every track |
| Move and trim | Drag a clip, or drag its edges; clips snap to the playhead and to other clips |
| Delete | Delete removes the selected clip |
| Tracks | **+ V2** above the top video track and **+ A2** below the bottom audio track add the next track of each kind; drag the grip under a track's name to resize it; ↑ and ↓ select tracks. Right-click a track's name, or press Shift+F10, for **Delete track**; Delete also removes a selected track and its clips |
| Speed | Shift+[ and Shift+] slow down or speed up the selected track, or choose a speed in the Inspector. Audio keeps its pitch |
| Clip properties | The arrow beside a track's name shows a lane for each property of its clips: volume, or opacity and brightness. Click a lane to add a point, drag points to change them, and double-click or right-click a point to remove it. The Inspector's sliders set the selected clip's properties at the playhead; with the Inspector focused, ↑ and ↓ choose a property and ← and → change it |
| Zoom | Ctrl+scroll, or + and − |
| Export | **Export** or Ctrl+E |
| Edit as code | **Edit as code** or Ctrl+Shift+E |

Later video tracks cover earlier ones: V2 plays over V1. Tab, Shift+Tab, and F6 move between panels.

Arrange the panels as you like. Drag a panel by its title to move it: drop it on a side of another panel to split that panel, on its middle to swap the two, or near an edge of the window to run it along that edge. Drag the gaps between panels to resize them. Alt+Shift and an arrow key moves the focused panel to that edge of the window. The arrangement is kept for next time.

**Edit as code** opens the project with the command saved by Ctrl+, (in `~/.config/cutl1ne/editor`), otherwise `$VISUAL`, `$EDITOR`, or the desktop's default application. Terminal editors such as `nvim` open in `$TERMINAL`, or the first installed of foot, Ghostty, kitty, Alacritty, WezTerm, GNOME Terminal, Konsole, and xterm.

The editor follows the system's light or dark appearance. Set `CUTL1NE_FONT=/path/to/font.ttf` to replace the bundled Inter.

Capture a frame with `nix run .#dev -- --capture out.png 2560 1600 dark 2 [PROJECT.c1] [FRAME]`: width and height are output pixels, followed by the theme, the display scale, a project to open, and the frame to show. Set `CUTL1NE_REDUCED_MOTION=1` to turn off scrolling animations, or `CUTL1NE_TRACE_INPUT=1` to print each frame's timing and how far it trails the newest pointer motion.
