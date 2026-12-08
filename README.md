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

If SDL3 is outside the default search paths, pass `-Dsdl-include=DIR -Dsdl-lib=DIR -Dttf-prefix=DIR` to `zig build`. Zig fetches Luau and nanosvg on the first build. Installing puts a desktop entry and a MIME type for `.c1` files under `share/`, so file managers open projects with cutl1ne.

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

- **New project…**, **Open project…**, and the import items in Media's **+** menu open the system's file dialogs.
- Dropping media files on the window imports them, and dropping a `.c1` file opens it.
- Double-clicking a `.c1` file in the file manager opens it in cutl1ne.
- **Edit as code** opens the project in your code editor, and saving there updates the editor.
- Dragging clips and files, trimming, and scrubbing keep up with the pointer.
- Playback has sound, and J plays backward.
- **Cancel** in the Export panel stops an export, and **Show in folder** opens the file manager.
- **Choose…** under Settings › Export opens the system's folder dialog, and **Change…** in the Export panel its save dialog.

## Projects

```sh
cutl1ne new film.c1                  # create a project
cutl1ne import film.c1 a.mov b.wav   # move media files into the project
cutl1ne film.c1                      # open it in the editor
cutl1ne check film.c1                # report errors
cutl1ne render film.c1               # export without the editor
```

Running `cutl1ne` with no arguments shows a window to create or open a project. Creating a project also writes `cutl1ne.d.luau` and `.luaurc` beside it, so `luau-lsp` type-checks the file.

A project returns `cutl1ne.project { ... }` with:

- `name`, `width`, `height`, and `fps`, which is a number or a string such as `"30000/1001"`.
- `media`: names for files, relative to the project folder. Importing moves each file into an `assets` folder beside the project file, so the project keeps its media with it; a file whose name is taken there gets a number, such as `Interview 2.mov`. Text is media too, written as `{ text = "Title", size = 96, color = "#ffffff" }`: its words, with `\n` between lines, its size in pixels from 4 to 2000, and its color. Text is set in Inter, each line centered.
- `timeline`: `video` and `audio` lists of tracks. Each track has `clips`, and optionally `height` and `expanded`. A clip has `media`, `at`, `from`, and `to`, and optionally `speed`, from 0.1 to 16: 2 plays twice as fast and half as long, and `link`, a number: clips with the same one move, trim, change speed, and delete together. Times are timecodes (`"00:01:02:12"`), durations such as `"1m30s"`, `"2.5s"`, or `"48f"`, or numbers of seconds.
- Clip properties, optionally. Audio clips have `volume`, from 0 to 2. Video clips have:
  - `opacity`, from 0 to 1.
  - `x` and `y`, from -1 to 1: how far the picture's center moves right and down, as a share of the frame's width and height.
  - `scale`, from 0 to 4: the picture's size, where 1 is the largest that fits the frame.
  - `rotation`, from -360 to 360: degrees clockwise.
  - `exposure`, in stops from -4 to 4, and `temperature` and `tint`, from -1 to 1, which change the light before the picture is shown.
  - `brightness`, `contrast`, and `saturation`, from -1 to 1, where 0 leaves the picture as it is.
  - `lut_strength`, from 0 to 1: how much of the clip's LUT shows.
- A video clip's color, optionally: `input`, how its camera recorded it: `"rec709"`, or Sony's `"slog3_cine"` (S-Log3 in S-Gamut3.Cine) or `"slog3"` (S-Gamut3), which cutl1ne turns into Rec. 709. `lut`, a name in `luts`. And `lift`, `gamma`, and `gain` color wheels, each `{ x, y, master }` from -1 to 1: a hue at the angle of (x, y), red to the right, as much as its distance from the center, and a master that lightens or darkens.
- `luts`: names for .cube LUT files, like `media`; importing a LUT moves it into `assets`.

  Each is a number, or a list of any number of `{ time, value }` points, such as `volume = { { "00:00:01:00", 1 }, { "00:00:03:00", 0 } }`, which glides from one to the next. Point times are in the clip's media, so a curve stays on the same pictures and sounds when the clip is trimmed, cut, or sped up.
- `export`: `path`, `video` (`"h264"`, `"hevc"`, `"av1"`, `"vp9"`, or `"prores"`), `audio` (`"aac"`, `"opus"`, `"flac"`, or `"mp3"`), and `quality`, from 0 (best) to 51.

The file is ordinary code, so it can compute the timeline with functions and loops. The editor keeps your comments and formatting when it saves. If the timeline is built by code, the editor leaves it alone and asks you to change it in the file.

## Using the editor

The start screen lists the 16 most recently opened projects; click one or press Enter on it to open it.

Every change is saved to the project file at once. Ctrl+Z and Ctrl+Shift+Z undo and redo, including changes made in a code editor.

On macOS, use Command (⌘) in place of Ctrl for the shortcuts below, except Ctrl+scroll.

| Action | How |
| --- | --- |
| Import | Drop files on the window, press Ctrl+I, or click **+** in Media and choose what to import. Files move into the project's `assets` folder. Besides video and audio, pictures such as PNG, JPEG, WebP, and SVG go on video tracks and last 5 seconds, or as long as they're trimmed to; animated GIFs loop for as long as their clip lasts. SVG pictures stay sharp at any scale. Transparent parts of pictures show the tracks under them |
| Place a clip | Drag a file onto a track, double-click it, or press Enter in Media. Video goes on a video track and its sound on the audio track with the same number, V2 with A2, linked so they move together. While dragging, the clips it would make show where they'd land; where a track is taken, they go on the next pair where both fit, adding tracks as needed. Drop on the row that adds a track to place it on a new one |
| Scrub | Click or drag on the ruler; ← and → step a frame, Shift steps a second; Home and End |
| Play | The buttons under the Viewer play backward or forward, jump back or forward, and set the playback speed. Right-click a jump button, or press Shift+F10 in the Viewer, to choose how far it jumps; Alt+← and Alt+→ jump too. Space plays and pauses; J, K, and L play backward, pause, and play forward, and pressing J or L again plays faster |
| Cut | S cuts the clips under the playhead, on the selected track or on every track |
| Select | Click a clip to select it. Shift-click or Ctrl-click adds a clip to the selection or takes it out, and dragging across empty track space selects the clips the box touches. Escape clears the selection |
| Move and trim | Drag a clip, or drag its edges; clips snap to the playhead and to other clips. Dragging a selected clip moves every selected clip, by the same time and the same number of tracks. Hold Ctrl while dragging an edge to stretch the clip instead: it keeps its footage and plays slower or faster to fill the new length, up to the clips beside it |
| Link | A video file's picture and sound are linked when placed, marked with a link after their names: they move between tracks together, so a picture moved from V1 to V2 takes its sound from A1 to A2, and trims, speed changes, cuts, and deletes apply to both. Right-click a clip, or press Shift+F10 or Ctrl+L, to **Unlink** them for good |
| Delete | Delete removes the selected clips and those linked to them |
| Tracks | **+ V2** above the top video track and **+ A2** below the bottom audio track add the next track of each kind; drag the grip under a track's name to resize it; ↑ and ↓ select tracks. Right-click a track's name, or press Shift+F10, for **Delete track**; Delete also removes a selected track and its clips |
| Speed | Shift+[ and Shift+] slow down or speed up the selected clip, or choose a speed in the Inspector. A clip keeps its start, and can't grow into the next clip. Audio keeps its pitch |
| Clip properties | The arrow beside a track's name shows a lane for each property of its clips: volume, or opacity, position, scale, rotation, brightness, contrast, and saturation. Where a picture is see-through, smaller than the frame, or moved off its edge, the tracks under it show. Click a lane to add a point, drag points to change them, and double-click or right-click a point to remove it. The Inspector's sliders set the selected clip's properties at the playhead; with the Inspector focused, ↑ and ↓ choose a property and ← and → change it |
| Color | Select a video clip, and the Inspector's Color section grades it. **Input** turns log footage into Rec. 709: choose S-Log3 for footage shot in S-Log3, in the gamut the camera was set to. **LUT** applies a .cube LUT on top of the grade, so a camera's own LUT works too with Input left at Rec. 709; import one from the menu, and set how much shows with LUT strength. The **Lift**, **Gamma**, and **Gain** wheels tint the shadows, midtones, and highlights, and their sliders lighten or darken them; double-click a wheel to center it. Exposure, temperature, and tint are among the properties, so they can change over time. Log footage is read at 16 bits a channel, so grading it doesn't band |
| LUT creator | **Create LUT…** in a clip's LUT menu, or the Panels menu, opens the LUT creator. It grades the frame the Viewer shows, before and after either side of a line you can drag, with the same Input, exposure, white balance, contrast, saturation, and wheels as a clip's grade, plus curves: a master curve, then one each for red, green, and blue. Click a curve to add a point, drag points to shape it, and double-click one to remove it. **Save** writes the look as a .cube LUT in `assets` and adds it to the project's LUTs, ready for any clip; **Export…** writes it anywhere, for other editors |
| Edit in the viewer | Click a clip's picture in the Viewer to select it, and drag it to move it; its center snaps to the frame's. Drag a corner to scale it, or the handle above it to turn it. Hold Shift to move along one axis, or to turn in steps of 15°. After you click a picture, the arrow keys move it a pixel, or ten with Shift; press Escape or click elsewhere, and they move the playhead again. Like the Inspector's sliders, this changes the whole clip, or sets a point at the playhead on a property that has points |
| Text | Click **+** in Media and choose **Text**, or press Ctrl+T, to add a text clip at the playhead. The Inspector edits its words, size, and color, and the Viewer shows each change as you type; double-click text in the Viewer to type on it there, with the word you clicked selected. Click the text to move the caret, and press Escape or click elsewhere to stop. Like other pictures, text can be moved, scaled, turned, and faded over time |
| Zoom | Ctrl+scroll, or + and − |
| Export | The Export button, or Ctrl+E, opens the Export panel; see below |
| Edit as code | The code button, or Ctrl+Shift+E |
| Settings | The gear button, or Ctrl+, |

Later video tracks cover earlier ones: V2 plays over V1. Tab, Shift+Tab, and F6 move between panels.

Arrange the panels as you like. Drag a panel by its title to move it: drop it on a side of another panel to split that panel, on its middle to swap the two, or near an edge of the window to run it along that edge. Drag the gaps between panels to resize them. Alt+Shift and an arrow key moves the focused panel to that edge of the window. To hide a panel, use the × at the right of its title, or Alt+Shift+H for the focused panel; the panels beside it take its space. The Panels button at the top right, or Alt+Shift+P, lists the panels with a check beside those shown; choose one to hide it, or to show it again where it was. The arrangement is kept for next time, unless Settings › Layouts names another to open with.

Any panel can have a window of its own, such as the Viewer on a second display: drag it by its title out of the main window, use the button beside its ×, choose **Open … in new window** in the Panels menu, or press Alt+Shift+W. Media dragged from one window to another lands where it's dropped. The button at the right of its title, Alt+Shift+W, or closing the window puts the panel back where it was. Panels' windows open where they were next time.

### Exporting

The Export panel sets where the file goes and its video codec, audio codec, and quality, which are saved in the project's `export` table. **Export** starts an export in the background; several can run at once. The panel lists this session's exports with their progress, and **Cancel** stops the running ones. While exports run, a ring around the Export button shows their combined progress, and resting the pointer on the button lists them.

### Settings

Settings has these sections:

- **Appearance:** follow the system's light or dark theme, or choose one.
- **Keyboard shortcuts:** each action can have two key combinations. Click a key, or press Enter on it, then press the new keys; keys another action had move to this one. Delete removes a key, and **Reset** restores an action's keys. Tab, the arrows, Enter, Escape, and Shift+F10 move around the editor and can't be reassigned.
- **New projects:** the frame size and rate that new projects start with.
- **Export:** the codecs, file type, quality, and folder that new projects start with.
- **Layouts:** switch to a built-in or saved panel layout, save the current one under a name, and choose the layout cutl1ne opens with.
- **Code editor:** the command **Edit as code** runs. Left empty, it uses `$VISUAL`, `$EDITOR`, or the desktop's default application. Terminal editors such as `nvim` open in `$TERMINAL`, or the first installed of foot, Ghostty, kitty, Alacritty, WezTerm, GNOME Terminal, Konsole, and xterm.
- **About:** the version, the license, and the components cutl1ne is built with, with their licenses.

Settings are saved as they change, in a `settings` file of `key = value` lines in cutl1ne's data folder, such as `~/.local/share/cutl1ne/settings`. It holds only what differs from the defaults. Set `CUTL1NE_FONT=/path/to/font.ttf` to replace the bundled Inter.

Capture a frame with `nix run .#dev -- --capture out.png 2560 1600 dark 2 [PROJECT.c1] [FRAME]`: width and height are output pixels, followed by the theme, the display scale, a project to open, and the frame to show. Set `CUTL1NE_REDUCED_MOTION=1` to turn off scrolling animations, or `CUTL1NE_TRACE_INPUT=1` to print each frame's timing and how far it trails the newest pointer motion.

## License

cutl1ne is released under the [MIT License](LICENSE). Builds from the Nix flake link an FFmpeg built with GPL-licensed components, so those binaries are distributed under the terms of the GNU GPL. Settings › About lists the components cutl1ne is built with and their licenses.
