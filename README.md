# cutl1ne

A native video editor for Linux, built in Zig on [ChezUI](https://github.com/hackrlabsinc/chezui). It renders with SDL3's GPU renderer and exposes its interface to assistive technology over AT-SPI.

The editor is a skeleton for now: a window with the Media, Viewer, Inspector, and Timeline panels and keyboard navigation between them. Importing and editing media come next.

![The editor in the dark theme](design/previews/editor-dark-1x.png)

## Requirements

- Zig 0.17.0
- SDL 3.4 and SDL3_ttf development files
- On Linux, `pkg-config` and the GLib, ATK, and ATK bridge development files
- A ChezUI checkout next to this one, at `../chezui`

```sh
git clone git@github.com:hackrlabsinc/chezui.git ../chezui
zig build run
```

If SDL3 is outside the default search paths, pass `-Dsdl-include=DIR -Dsdl-lib=DIR -Dttf-prefix=DIR` to `zig build`.

### With Nix

The flake pins the toolchain and SDL3. `nix run .` builds and opens the packaged editor, using the ChezUI revision in `flake.lock`; `nix flake update chezui` moves it to the latest `main`. `nix develop` opens a shell with the tools. With nix-direnv, run `direnv allow` once instead.

From the repository root, these commands build against your `../chezui` checkout:

| Command | Purpose |
| --- | --- |
| `nix run .#dev` | Build and open the editor; arguments go to the editor |
| `nix run .#build` | Build into `zig-out` |
| `nix run .#test` | Run the layout and navigation tests |
| `nix run .#test-atspi` | Open the editor on an isolated display and drive it as a separate accessibility client |
| `nix run .#fmt` / `.#fmt-check` | Format or check Zig and Nix files |
| `nix run .#check` | Check formatting, run the tests, and render one frame headlessly |
| `nix flake check` | Build and check the package in the Nix sandbox |

## Using the editor

Tab and Shift+Tab move between the panels, and so does F6. In the Timeline, ↑ and ↓ select a track. Clicking a panel focuses it.

The editor follows the system's light or dark appearance. Set `CUTL1NE_FONT=/path/to/font.ttf` to replace the bundled Inter.

Capture a frame with `nix run .#dev -- --capture out.png 2560 1600 dark 2`: width and height are output pixels, followed by the theme and the display scale.
