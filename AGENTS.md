# cutl1ne

A native video editor in Zig, built on [ChezUI](https://github.com/hackrlabsinc/chezui). See `README.md` for building, running, and the development commands.

## Where UI code belongs

Build reusable interface components in ChezUI, not here. That covers controls, lists, panels, drawing primitives, and canvas features such as images. cutl1ne composes those components and owns only editor behavior: projects, media, the timeline, and playback.

When a feature needs a new or changed component:

1. Implement it in ChezUI with tests, an explorer specimen, and its accessibility, then run ChezUI's checks (`nix run .#check` and `nix run .#test-atspi`).
2. Push ChezUI's `main`.
3. Here, run `nix flake update chezui` so the packaged build uses the new revision, and commit the updated `flake.lock`.
4. Use the component in cutl1ne. Development builds read the sibling `../chezui` checkout, so keep it on the pushed revision.

## Platforms

cutl1ne runs on Linux; Windows and macOS are planned (see "Platforms" in `README.md`). Use SDL3 for windows, input, dialogs, files, threads, and audio, and keep calls to the operating system in a small module per concern, such as `src/code_editor.zig`, rather than spreading them through editor code. Accessibility goes through ChezUI.

## Checks

Before committing, run `nix run .#check` and `nix run .#test-atspi`. Run `nix flake check` after updating `flake.lock`.
