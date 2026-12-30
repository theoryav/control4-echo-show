# Control4 driver for Amazon Echo Show with Fire TV

This driver makes an Amazon Echo Show with built-in Fire TV (Echo Show 15 and 21) work as an always-on Control4 television. The Fire TV is its input, and Fire TV apps open from Control4 Universal Minidrivers. Remote control, app launching and power use the Echo's own Fire TV remote service on the local network. Speaker volume, which that service does not offer, can optionally go through Amazon's Alexa cloud.

> This driver is unofficial. It is not made, endorsed or supported by Amazon or by Snap One / Control4. Amazon, Echo, Alexa, Fire TV and the product names are trademarks of their owners. Amazon does not publish the interfaces this driver uses, so an Amazon software update can stop parts of it working.

## Drivers in this repo

| Driver | File | Type | Version | What it does |
|---|---|---|---|---|
| Echo Show (Fire TV) | `echo_show_firetv.c4z` | TV proxy, plus a UI Button tile | 2026.12.30.1 | One per Echo Show. Power, Fire TV remote keys, app inputs for minidrivers, an on-screen remote with search, and optional cloud volume |

## Features

- **Always-on TV:** room on (or selecting the Echo Show) opens the Fire TV home screen. Room off sends the Echo back to its Alexa home screen.
- **Apps:** bind Universal Minidrivers to App 1 to App 25 and selecting one launches that app directly. **Launch App** programming command by package name.
- **Remote keys:** arrows, OK, Back, Home, Menu, play/pause and scan, with press-and-hold. MENU, GUIDE, INFO, the colour buttons, STAR and POUND can each be assigned. Number buttons type digits into text fields.
- **Echo Show Remote tile:** a Navigator page with Remote, Search and Apps tabs. Type into Fire TV search boxes without leaving the remote.
- **Local pairing:** the Echo shows a 4-digit PIN. No ADB, no extra hardware.
- **Cloud volume (optional):** sign in to Amazon from a tab in Composer (your password never goes into Control4), then pick the Echo from a list.
  - The level updates the moment you press, and holding volume ramps smoothly.
  - Uses the Echo's own mute.
  - Control4 follows volume and mute changes made by voice, on the Echo or in the Alexa app.
  - Uses Amazon's direct speaker-volume call, and falls back to a one-step Alexa routine if Amazon refuses it.
- **Programming:** Launch App, Open Fire TV, Open Fire TV Settings, Send Text, Sleep, Set Volume, Send Key. Events for pairing.
- **Debug Mode:** off by default, and turns itself off after 10 minutes.
- **Updates from this repo**, and reports to the THEORY Driver Hub when it is installed (see below).

## Tested equipment

Only what was confirmed on real hardware is listed here.

| Model | Type | Firmware | Driver version | Verified | Notes |
|---|---|---|---|---|---|
| Echo Show 15 (1st generation) | Smart display with Fire TV | Fire OS 7575.1 | 2026.12.30.1 | Update Driver from the earlier build (pairing and Alexa sign-in kept), cloud volume by the direct speaker-volume call: setting levels from the Control4 volume slider, with Control4 and the Echo staying in step | Mute, volume up/down holds and feedback from voice changes not confirmed yet |
| Echo Show 15 (1st generation) | Smart display with Fire TV | Fire OS 7575.1 | 10 (before date versions) | PIN pairing, remote keys, opening Fire TV, Sleep to the Alexa home screen, launching apps from minidrivers, Alexa sign-in from the Composer tab, Alexa device list, cloud volume by the routine method, typing into Fire TV search from the tile | Amazon limited the routine method when volume changed quickly (HTTP 429), which led to the direct method in 2026.12.30.1 |

Control4 controller tested: CORE 3 running OS 4.2.1

## Untested or partly tested

These have not been confirmed on an Echo yet. Reports are welcome.

| Model / feature | Status | Notes |
|---|---|---|
| The Echo's own mute (2026.12.30.1) | Untested | Direct volume levels are confirmed (see above) |
| Volume up/down holds and Volume Refresh feedback from voice changes (2026.12.30.1) | Untested | Simulated tests pass |
| Remote tile with Remote / Search / Apps tabs | Untested | The earlier single Search page was confirmed |
| Echo Show 21 | Untested | Uses the same Fire TV service as the Echo Show 15 |
| Other Fire TV devices | Untested | The local remote service is the same, but this driver treats the device as an always-on display |
| Fire TV Key volume | Not working on Echo Show 15 | The Echo ignores the Fire TV volume keys |
| Alexa regions other than amazon.ca | Untested | amazon.com, amazon.co.uk, amazon.com.au and amazon.de are in the list |

## Known limitations

- The Echo's local Fire TV service has no number keys, colour buttons or speaker volume. Number buttons type digits into text fields instead.
- The Echo Show cannot sideload apps. Apps must come from the Amazon Appstore, and the minidriver's Fire TV ID (`UM_AMAZON`) must match the Appstore package name.
- Cloud volume needs internet access and an Amazon sign-in. If Amazon changes its service, only volume stops. Everything else stays local.
- The driver connects by IP address, so give the Echo a DHCP reservation.

## Requirements

- Control4 OS 3.0 or later (tested on 4.2.1)
- An Echo Show 15 or 21 on the same network as the controller
- For cloud volume: the Amazon account the Echo is registered to

## Installation

1. Download `echo_show_firetv.c4z` from the newest folder in [`c4z/`](c4z/). Keep the file name, because the remote tile's page address depends on it.
2. In Composer Pro, add **Echo Show (Fire TV)** to the room and connect it as the room's video and audio end point.
3. Set **Device IP**, run **Show Pairing PIN on Echo**, and type the PIN from the Echo into **Pairing PIN**.
4. Bind Universal Minidrivers to **App 1** to **App 25**. The **Mini Apps** property lists what each one will launch.
5. Optional cloud volume: set **Volume Control** to **Alexa Cloud**, sign in from the **Alexa Sign-in** tab, then choose the Echo in **Alexa Device**.
6. Optional: make the **Echo Show Search** tile visible in the room's Navigator menu (rename it to "Echo Show Remote" if you like).
7. Refresh Navigators.

The driver's Documentation tab has the full property, action and troubleshooting reference.

## Updates

The driver checks this repo for new releases. **Current Version** and **Server Version** (newest stable) are shown in Properties. **Available Versions** lists every newer release with its status (beta, stable...). Pick one and run **Install Selected Version**, or run **Update to Latest Stable**. **Automatic Updates** (off by default) installs stable releases once they have been stable for **Stable Days** days. Updates keep the driver's pairing, Amazon sign-in, bindings and programming. Release notes are in [`releases.json`](releases.json).

## Driver Hub

When the THEORY Driver Hub agent is installed, the driver reports to it. It offers two read-only actions: **Echo Show Report** (pairing, power, mini apps and the volume state) and **Read Echo Volume**. Reports leave out IP addresses, tokens, serial numbers and account details.

## Adding a new device or feature

- **Local Fire TV control:** `Request`, `SendKey`, `LaunchApp` and the pairing functions in `src/driver/driver.lua`.
- **Cloud volume:** the "Cloud volume model" section of `driver.lua`. Volume is sent by one function (`sendOne`), so another Amazon method can be added beside the direct and routine ones.
- **Which Alexa devices are listed:** the `SPEAKERS` table in `alexaConnect` (device families ECHO, KNIGHT, ROOK).

To report a device:

1. Install the driver and turn on Debug Mode.
2. Run **Print Diagnostics**. It prints the driver state and the Echo's status reply, without addresses or account details.
3. Open an issue with the model, Fire OS version, what works, what doesn't, and that output.
4. Or make the change yourself, run `lua src/test_harness.lua` from the repo root, and open a pull request.

## Reporting problems

Open an issue with the driver version, Control4 OS version, Echo model and Fire OS version, what you expected, what happened, and the Lua output with Debug Mode on. Remove anything personal (IP addresses, device names, serial numbers, Amazon sign-in addresses) before posting.

## Building from source

The `.c4z` file is a zip of the driver folder:

```
cd src/driver
zip -r ../../echo_show_firetv.c4z . -x '*.DS_Store'
```

Simulated tests (Lua 5.1): `lua src/test_harness.lua`

Releases are recorded in `releases.json` with `tools/releases.py`.

## Licence

Copyright 2026 THEORY. All code in this repo was written for THEORY.
