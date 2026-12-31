---
tags: [vardek, help]
---

# Welcome to Vardek

Vardek turns the **Corsair Xeneon Edge™** touchscreen (the 2560×720 ultrawide USB-C panel) into a live widget dashboard on your Mac.

Corsair's own widget layer (iCUE) is Windows-only, so on macOS the panel is just a second display. Vardek fills that gap natively: a fullscreen, touch-friendly grid of widgets (clocks, system sensors, weather, macro buttons) arranged into pages that rotate automatically.

## Everything stays on your Mac

Vardek is local-only by design:

- All components run on your machine and talk to each other over a private in-app connection. Nothing listens on your network.
- The only traffic that ever leaves your Mac is the specific API call a widget you enabled makes (for example, the Weather widget fetching a forecast), and each widget is limited to the exact hosts it declares. The one exception is a widget you have given **Mac access**: its program is outside these limits. It is off unless you turn it on. See [[Vardek - Privacy & Security]].
- No accounts, no telemetry, no cloud.

## Where to go next

- [[Vardek - Getting Started]]: install and first launch.
- [[Vardek - Settings Guide]]: arranging widgets, pages, profiles, wallpaper, brightness.
- Browse the **Widgets** section in the sidebar for every bundled widget.
- [[Vardek - Touch Setup]]: enable touch input on the panel.
- [[Vardek - Troubleshooting]]: if something looks wrong.
