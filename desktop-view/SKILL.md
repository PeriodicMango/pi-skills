---
name: desktop-view
description: "See and read any window on a remote Windows host over ssh - list what windows are open (title, class, position, size) or capture one window's pixels. Captures the window's own pixels via PrintWindow, so occlusion and off-screen placement do not matter. Use when a task needs to SEE something rendered on a Windows machine instead of asking the user to screenshot it, including verifying a GUI, theme or layout change, reading an on-screen state or an error dialog, checking whether a window is open, minimized or where it sits, doing pixel-level measurement of anything displayed, or finding a window before automating it."
compatibility: "Needs ssh to a Windows host that gives a POSIX-ish shell exposing the Windows drives (WSL is the tested path), PowerShell 5.1+ on that host, and the ability to run ssh from wherever the agent runs. Configure WIN_SSH_TARGET and WIN_TMP before first use."
---

# Seeing a Windows desktop from another machine

If you have ssh access to a Windows box, you can **read its screen yourself** rather than
asking the user to take a screenshot and describe it. Everything goes through one driver
script, so there is nothing machine-specific to remember.

Do not claim you cannot see the screen. Read the boundaries below and state them
accurately, but the default is: *look, don't ask.*

## Configure once

```bash
cp <skill dir>/config.example ~/.config/pi-desktop-view/config
$EDITOR ~/.config/pi-desktop-view/config      # set WIN_SSH_TARGET and WIN_TMP
```

`WIN_SSH_TARGET` is the ssh target (`me@host` or an `~/.ssh/config` alias), `WIN_TMP` is a
temp directory on the Windows side — give it as `C:/Users/you/AppData/Local/Temp` or as
`/mnt/c/Users/you/AppData/Local/Temp` (the driver derives the other form and tells you if
the far side cannot see it). `~/.config` is preferred over a config inside the skill
directory because reinstalling the skill would wipe the latter.

If any command below reports `WIN_SSH_TARGET is not set`, that is the fix.

## Step 1 — what is on the desktop (text only, zero pixels)

```bash
<skill dir>/scripts/winshot.sh list
```

One line per visible top-level window:

```
<hwnd>|<class>|<window title>|<x>,<y>,<w>,<h>
```

- Always do this first. It is how you get the exact title substring for step 2, and often it
  answers the question outright ("is it running", "which window is that", "where did it
  move to") with no pixels and no privacy cost.
- A rect of `-32000,-32000,237,39` means **minimized**.
- Window titles are the windows' own text, so one line can be a whole browser tab title or a
  full file path.

## Step 2 — geometry you should check before trusting any coordinate

```bash
<skill dir>/scripts/winshot.sh screen
```

Prints the virtual desktop bounds, every monitor's bounds and DPI, **this process's DPI
awareness**, and which coordinate space `list` and `shot` report in. Do this before
comparing coordinates from two programs: a DPI-unaware process sees a *virtualized*
coordinate space while a per-monitor-aware one sees physical pixels, so the same window has
different numbers depending on who is asking. Multi-monitor virtual desktops routinely have
negative origins and monitor origins that do not match either monitor's width, so do not
assume a single screen.

`win_shot.ps1` makes itself **per-monitor DPI aware v2** by default, so every coordinate it
prints — `list`, `RECT`, `SIZE` — is in physical pixels, and screenshots are no longer
clipped on a scaled display. The `CAPTURE|requested=...|granted=...|coords=...` line says
which level it actually got.

`--virtualized` on `shot` (or `-Virtualized` on the script) opts back into the DPI-unaware
space. Use it when the numbers have to line up with another DPI-unaware program — Rainmeter
skin geometry, for example: a Rainmeter `.ini` says a skin is 409 px wide, and in
`--virtualized` mode the capture comes back 409 px wide, while the default mode reports the
614 px it occupies on a 150% display. Do not use it on a DPI-aware app (browser, terminal):
those get clipped, which is the old behaviour the mode exists to avoid.

## Step 3 — capture one window

```bash
<skill dir>/scripts/winshot.sh shot "<substring of the title>" out.png
<skill dir>/scripts/winshot.sh shot "<substring>" out.png 20     # with a 20px screen ring
```

Then read `out.png` with the image-reading tool. Matching is a case-sensitive substring of
the window title; when several windows match, all are printed and the largest is captured.

The script reports `PRINTWINDOW` (must be `True`), `RECT` (window rect and DWM visible
frame, both physical), `TARGET` (the target process's own DPI awareness, which decides the
pixel scale), `VISIBLE` (how much of the window is inside the desktop), and `SIZE`:

```
SIZE|requested=2560x1528|actual=2560x1528|dpi=144|target_awareness=2|status=full|dst=0,0
```

`status=full` means the whole window was rendered. Anything else is also printed as a
`TRUNCATED|visible=...|window=...|reason=...` line, the PNG is still written, and the
command **exits 3** instead of 0. Read that line before using the image: it means the file
is a partial view, not the window. `status=clipped` means DWM would not paint part of the
window even at a larger bitmap; `truncated` means the painted area came back smaller than
the frame; `offscreen` means the window sits entirely outside the desktop and no image is
written at all.

A window larger than the desktop is handled honestly rather than silently: if DWM composed
the off-screen part it comes back complete (`status=full`), and if it did not, the image is
cut to the visible part and reported as truncated.

Exit codes: `0` full image, `1` usage/configuration, `2` the capture failed, `3` partial
image.

## Why PrintWindow and not CopyFromScreen

`scripts/win_shot.ps1` uses `PrintWindow(hwnd, hdc, 2)`. **Do not replace it with
`Graphics.CopyFromScreen`.** CopyFromScreen captures the composited screen, so it returns
whatever window is stacked on top of the target — an image meant to show one application
can come back full of a different one, including whatever private thing the user has open.

- `PrintWindow` asks the target window itself, so occlusion and even off-screen placement do
  not matter.
- Flag `2` is `PW_RENDERFULLCONTENT` and is **required** for DWM-composited windows;
  without it you get a blank bitmap.
- Consequence for interpretation: you get the window's own pixels, so a semi-transparent or
  layered window composites against black rather than against the desktop behind it. Trust
  these captures for **geometry and text**, not for "does it look right over the wallpaper".

## Sizing is measured, not assumed

The bitmap is allocated **larger** than the measured window (64 px of slack), pre-filled
with a sentinel colour, then `PrintWindow` runs and the painted extent is measured. If the
content reached the far edge the bitmap was too small, so it doubles and retries, up to
three times. The final image is cropped to the DWM visible frame at the bitmap origin, then
checked against that frame; a shortfall is reported, never swallowed.

Two things that look like bugs and are not:

- The crop is the **DWM extended frame**, not the bounding box of coloured pixels.
  `PrintWindow` fills the invisible resize border with opaque black, so a bounding box would
  keep a black band down the right and bottom of every maximized window.
- A **DPI-unaware target** (Rainmeter) is stretched by DWM at composition time and paints
  its own unscaled pixels. Its capture therefore comes back at the app's pixel size (409 px,
  not 614 px) and is still complete. The script derives that factor from the target's
  awareness and the monitor DPI; do not "fix" the smaller number.

## Consent boundary — read this before capturing

- **Window-only capture is the sanctioned default.** It returns exactly one window's pixels.
- `-Pad <n>` adds a screen-grabbed ring around the window, and **that ring contains whatever
  is stacked there**, including other windows. Only use it when the surroundings are the
  thing under discussion, and say so.
- Full-screen capture is a different consent tier: it hands you everything currently visible.
  Ask first, every time.
- `list` reveals window titles, i.e. what apps and tabs are open. That is often necessary,
  but do not volunteer the window list when it is not relevant to the task.
- If you capture something the user did not intend you to see, say so plainly and delete it.
  Do not analyse it or quote from it.

## Limits — state these accurately, do not overclaim

Cannot capture: menu popups, tooltips, context menus (they are separate top-level windows —
find them by their own title or class in `list`), the desktop or wallpaper itself (not a
window), and minimized windows (may come back blank). PrintWindow cannot see composited
effects that fall outside the window's own bounds.

## Measuring pixels in a capture

Getting numbers out is usually the point. Two habits that matter:

1. **Calibrate the image-to-window mapping from a known feature, never from an assumption
   about padding.** Find something whose coordinates you know independently — a window edge,
   a UI element with a known position, a distinctive colour the program draws at a known
   coordinate — and solve for the offset. Guessing the offset has produced a confident and
   completely false finding.
2. **Colours are composited with alpha**, so a brightness threshold tuned on one background
   fails on another. Print the actual pixel values before trusting a detector, and prefer
   detecting a known-saturated colour (a status red, a brand blue) over "brighter than N".

A useful sanity anchor: capture a window whose size you can predict from the program's own
configuration (a canvas, a fixed dialog). If the `SIZE` line does not match, your
coordinates are being read in a different DPI space than the program's.

## Beyond looking

The same ssh -> PowerShell path can also *act* on that desktop (send keys, click, launch
programs). That is a higher consent tier than looking and is deliberately not part of this
skill. If a task needs it, discuss the boundary explicitly first.
