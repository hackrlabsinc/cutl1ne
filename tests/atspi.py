"""Drive the running editor as a separate Linux accessibility client."""

import os
import re
import subprocess
import time

import pyatspi as spi
from gi.repository import GLib

work = os.environ["CUTL1NE_WORK"]
project = os.path.join(work, "demo.c1")


def wait(check, description, seconds=8):
    until = time.monotonic() + seconds
    while time.monotonic() < until:
        while GLib.MainContext.default().iteration(False):
            pass
        try:
            result = check()
        except (GLib.GError, AttributeError, TypeError) as error:
            # Nodes are replaced when the tree changes shape; look them up again.
            if isinstance(error, GLib.GError) and "does not exist" not in str(error):
                raise
            result = None
        if result:
            return result
        time.sleep(0.02)
    raise AssertionError(description)


def find(parent, name):
    return next((child for child in parent if child and child.name == name), None)


def state(node, flag):
    return node.getState().contains(flag)


def keys(*names):
    subprocess.run(["xdotool", "key", "--delay", "40", *names], check=True)


def pointer(*steps):
    subprocess.run(["xdotool", *steps, "sleep", "0.2"], check=True)


def source():
    with open(project) as file:
        return file.read()


app = wait(lambda: find(spi.Registry.getDesktop(0), "cutl1ne"), "application registration")
window = wait(lambda: find(app, "cutl1ne"), "window registration")


def panel(name):
    return find(window, name)


def bin():
    return find(panel("Media"), "Media files")


def track(name):
    return find(panel("Timeline"), name)


def clips(name):
    return [clip.name for clip in track(name)]


def playhead():
    return find(panel("Viewer"), "Playhead").queryValue()


def notice():
    return next((child.name for child in window if child.getRole() == spi.ROLE_NOTIFICATION), "")


def act(node):
    action = node.queryAction()
    assert action.doAction(0), node.name


# Importing: `cutl1ne import` added three files; each is read in the background.
assert all(panel(name).getRole() == spi.ROLE_PANEL for name in ("Media", "Viewer", "Inspector", "Timeline"))
wait(lambda: [c.name for c in bin()] == ["interview_a", "notes", "room_tone"], "imported files are listed")
wait(lambda: [c.description for c in bin()] == ["0:03, 1920 × 1080", "Can't read this file", "1:35, audio"], "files are read in the background")
inspector = lambda: [c.name for c in panel("Inspector")]
wait(lambda: "Resolution: 1920 × 1080" in inspector() and "Video: H.264" in inspector(), "the first file is selected and described")
assert [t.name for t in panel("Timeline") if t.getRole() == spi.ROLE_LIST_BOX] == ["V1", "A1"]

wid = subprocess.check_output(["xdotool", "search", "--name", "cutl1ne"], text=True).splitlines()[-1]
subprocess.run(["xdotool", "windowfocus", "--sync", wid], check=True)
wait(lambda: state(bin()[0], spi.STATE_FOCUSED), "the selected file has focus")

# Multi-track: Enter places a file's picture on V1 and its sound on A1, and saves the project.
keys("Return")
wait(lambda: clips("V1") == ["interview_a"] and clips("A1") == ["interview_a"], "Enter places video and linked audio")
wait(lambda: source().count('media = "interview_a"') == 2, "the timeline is written to the project file")
wait(lambda: playhead().maximumValue == 72, "the timeline is three seconds long")

# Scrubbing: arrows step frames, Shift steps seconds, the ruler and AT-SPI set the playhead.
# Placing a clip moves focus to the Timeline; the Viewer is two panels back.
keys("shift+Tab", "shift+Tab")
wait(lambda: state(find(panel("Viewer"), "Playhead"), spi.STATE_FOCUSED), "Shift+Tab reaches the playhead")
keys("Right", "Right", "Right")
wait(lambda: playhead().currentValue == 3, "Right steps one frame")
keys("shift+Right")
wait(lambda: playhead().currentValue == 27, "Shift+Right steps one second")
pointer("mousemove", "--window", wid, "160", "572", "click", "1")
wait(lambda: playhead().currentValue == 12, "clicking the ruler moves the playhead")
pointer("mousemove", "--window", wid, "160", "572", "mousedown", "1", "mousemove", "--window", wid, "208", "572", "mouseup", "1")
wait(lambda: playhead().currentValue == 24, "dragging on the ruler scrubs")
playhead().currentValue = 6
wait(lambda: playhead().currentValue == 6, "AT-SPI sets the playhead")

# Playback: Space plays from the playhead and pauses.
keys("space")
wait(lambda: playhead().currentValue >= 20, "Space plays")
keys("space")
paused = wait(lambda: playhead().currentValue, "playback reports a position")
time.sleep(0.3)
wait(lambda: playhead().currentValue == paused, "Space pauses")
assert not state(find(panel("Viewer"), "Play"), spi.STATE_CHECKED)

# Transport: jumps stop at the ends; Play backwards plays toward the start; the speed menu sets the speed.
# Opening a menu rebuilds the tree, so panels are looked up again each time.
playhead().currentValue = 48
wait(lambda: playhead().currentValue == 48, "seek to two seconds")
act(find(panel("Viewer"), "Jump back 5 seconds"))
wait(lambda: playhead().currentValue == 0, "Jump back stops at the start")
act(find(panel("Viewer"), "Jump forward 5 seconds"))
wait(lambda: playhead().currentValue == 72, "Jump forward stops at the end")
# The speed menu sets the speed. A quarter speed gives backward playback twelve
# seconds, so it's still playing however slowly the checks below run.
act(find(panel("Viewer"), "Playback speed, 1×"))
speeds = wait(lambda: find(window, "Playback speed"), "the speed button opens the speeds")
assert [item.name for item in speeds] == ["0.25×", "0.5×", "1×", "1.5×", "2×", "4×"]
act(find(speeds, "0.25×"))
wait(lambda: find(panel("Viewer"), "Playback speed, 0.25×") is not None, "choosing 0.25× sets the speed")
act(find(panel("Viewer"), "Play backwards"))
wait(lambda: state(find(panel("Viewer"), "Play backwards"), spi.STATE_CHECKED), "Play backwards reports that it's playing")
wait(lambda: playhead().currentValue < 72, "Play backwards plays toward the start")
act(find(panel("Viewer"), "Play backwards"))
wait(lambda: not state(find(panel("Viewer"), "Play backwards"), spi.STATE_CHECKED), "and pauses when pressed again")
act(find(panel("Viewer"), "Playback speed, 0.25×"))
act(wait(lambda: find(find(window, "Playback speed") or [], "1×"), "the speeds open again"))
wait(lambda: find(panel("Viewer"), "Playback speed, 1×") is not None, "and 1× sets it back")

# Cutting: S cuts every track at the playhead; Delete removes the selected clip; undo and redo follow.
playhead().currentValue = 36
wait(lambda: playhead().currentValue == 36, "seek to the middle")
keys("Escape", "s")
wait(lambda: clips("V1") == ["interview_a"] * 2 and clips("A1") == ["interview_a"] * 2, "S cuts video and audio")
wait(lambda: notice().startswith("Cut 2 clips at 00:00:01:12"), "the cut is announced")
act(track("V1")[1])
wait(lambda: state(track("V1")[1], spi.STATE_SELECTED) and track("V1")[1].description == "Starts 00:00:01:12, length 00:00:01:12, linked", "AT-SPI selects the second half, linked to its sound")
keys("Delete")
wait(lambda: clips("V1") == ["interview_a"] and clips("A1") == ["interview_a"], "Delete removes the clip and its linked sound")
keys("ctrl+z")
wait(lambda: clips("V1") == ["interview_a"] * 2, "Ctrl+Z restores it")
keys("ctrl+shift+z")
wait(lambda: clips("V1") == ["interview_a"], "Ctrl+Shift+Z removes it again")
keys("ctrl+z")
wait(lambda: clips("V1") == ["interview_a"] * 2, "and Ctrl+Z restores it again")

# Track resizing: dragging the grip under V1's header makes it 40 px taller.
pointer("mousemove", "--window", wid, "60", "704", "mousedown", "1", "mousemove", "--window", wid, "60", "724", "mousemove", "--window", wid, "60", "744", "mouseup", "1")
wait(lambda: "height = 96" in source(), "the new track height is saved")

# Speed: Shift+] speeds up the selected clip; the Inspector's choices set it
# directly. A clip keeps its start and plays shorter or longer.
act(track("V1")[1])
wait(lambda: state(track("V1")[1], spi.STATE_SELECTED), "the second half is selected")
keys("shift+bracketright")
wait(lambda: len(re.findall(r'speed = 1\.25, link = 2 }', source())) == 2, "Shift+] speeds the clip and its linked sound up, and the speed is saved")
double = wait(lambda: find(panel("Inspector"), "2× speed"), "the Inspector offers speeds")
act(double)
wait(lambda: state(find(panel("Inspector"), "2× speed"), spi.STATE_CHECKED), "the Inspector sets 2×")
wait(lambda: track("V1")[1].description == "Starts 00:00:01:12, length 00:00:00:18, linked", "the clip keeps its start and plays in half the time")
# The first half can't slow down: it would run into the second.
act(track("V1")[0])
wait(lambda: not state(find(panel("Inspector"), "0.5× speed"), spi.STATE_ENABLED), "speeds without room are disabled")

# Linking: a clip's menu unlinks it from its sound, for good.
act(track("V1")[1])
keys("shift+F10")
clip_menu = wait(lambda: find(window, "Clip menu"), "Shift+F10 opens the selected clip's menu")
assert [item.name for item in clip_menu] == ["Unlink", "Delete"]
act(find(clip_menu, "Unlink"))
wait(lambda: track("V1")[1].description == "Starts 00:00:01:12, length 00:00:00:18" and track("A1")[1].description == "Starts 00:00:01:12, length 00:00:00:18", "Unlink unlinks the picture and its sound")
wait(lambda: "link = 2" not in source(), "and the file no longer links them")
keys("shift+F10")
wait(lambda: [item.name for item in find(window, "Clip menu") or []] == ["Delete"], "an unlinked clip's menu only deletes")
keys("Escape")

# Track menu: a new track's menu deletes it, and undo brings it back.
act(find(panel("Timeline"), "Add video track"))
wait(lambda: track("V2") is not None, "Add video track adds V2")
keys("shift+F10")
menu = wait(lambda: find(window, "Track menu"), "Shift+F10 opens the selected track's menu")
assert [item.name for item in menu] == ["Delete track"]
keys("Return")
wait(lambda: track("V2") is None and find(window, "Track menu") is None, "Delete track removes V2 and closes the menu")
wait(lambda: notice() == "Deleted V2", "deleting a track says so")
keys("ctrl+z")
wait(lambda: track("V2") is not None, "Ctrl+Z brings the track back")
keys("ctrl+shift+z")
wait(lambda: track("V2") is None, "Ctrl+Shift+Z deletes it again")

# Clip properties: the Inspector's sliders, in percent, set a selected clip's opacity and volume.
act(track("V1")[0])
opacity = wait(lambda: find(panel("Inspector"), "Opacity"), "a selected video clip shows its opacity")
assert opacity.queryValue().currentValue == 100
opacity.queryValue().currentValue = 50
wait(lambda: "opacity = 0.5" in source(), "setting the opacity saves it")
# Color: the Input menu turns log footage into Rec. 709, and the wheels set a grade.
act(find(panel("Inspector"), "Input, Rec. 709"))
inputs = wait(lambda: next((c for c in window if c.name == "Input" and c.getRole() == spi.ROLE_MENU), None), "the Input button opens its menu")
assert [(item.name, state(item, spi.STATE_CHECKED)) for item in inputs] == [("Rec. 709", True), ("S-Log3 · S-Gamut3.Cine", False), ("S-Log3 · S-Gamut3", False)]
act(find(inputs, "S-Log3 · S-Gamut3.Cine"))
wait(lambda: 'input = "slog3_cine"' in source(), "choosing S-Log3 saves the clip's input")
wait(lambda: find(panel("Inspector"), "Input, S-Log3 · S-Gamut3.Cine"), "and the button shows it")
amount = wait(lambda: find(panel("Inspector"), "Gain amount"), "the Inspector has color wheels")
amount.queryValue().currentValue = 50
wait(lambda: "gain = { 0.5, 0, 0 }" in source(), "a wheel's amount, at its hue, saves the clip's gain")
assert find(panel("Inspector"), "LUT, None") is not None
act(track("A1")[0])
volume = wait(lambda: find(panel("Inspector"), "Volume"), "a selected audio clip shows its volume")
volume.queryValue().currentValue = 150
wait(lambda: "volume = 1.5" in source(), "setting the volume saves it")

# Project files: Edit as code opens the file; edits made there reload, including mistakes.
act(find(window, "Edit as code"))
wait(lambda: os.path.exists(os.path.join(work, "opened")), "the code editor starts")
with open(os.path.join(work, "opened")) as file:
    assert file.read().strip() == project
good = source()
with open(project, "w") as file:
    file.write(good.replace("speed = 2 }", "speed = 2,, }"))
wait(lambda: notice().startswith("demo.c1:"), "a mistake in the file is reported")
with open(project, "w") as file:
    file.write(good.replace("height = 96", "height = 120"))
wait(lambda: notice() == "Reloaded demo.c1", "the corrected file reloads")
assert clips("V1") == ["interview_a"] * 2

# Exporting: the Export button opens the Export panel, whose Export button
# encodes the timeline in the background, and which lists each export.
def export_panel():
    return next((child for child in window if child and child.getRole() == spi.ROLE_DIALOG and child.name == "Export"), None)


act(find(window, "Export"))
wait(export_panel, "the Export button opens the Export panel")
assert find(export_panel(), "Video codec") and find(export_panel(), "Quality")
act(find(export_panel(), "Export"))
wait(lambda: find(window, "Export progress") or notice().startswith("Exported"), "the export starts")
wait(lambda: notice() == "Exported " + os.path.join(work, "demo.mp4"), "the export finishes", seconds=120)
wait(lambda: find(find(export_panel(), "Exports"), "demo.mp4, done"), "the panel lists the finished export")
act(find(window, "Export"))
wait(lambda: export_panel() is None, "the Export button closes the panel")
duration = float(subprocess.check_output(["ffprobe", "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", os.path.join(work, "demo.mp4")], text=True))
# 1.5 s, then the second half's picture and sound together at 2×.
assert abs(duration - 2.25) < 0.2, duration
assert re.search(r"video = \"h264\"", source())

# Settings: changes save to the settings file as they're made.
settings_path = os.path.join(work, "data", "cutl1ne", "settings")


def settings_text():
    if not os.path.exists(settings_path):
        return ""
    with open(settings_path) as file:
        return file.read()


def settings():
    return next((child for child in window if child and child.getRole() == spi.ROLE_DIALOG and child.name == "Settings"), None)


def section(name):
    act(wait(lambda: find(find(settings(), "Sections"), name), "the " + name + " tab"))
    return wait(lambda: find(settings(), name), name + " shows")


act(find(window, "Settings"))
wait(settings, "the Settings button opens Settings")
section("Appearance")
act(wait(lambda: find(find(find(settings(), "Appearance"), "Theme"), "Light"), "the Light theme"))
wait(lambda: "appearance = light" in settings_text(), "choosing Light saves it")

# A shortcut takes the next keys pressed, and the editor uses them at once.
section("Keyboard shortcuts")
act(wait(lambda: find(find(find(settings(), "Keyboard shortcuts"), "Cut at playhead"), "Key 1: S"), "Cut's first key"))
wait(lambda: find(find(find(settings(), "Keyboard shortcuts"), "Cut at playhead"), "Key 1: press the new keys"), "the shortcut waits for new keys")
keys("x")
wait(lambda: "key.cut = X" in settings_text(), "the new keys are saved")
keys("Escape")
wait(lambda: settings() is None, "Escape closes Settings")
keys("x")
wait(lambda: notice().startswith("Cut ") or notice().startswith("No clip"), "the new keys cut")

# Layouts: the current arrangement saves under a name, and comes back in the list.
act(find(window, "Settings"))
wait(settings, "Settings opens again")
section("Layouts")
# From the sections, Tab reaches the list, Use, then the name field.
keys("Tab", "Tab", "Tab")
wait(lambda: state(find(find(settings(), "Layouts"), "Save the current layout as"), spi.STATE_FOCUSED), "Tab reaches the layout name field")
keys("M", "i", "n", "e")
wait(lambda: find(find(settings(), "Layouts"), "Save the current layout as").queryText().getText(0, -1) == "Mine", "typing names the layout")
act(wait(lambda: find(find(settings(), "Layouts"), "Save"), "the Save button"))
wait(lambda: re.search(r"^layout = \S+ Mine$", settings_text(), re.M), "the layout is saved")
wait(lambda: find(find(find(settings(), "Layouts"), "Layouts"), "Mine"), "the saved layout is listed")
keys("Escape")
wait(lambda: settings() is None, "Escape closes Settings again")

# Text: Media's + menu adds a text clip, whose words and color the Inspector edits.
act(find(panel("Media"), "Add to Media"))
add_menu = wait(lambda: find(window, "Add to Media"), "the + button opens its menu")
assert [item.name for item in add_menu] == ["Import video…", "Import audio…", "Import images…", "Text"]
act(find(add_menu, "Text"))
words = wait(lambda: find(panel("Inspector"), "Text"), "a new text clip shows its words in the Inspector")
assert words.getRole() == spi.ROLE_ENTRY and words.queryText().getText(0, -1) == "Title"
wait(lambda: 'text = { text = "Title", size = 96, color = "#ffffff" }' in source(), "the text is saved in the media table")
act(find(panel("Inspector"), "Yellow"))
wait(lambda: 'color = "#ffd60a"' in source(), "choosing a color changes the text's color")
wait(lambda: state(find(panel("Inspector"), "Yellow"), spi.STATE_CHECKED), "and shows it as chosen")

# Panels: a panel's Hide button hides it, and the Panels menu shows it again.
act(find(panel("Media"), "Hide Media"))
wait(lambda: panel("Media") is None, "Hide Media hides the Media panel")
act(find(window, "Panels"))
panels_menu = lambda: next((c for c in window if c.name == "Panels" and c.getRole() == spi.ROLE_MENU), None)
wait(panels_menu, "the Panels button opens its menu")
assert [(item.name, state(item, spi.STATE_CHECKED)) for item in panels_menu()][:5] == [("Media", False), ("Viewer", True), ("Inspector", True), ("Timeline", True), ("LUT creator", False)]
act(find(panels_menu(), "Media"))
wait(lambda: panel("Media") is not None and bin() is not None, "choosing Media brings it back")

# Windows: the Panels menu moves the focused panel to a window of its own,
# and its Return button brings it back.
act(find(window, "Panels"))
act(find(wait(panels_menu, "the Panels menu opens again"), "LUT creator"))
wait(lambda: find(panel("LUT creator"), "Save"), "the LUT creator opens beside the Inspector")
act(find(panel("LUT creator"), "Save"))
wait(lambda: re.search(r'^\tluts = \{\n\t\tlook = "assets/Look\.cube"', source(), re.M), "Save adds the look to the project's LUTs")
act(find(window, "Panels"))
act(wait(lambda: find(panels_menu(), "Open LUT creator in new window"), "the menu offers a window for the focused panel"))
own = wait(lambda: find(app, "LUT creator"), "the LUT creator gets a window of its own")
assert panel("LUT creator") is None and find(find(own, "LUT creator"), "Save")
act(find(find(own, "LUT creator"), "Return to main window"))
wait(lambda: find(app, "LUT creator") is None and panel("LUT creator") is not None, "Return puts it back in the main window")
act(find(panel("LUT creator"), "Hide LUT creator"))
wait(lambda: panel("LUT creator") is None, "and Hide hides it")

print("cutl1ne: imported files are read; Enter places video with linked audio and saves; arrows, Shift, ruler clicks and drags, and AT-SPI scrub; Space plays and pauses; S cuts; Delete takes linked sound too, undo and redo; Unlink unlinks; dragging resizes a track; Shift+] and the Inspector change a clip's speed; Edit as code opens the file and outside edits reload; Export writes a 2.25 s file; Settings saves the theme, a new shortcut that works at once, and a named layout; panels hide and show again, and move to windows of their own and back; new text is saved and recolored; a clip's input and wheels are saved")
