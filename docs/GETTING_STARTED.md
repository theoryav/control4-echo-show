# Getting started with the Echo drivers

This guide takes you from nothing to a working Echo in Control4 in about fifteen minutes. The [README](../README.md) has the full feature list, tested equipment and design notes. Each driver's **Documentation** tab in Composer covers every setting.

> These drivers are unofficial. They are not made, endorsed or supported by Amazon or by Snap One / Control4. Amazon does not publish the interfaces they use, so an Amazon update can stop parts of them working.

## 1. Pick your drivers

| You have | Add |
|---|---|
| Any Echo without Fire TV (Echo, Echo Dot, Echo Studio, Echo Spot, Echo Show 5/8/10) | One **Echo Device** per Echo, plus one **Alexa Account Agent** per project |
| An Echo Show with Fire TV built in (Echo Show 15 or 21) | One **Echo Show with FireTV**. Add the **Alexa Account Agent** too if you want its volume, mute and Do Not Disturb through Amazon |

You only ever need one Alexa Account Agent. It holds the Amazon sign-in for every Echo driver in the project.

## 2. What you need

- A Control4 controller on OS 3.0 or later (tested on a CORE 3 with OS 4.3.0) and Composer Pro.
- Internet access for the controller.
- The Amazon account the Echos are registered to.
- For Echo Show with FireTV: the Echo Show on the same network as the controller, with a DHCP reservation so its IP address doesn't change.

## 3. Download the files

1. Open the [`c4z/`](../c4z/) folder and go into the newest folder (the highest date).
2. Download the `.c4z` files you need: `alexa_account_agent.c4z`, `echo_device.c4z` and/or `echo_show_firetv.c4z`. On GitHub, open the file and press **Download raw file**.
3. If a file isn't in the newest folder, it didn't change in that release: take it from the newest folder that has it. [`releases.json`](../releases.json) lists every release, its files and its status (beta, release candidate, stable). The README's driver table shows the current version and status of each driver.
4. Keep the file names as they are.

## 4. Add the Alexa Account Agent and sign in

1. In Composer Pro, add **Alexa Account Agent** under **Agents**.
2. Open its **Alexa Sign-in** tab. Choose your **Alexa Region** first, then sign in to Amazon in your browser and paste back the address of the page you land on. Your password never goes into Control4.
3. **Alexa Status** should say Connected, with the number of Echo devices found.

This sign-in takes a few manual steps today. Making it much easier is the top planned improvement (see [Planned improvements](../README.md#planned-improvements)).

## 5. Add an Echo Device for each Echo

1. Add **Echo Device** to the room the Echo is in.
2. In **Alexa Device**, pick the Echo. Its **Status** should say Connected.
3. The driver also adds an **Echo Device Speaker** and connects it to the room's Audio End-Point and Audio Volume by itself, if those are free. **Room Connections** shows what it did.
4. Set **Control Mode**: **Volume Only** for volume, mute and Do Not Disturb, or **Volume and Playback** to also browse music, see what's playing and let the room follow the Echo.
5. Refresh Navigators.

If the Echo plays as one zone with others in an Alexa speaker group, picking that one Echo is enough.

## 6. Add Echo Show with FireTV (Echo Show 15 or 21 only)

1. Add **Echo Show with FireTV** to the room and connect it as the room's video and audio end point.
2. Set **Device IP**, run **Show Pairing PIN on Echo**, and type the PIN shown on the Echo into **Pairing PIN**.
3. Optional: bind Universal Minidrivers to **App 1** to **App 25** to open Fire TV apps.
4. Optional: for volume, mute and Do Not Disturb through Amazon, set **Volume Control** to **Alexa Cloud** and pick the Echo in **Alexa Device**. This needs the Alexa Account Agent from step 4.
5. Refresh Navigators.

## 7. First test

1. In the Control4 app, open the room and move the volume slider. The Echo's volume should follow.
2. Press mute, then Do Not Disturb, and check the Echo.
3. With **Volume and Playback**, open the Echo Device source, pick something from **For You**, and check that it plays on the Echo with its title and cover art.

## 8. Capture a playlist or station

1. Start a playlist or station on an Echo by voice or in the Alexa app.
2. On the agent, run the **Capture What's Playing** action. **Capture Status** says "Still capturing" with a countdown while it waits for the item to appear in Amazon's Recently Played list, then shows what was captured.
3. The station appears in a **Captured Station** field and as a row in For You on every Echo Device. It can also be started from programming with **Play Captured Station**.
4. Each captured station has a **Play Method**. **Voice Request** (the default) asks Alexa in words, so Alexa keeps it as a playlist with its name, but it can sometimes pick something else. **Saved Request** plays the exact saved item, but Alexa no longer knows it as a playlist. Play each captured station once, and switch its method if it plays the wrong thing.
5. Playlists also have a **Shuffle** setting (On by default).

## 9. Updates

Each driver checks this repo for new versions. **Available Versions** lists every newer release with its status. Pick one and run **Install Selected Version**. **Automatic Updates** (off by default) installs only stable releases. Updates keep the sign-in, pairing, connections and programming.

## 10. Common problems

| Problem | What to do |
|---|---|
| **Alexa Status** or an Echo's **Status** isn't Connected | Check the controller's internet access, then sign in again on the agent's **Alexa Sign-in** tab, with the right **Alexa Region**. |
| An Echo is missing from **Alexa Device** | Check that it's online in the Alexa app and registered to the same Amazon account, then wait for the agent to refresh its list. |
| The volume slider does nothing | Check **Room Connections** on the Echo Device. If another device held the room's Audio End-Point or Audio Volume when it was added, free them in Composer and run **Connect to Room**. |
| The room isn't offered when linking rooms | Same cause as above: the room's connections must go to the Echo Device Speaker. |
| Capture says an item "did not show up in Recently Played" | Let it play a little longer, then capture again. Single songs and albums are skipped; only playlists and stations are captured. |
| A captured station plays the wrong thing | Switch its **Play Method** to **Saved Request**. |
| Echo Show with FireTV stopped responding | Check that its IP address hasn't changed, and pair again if needed. |

## 11. Reporting a problem

Open an [issue](../../../issues) with the driver versions, Control4 OS version, Echo model, what you expected and what happened. Turn on Debug Mode and add the Lua output. Remove anything personal first: IP addresses, device names, serial numbers and Amazon sign-in addresses.
