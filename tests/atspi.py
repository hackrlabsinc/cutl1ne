"""Drive the running editor as a separate Linux accessibility client."""

import subprocess
import time

import pyatspi as spi
from gi.repository import GLib


def wait(check, description):
    until = time.monotonic() + 8
    while time.monotonic() < until:
        while GLib.MainContext.default().iteration(False):
            pass
        try:
            result = check()
        except GLib.GError as error:
            if "does not exist" not in str(error):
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


app = wait(lambda: find(spi.Registry.getDesktop(0), "cutl1ne"), "application registration")
window = wait(lambda: find(app, "Untitled project"), "window registration")
panels = [find(window, name) for name in ("Media", "Viewer", "Inspector", "Timeline")]
assert all(panel and panel.getRole() == spi.ROLE_PANEL for panel in panels)
assert panels[0].description == "No media. Import clips to start editing."
tracks = find(panels[3], "Tracks")
assert tracks.getRole() == spi.ROLE_LIST_BOX and [t.name for t in tracks] == ["V2", "V1", "A1", "A2"]

wid = subprocess.check_output(["xdotool", "search", "--name", "cutl1ne"], text=True).splitlines()[-1]
subprocess.run(["xdotool", "windowfocus", "--sync", wid], check=True)
wait(lambda: state(panels[0], spi.STATE_FOCUSED), "Media starts focused")

keys("Tab")
wait(lambda: state(panels[1], spi.STATE_FOCUSED) and not state(panels[0], spi.STATE_FOCUSED), "Tab moves to Viewer")
keys("Tab", "Tab")
wait(lambda: state(find(tracks, "V1"), spi.STATE_FOCUSED), "Tab reaches the timeline's selected track")
keys("Down")
wait(lambda: state(find(tracks, "A1"), spi.STATE_SELECTED) and state(find(tracks, "A1"), spi.STATE_FOCUSED), "Down selects the next track")
keys("Tab")
wait(lambda: state(panels[0], spi.STATE_FOCUSED), "Tab wraps to Media")
keys("shift+Tab")
wait(lambda: state(find(tracks, "A1"), spi.STATE_FOCUSED), "Shift+Tab returns to the timeline")
keys("F6")
wait(lambda: state(panels[0], spi.STATE_FOCUSED), "F6 also cycles panels")

# The default window is 1280 × 800; the Inspector spans x 988–1272 above the timeline.
subprocess.run(["xdotool", "mousemove", "--window", wid, "1100", "200", "click", "1"], check=True)
wait(lambda: state(panels[2], spi.STATE_FOCUSED), "clicking the Inspector focuses it")
subprocess.run(["xdotool", "mousemove", "--window", wid, "1100", "200", "mousedown", "1",
                "mousemove", "--window", wid, "640", "200", "mouseup", "1", "sleep", "0.3"], check=True)
wait(lambda: True, "flush pointer events")
assert state(panels[2], spi.STATE_FOCUSED), "a press that ends on another panel focuses nothing"

action = find(tracks, "A2").queryAction()
assert action.getName(0) == "activate" and action.doAction(0)
wait(lambda: state(find(tracks, "A2"), spi.STATE_SELECTED), "AT-SPI selects a track")
print("cutl1ne: four labelled panels and a Tracks list; Tab, Shift+Tab and F6 cycle panels; arrows select tracks; clicks focus panels; AT-SPI selects tracks")
