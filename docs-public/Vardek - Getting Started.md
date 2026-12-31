---
tags: [vardek, help]
---

# Getting Started

## Requirements

- macOS 14.7.7 or later (on macOS 15: 15.6 or later)
- Apple Silicon Mac (CPU/GPU temperature sensors are Apple Silicon-only)
- A Corsair Xeneon Edge™ connected via USB-C (recommended; Vardek also runs on any display for trying it out)

## Install

1. Download `Vardek.dmg` from the releases page.
2. Open it and drag **Vardek** onto the **Applications** shortcut in the window.
3. Launch Vardek. The app is notarized by Apple, so macOS may show a one-time confirmation on first open.

## First launch

- Vardek detects the Xeneon Edge™ automatically. It looks for a display running exactly 2560×720, then opens the dashboard fullscreen on it. No Edge connected? It uses your main display so you can explore.
- A fresh install starts with the System Sensors widget. Open **Settings** (Vardek menu → Settings…, or ⌘,) to add more. See [[Vardek - Settings Guide]].

**No Xeneon Edge?** The widget grid is tuned for the Edge's 2560×720 shape, so running fullscreen on a normal Mac display stretches it. Exit fullscreen and resize the window closer to that aspect ratio instead. See [vardek.app/mac-setup](https://vardek.app/mac-setup/) for recommended sizes per display.

## The window

The dashboard is a normal Mac window living in native fullscreen:

- The green traffic-light button (or moving the cursor to the top of the panel) exits fullscreen to a movable, resizable window, and re-enters it the same way.
- **⌘R** reloads the dashboard; **⌘W** closes a window; closing the dashboard window quits Vardek.
- **⌘?** opens this Help.

## Launch at Login

Vardek menu → **Launch at Login** puts the dashboard up automatically after every restart.
