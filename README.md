# Control4 drivers for Amazon Echo

Control4 drivers for Amazon Echo devices.

- **Echo Show with FireTV** makes an Echo Show with built-in Fire TV (Echo Show 15 and 21) work as an always-on Control4 television. The Fire TV is its input, and Fire TV apps open from Control4 Universal Minidrivers. Remote control, app launching and power use the Echo's own Fire TV remote service on the local network. Speaker volume, mute and Do Not Disturb can optionally go through Amazon's Alexa cloud, using the Alexa Account Agent.
- **Echo Device** makes any other Echo (Echo, Echo Dot, Echo Studio, Echo Show without Fire TV) a listen source in its room, with volume, mute and Do Not Disturb through Amazon's Alexa cloud, plus optional playback: browse music suggestions from the Alexa app, see what is playing with cover art, and let the room follow the Echo.
- **Alexa Account Agent** holds the Amazon sign-in for all the Echo drivers, and sends their requests to Amazon one at a time.

**New here? Start with the [Getting started guide](docs/GETTING_STARTED.md):** which driver to pick, how to add it in Composer, signing in to Amazon, a first test, and common problems.

> This driver is unofficial. It is not made, endorsed or supported by Amazon or by Snap One / Control4. Amazon, Echo, Alexa, Fire TV and the product names are trademarks of their owners. Amazon does not publish the interfaces this driver uses, so an Amazon software update can stop parts of it working.

## Drivers in this repo

| Driver | File | Type | Version | Status | What it does |
|---|---|---|---|---|---|
| Echo Show with FireTV | `echo_show_firetv.c4z` | TV proxy, plus a UI Button tile | 2027.01.01.9 | beta | One per Echo Show with Fire TV. Power, Fire TV remote keys, app inputs for minidrivers, an on-screen remote with search, and optional cloud volume and Do Not Disturb through the agent |
| Echo Device | `echo_device.c4z` | Media service (source) and amplifier (speaker) proxies | 2027.01.01.10 | release candidate | One per Echo without Fire TV. Volume, mute and Do Not Disturb, with keypad buttons and LEDs; optional For You browsing, transport, now playing with cover art, and room behaviour (follow the Echo, stop on room off, resume and set volume on room on, Night Mode) |
| Alexa Account Agent | `alexa_account_agent.c4z` | Agent | 2027.01.01.28 | release candidate | One per project. Holds the Amazon sign-in for every Echo driver and paces their requests to Amazon |

Each driver updates itself from this repo on its own. A release can change one driver without offering an update to the others.

## Features

- **Always-on TV:** room on (or selecting the Echo Show) opens the Fire TV home screen. Room off sends the Echo back to its Alexa home screen.
- **Apps:** bind Universal Minidrivers to App 1 to App 25 and selecting one launches that app directly. **Launch App** programming command by package name.
- **Remote keys:** arrows, OK, Back, Home, Menu, play/pause and scan, with press-and-hold. The Navigator remote offers only these (from 2026.12.30.24). MENU, GUIDE, INFO, the colour buttons, STAR and POUND can still be assigned for keypads and programming. Number buttons type digits into text fields.
- **Echo Show Remote tile:** a Navigator page with Remote, Search and Apps tabs. Type into Fire TV search boxes without leaving the remote.
- **Local pairing:** the Echo shows a 4-digit PIN. No ADB, no extra hardware.
- **Cloud volume (optional):** through the Alexa Account Agent, which signs in to Amazon from a tab in Composer (your password never goes into Control4). Pick the Echo from a list.
  - The level updates the moment you press, and holding volume ramps smoothly.
  - Uses the Echo's own mute.
  - Control4 follows volume and mute changes made by voice, on the Echo or in the Alexa app.
  - Uses Amazon's direct speaker-volume call, and falls back to a one-step Alexa routine if Amazon refuses it.
- **Do Not Disturb (both Echo drivers):** On, Off or Toggle from programming or a keypad button. The keypad LED, a variable and events follow it, including changes made by voice or in the Alexa app.
- **Echo Device as a listen source with a working volume slider:** Echo Device adds two devices. *Echo Device* (media player) is the source you pick under Listen. *Echo Device Speaker* (amplifier) is the Echo's own speaker, and takes the room's Audio End-Point and Audio Volume. The speaker is needed because a Control4 room does not pass the volume slider's exact level to a media player (only volume up/down and mute get through), while an amplifier receives it. The speaker is hidden from the Navigators once when the driver starts, and stays as you set it in Composer after that.
- **Playback and now playing (Echo Device):** with **Control Mode** set to *Volume and Playback*, the Navigator's transport bar shows play, pause, next and previous (only the buttons the music service allows at that moment), and the Now Playing screen shows the title, "artist - album" and cover art of what the Echo is playing, with thumbs down and thumbs up on the transport bar, and shuffle, repeat and both thumbs in the Queue screen's menu, when the music service offers them (from 2026.12.31.9). A thumb shows solid when Amazon reports it as already given. Amazon offers no way to take a thumb back (the Echo's own screen can't either), so pressing a solid thumb again does nothing. *Volume Only* leaves these out and makes no now-playing requests to Amazon.
- **For You (Echo Device):** the same suggestions as the Alexa app (Recently Played, local radio, recommendations from linked music services), started on the Echo with one tap. The first row shows what is playing and opens Now Playing. Sections with nothing in them are left out. Rows without a cover from Amazon get a default picture for their music service. In Music from Amazon Music, My Likes and My Soundtrack are always the first two rows (Alexa Account Agent 2027.01.01.5; the agent setting <em>My Likes and My Soundtrack</em> can move them to the first page or turn them off). The agent action <em>Capture What's Playing</em> keeps what is playing as <em>Captured Station</em> rows (2027.01.01.6). It doesn't pick one Echo: every playlist or station playing (or paused) on any Echo gets its own field, the same station on several Echos counts once, songs and albums played on their own are skipped, and nothing more is added once all 10 fields are used. Only what Recently Played lists is captured, with Amazon's own play request for that entry, so a row plays that exact item later and is never searched for by name; the read-only <em>Capture Status</em> shows the result and any error (2027.01.01.19). Fields keep their numbers when one is cleared, each station has a permanent id, and the programming command <em>Play Captured Station</em> plays one on an Echo or group by id (2027.01.01.20), turning on the Control4 room of each Echo Device it plays on; capturing a station again refreshes its saved request in place (2027.01.01.21). Each captured station has a <em>Play Method</em> (2027.01.01.24): <em>Voice Request</em> (default) types to Alexa the words a person would say, so Alexa keeps it as a playlist or station with its name (confirmed on Amazon Music with agent 2027.01.01.24: Alexa names the playlist when asked, and starts it without a spoken confirmation), but like a spoken request it can sometimes pick something else; <em>Saved Request</em> plays Amazon's saved request for the exact Recently Played entry, so all the playlist's songs load and play on, but Alexa no longer knows them as a playlist (no playlist name, and it can't be captured again while playing that way). Test each captured station once and switch its method if it plays the wrong thing. Each captured playlist, and My Likes, has a <em>Shuffle</em> setting (On by default, 2027.01.01.26): with Voice Request, On asks Alexa to shuffle it so it starts on a different song each time, Off plays it in order; with Saved Request the first song is always the same and only the rest is shuffled. Stations (and anything not reported as a playlist) have no shuffle setting and never get a shuffle request. Confirmed on Echo Show 10 / Echo Spot / Echo Show 8 Echo Devices with Alexa Account Agent 2027.01.01.27: capture from Recently Played, Voice Request with the playlist name kept, Shuffle on and off, My Likes and My Soundtrack by Voice Request, and Play Captured Station on one Echo and on a group with the rooms turning on. It doesn't pick one Echo: every playlist or station playing (or paused) on any Echo gets its own field, the same station on several Echos counts once, songs and albums played on their own are skipped, and nothing more is added once all 10 fields are used.
- **Announcements (agent):** up to 10 saved announcements (typed text Alexa says), used from Composer programming (<em>Announce</em>, <em>Announce Text</em>) on one Echo or all of them, with a <em>Test Announcement</em> action (speaks on the Echo picked in <em>Test Announcement Echo</em>). Confirmed on hardware 2027-01-01: Announcement Volume turning quiet Echos up and back, all Echos, one chosen Echo only, and the Announce command's announcement and Echo lists filling in Composer. Other drivers can send the agent <code>ALEXA_ANNOUNCE</code> {TEXT, ECHO} (2027.01.01.7). Text can carry other drivers' values: <code>{device:VARIABLE}</code> (device name or id, variable name or number) is replaced when it is said, e.g. <code>The brisket is at {Traeger Grill:PROBE_TEMP_F} degrees</code> (2027.01.01.8). <em>Announcement Volume</em> (switched on per Echo with <em>Use Announcement Volume</em>, Off by default; set on each Echo Device and Echo Show driver, the agent's own setting covers Echos without a driver) turns a quieter Echo that isn't playing music up for the announcement and puts its volume back afterwards; <em>DND Bypass</em> on an Echo Device or Echo Show driver turns that Echo's Do Not Disturb off for the announcement and back on afterwards (2027.01.01.12; volume raise and put-back, DND Bypass and announcements to a user's group confirmed on hardware 2027-01-01). Announcements can also go to the user's own Alexa groups; Echos and groups are kept by id (shown as <em>Name [id]</em>), so renaming one in the Alexa app breaks no programming, and the Echo Device and Echo Show drivers follow their Echo through a rename (2027.01.01.13).
- **Room behaviour (Echo Device):** *Room Follows Echo* turns the room on when music starts on the Echo by voice or in the Alexa app. *When Room Turns Off* pauses the music (the whole speaker group) and sends the Echo to its home screen. *When Room Turns On* resumes the last music. *Set Volume When Room Turns On* and *Night Mode* (its own volume between a start and end time) set the Echo's volume before the music resumes.
- **One now-playing check for all Echos:** the agent asks Amazon about every 8 seconds for every Echo at once and passes the answer to each Echo Device.
- **Keypads (both Echo drivers):** button links for Do Not Disturb, Mute, Volume Up and Volume Down, with LEDs for Do Not Disturb and Mute. Echo Device adds Play/Pause, Next, Previous, Thumbs Up, Thumbs Down, Shuffle and Repeat, with LEDs that follow playing, the thumbs and the modes.
- **Speaker groups (Echo Device):** when the Echos of several Echo Devices play together in an Alexa speaker group, their rooms are linked in Control4 (one Echo Device leads, the other rooms play its source and keep their own volume). When one linked room turns off, the music moves to the Echos of the rooms still on (after a short pause), so the Echo of the room turned off stops: to that one Echo, to a saved Alexa group with exactly those Echos, or else to a speaker group the agent makes for them (see *C4 speaker groups* below). Adding a room works the same way: when a room with its own Echo Device picks another Echo Device's source while it plays, the music moves to one group of every Echo whose room is on it. All of them off stops the music. Amazon only moves music to one Echo or one speaker group at a time, which is why the agent makes groups when none fits. Echo Devices connect to each other by themselves for this. Saved Alexa groups can also be picked as one Echo Device. **Volume Controls** chooses whether the slider moves only this Echo or every Echo playing with it.
- **One Amazon sign-in:** the Alexa Account Agent signs in from its own tab. Every Echo driver uses it, and all their requests to Amazon go out one at a time from the agent. An Echo Show with FireTV that signed in by itself in an earlier version keeps working, hands its sign-in to the agent, and clears its own copy once the agent is connected.
- **Programming:** Launch App, Open Fire TV, Open Fire TV Settings, Send Text, Sleep, Set Volume, Do Not Disturb, Mute, Volume Up, Volume Down, Send Key. Events for pairing and Do Not Disturb.
- **Debug Mode:** off by default, and turns itself off after 10 minutes.
- **Updates from this repo**, and reports to the THEORY Driver Hub when it is installed (see below).

## C4 speaker groups (design notes)

Amazon moves playing music to one Echo or to one speaker group, never to a free list of Echos. So when the rooms still on after a room turns off don't match one Echo or a saved group, the Alexa Account Agent makes a speaker group for them.

- **Names:** "C4 - " followed by the Control4 room names, for example "C4 - Den + Patio". The agent only ever changes or deletes groups whose names start with "C4 - ", and never one that is playing.
- **Which kind of group:** Alexa has two kinds of speaker group. A room's speaker group (made from a room in the Alexa app) belongs to that room, and Amazon attaches it to the music of any bigger group that holds the same Echos: the app then shows that music on the smaller group, and moving music onto it can half happen, leaving it on both groups. A multi-room music group stands on its own and doesn't do this. The agent makes only that kind, so it needs no Alexa room of its own. (Agent versions 2026.12.31.14 to 2026.12.31.20 made room speaker groups inside an empty Alexa group named "C4"; Purge C4 Groups removes that empty group once no C4 speaker group is left.)
- **One move, straight to the group:** the agent uses a saved group whose Echos match the rooms still on, or else makes a C4 group, and moves the music there once. Saved groups are read again when music starts playing on a group and every 10 minutes while it plays (not just before a move, which would add a delay), so one made in the Alexa app is used. The controller in the move request is named by id, as the Alexa app does. If Amazon refuses the move, every Echo keeps playing and the report says why. After each move the agent reads the session back and reports which Echos and groups it is on.
- **Reuse:** the same set of rooms later uses the same group, so the music moves without the time a new group takes. The agent keeps the date each C4 group was last used (kept through restarts and updates) and lists them in its report.
- **Make C4 Groups** (On/Off): Off leaves every Echo playing when nothing saved matches.
- **Purge C4 Groups After (days)**:
  - **-1 = dynamic:** a group is made when needed and removed about a minute after its music ends. Every new mix of rooms then waits for a new group (about 2 seconds, see below).
  - **0 = never:** groups are kept. If Amazon refuses a new group, the least recently used C4 group that isn't playing is removed and the agent tries once more.
  - **1 or more:** groups unused for that many days are removed (checked every 6 hours). Default 30.
- **Purge C4 Groups** (Composer action, also from Driver Hub): removes every C4 group that isn't playing, now.

### Moving music between groups (findings, 2026-12-31)

Alexa makes two kinds of speaker group a user can save, plus Amazon's own automatic "Everywhere" group:

| | Room speaker group | Multi-room music group |
|---|---|---|
| Made from | a room in the Alexa app (the room's own speakers) | the app's multi-room music option, no room |
| Amazon's category | `USER_MODIFIED_SPACE_MRM` | `USER_CREATED_MRM` |

What we saw, with a three-Echo room group ("Upstairs") and a two-Echo multi-room music group made from two of its Echos:

- **The kind of group was not the fix.** An early move from the room group to the two-Echo multi-room music group worked in the Alexa app, but later the same kind of move failed in the app too, and the agent's move to the multi-room music group failed on a freshly restarted system.
- **A refused move leaves a half-done state.** Amazon answers HTTP 500, its record of the session lists both groups, and every Echo keeps playing (no short pause in the sound, which a real move always has). The Alexa app then labels the music with the smaller group and refuses to move it back. Picking a third group in the app (such as Everywhere) moved the music cleanly and cleared it; restarting all the Echos also cleared it.
- **Moving straight between two groups that share Echos can fail in the app as well.** From the multi-room music group to the room group failed several times, while from either one to Everywhere, and from Everywhere to the room group, worked.
- **The Alexa app's move request differs from a plain one.** It lists the picked group and then each of its Echos as targets, and names the app's own sign-in as the controller. From 2026.12.31.23 the agent lists the group plus its Echos; from 2026.12.31.25 it names its own sign-in (saved at sign-in) as the controller and reads the move targets as that sign-in.
- **First working drop of one room (agent 2026.12.31.30).** Three Echos playing on the room group; one room turned off. The agent made a two-Echo multi-room music group (the app's create request, with the same name, type, members and request context the app sends) in 1.8 s, then moved the music with its own sign-in as controller and the new group plus its two Echos as targets. Amazon answered HTTP 200 with the group listed as successful and nothing rejected, about 5 s after the room turned off; the sound paused briefly, the third Echo stopped, and the session read back on the two Echos with only the new group listed. Several things changed together before this worked (the controller, the targets read as the agent's sign-in, the group plus its Echos as targets, and the app's create request), so no single one of them can be credited on its own. The new group was listed by Amazon as "discouraged" (network mismatch) and the move still worked.
- **A room follows whether its Echo plays.** When a room in a speaker group is turned off but its Echo cannot be dropped (no move possible, refused or failed), the agent puts the room back on the group's source within a few seconds. Only the Control4 room selection changes; nothing is sent to Amazon. The other way round, when an Echo leaves the music by itself while the rest play on, its room is turned off after two checks in a row.
- Amazon flags groups whose Echos it sees on different networks (`STATIC_GROUP_NETWORK_MISMATCH`, and `IN_OTHER_NETWORK` on single Echos). The single-Echo flags went away after a restart; the group flag stayed while the group played normally, so it does not block playback.
- Whenever a group plays, Amazon lists with its session every other group whose Echos are all playing, of either kind.

After a refused move the agent sends no further move for that music until a new session starts. Moving through one Echo first (to the single Echo, then on to the group) was tried and dropped: the second step was refused, leaving only one Echo playing. The agent's "Amazon Traffic" setting (On / Paused) stops every request to Amazon, for testing the Alexa app with the agent silent.

### Speaker group table

The agent keeps a table of every combination of two or more Echos that have an Echo Device (every combination up to eight Echo Devices; above that, rows are made only when needed). Each row lists the Alexa speaker groups that hold exactly those Echos. When rooms are added or turned off, the agent looks up the row for the Echos whose rooms are on and moves the music to that row's group, or makes a group for the row when it has none (Make C4 Groups On) and records it.

- **The user's groups always come first.** A group made in the Alexa app is used over one of the agent's groups with the same Echos. When two of the user's groups hold the same Echos, the one first by name (then by id) is used, so the choice never changes between reads.
- **A user group made later replaces ours.** If the user makes a group (or edits one) so that it holds the same Echos as one of the agent's groups, the agent uses the user's group from then on and deletes its own once nothing is playing on it.
- **Groups changed in the app become the user's.** One of the agent's groups that is renamed or given other Echos in the Alexa app leaves the agent's record for good: it is treated as the user's and never deleted or purged by the agent, even if its name still starts with "C4 - ".
- **Groups deleted in the app leave the table** at the next read of the account's groups (a group the agent has just made is kept for two minutes while Amazon starts listing it).
- **Echos with no Control4 room stay in.** An Echo that is playing in the music but has no Echo Device room in Control4 (an Echo with no driver, or an Echo Show used only for Fire TV) is kept in the target when rooms are added or turned off, since no Control4 room speaks for it.
- **A zone is off until its Echo is seen playing.** Amazon keeps paused and leftover sessions around for a long time, with Echos still listed in them. Only music seen playing links rooms, makes a room a follower, or counts in a move target; a paused or leftover session never does. After an init, update or reboot every zone starts as off and comes back on the first read that shows its Echo playing (an update during music turns no room off). A person turning a room on in Control4 counts straight away, since that is how rooms are added. When a room is turned on with Resume Music, the music is moved to the Echos of the rooms just turned on, never to rooms a leftover session once had. Control4 is kept in line too: a room whose selected source is an Echo Device (Volume and Playback) is turned off when that Echo isn't playing, after a 30 s grace (a room just turned on, a gap between songs), also after an init. A room stays on while its music is only paused after playing there (a pause by a person). Rooms on other sources, and Echo Devices in Volume Only, are never touched.
- **Full group membership.** Amazon's device list leaves an offline Echo out of a group's members, so a group can look smaller than it is. The agent takes each group's members from Amazon's speaker group list instead, which keeps offline Echos and members that are not Echos, so a group only matches when its full member list is exactly the wanted set. Groups Amazon makes and changes by itself (the automatic "everywhere" style group) are never used as a match; a C4 group is made instead. Seen in testing: when an offline member of that automatic group came back online during its music, Amazon added it to the session and every Echo paused, with no request from Control4.
- **Resume after a dropout.** Setting "Resume Music After Dropout (minutes)" (0 = off, default 10). Amazon pauses a group's music when one of its Echos drops off or comes back, and music stops when the internet goes out. A pause counts as a dropout only when, at the same check, the session's Echos changed or the agent's own reads had been failing, and Control4 sent nothing in the 30 s before. A pause by voice, in the Alexa app or on the Echo changes neither, so it is never resumed (one exception: a pause by voice during an internet outage can't be told apart). Play is sent once, after the session's Echos have been steady for two checks (or on the first good read after an outage), only if a Control4 room playing that music is still on and within the minutes set. Not yet confirmed on hardware.
- **A paused session doesn't hold Echos that play something else.** When music was paused on one group and new music is started by voice on a different group that shares an Echo, the paused session's group no longer counts. Rooms added after that grow the playing music, not the paused one. Tested: a two-Echo group started by voice (one Echo with no Echo Device room), then one room added (a speaker group of the three was created, then the music moved), then a fourth room added (the music moved to the user's saved group with exactly those four Echos, and the three-Echo group made earlier was removed a few seconds later).
- **What purging may remove:** only groups in the agent's own record (made by the agent, named "C4 - ..."), never a group the user made or changed, and never a group that is playing. "Purge C4 Groups After (days)": -1 removes a group a minute after its music ends, 0 never purges (except the least recently used idle group when Amazon refuses a new group, as a possible limit), 1 or more removes groups unused for that many days. The Purge C4 Groups action removes every idle group in the record at once.
- The record is kept in the driver's own store, so a driver update cannot bring back groups that were already deleted. The agent report lists the table under "Combinations".
- **One group change at a time.** Making a group, moving the music, a retry or a put-back is one change, and the next starts only when the last one has settled: a read shows the session on exactly the wanted Echos, with the target group listed. A change that never settles is released after 30 s. Rooms added or turned off meanwhile wait, kept per speaker group as the newest set of rooms only, so several quick adds become one move. Turning every room off stops the music at once and drops whatever is waiting. After the agent starts (install, update, reboot) nothing is sent before its first read of what is playing. The agent report's "Group changes" line shows how long each change took to settle, and "Move history" lists the last eight moves.
- **The right group, checked.** A group the agent makes is moved to only once Amazon lists it as a place for that music with exactly the wanted Echos (checked once a second for up to 8 s). Listed with other Echos means no move. After the move the session must be on exactly those Echos: an Echo that wasn't asked for showing up on two reads in a row (Amazon has added one by itself before), or the session never settling, counts as a failed move.
- **A failed move is put back.** The agent first reads the session again. If Amazon lists the target with it, the move is sent once more; otherwise the music goes back to the group (or Echo) it was on just before the move, as Amazon reported it then, named with its Echos (pressing Play alone could start a bigger automatic group). A group with a move pending or failed in the last 5 minutes, or that a session plays on, is never deleted, and an older group the agent made is not removed while a change is running.
- **Paused timer.** Each Echo Device has "Turn Room Off After Pause (minutes)" (0 = off, default 10). When music stays paused that long, its room turns off. Rooms playing together (on one source) are turned off together, on whichever room's timer runs out first, including rooms set to 0. The agent runs the timer; playing again starts it over.
- **Leftover sessions don't keep rooms on.** A room whose Echo is paused stays on (a person's pause), except when the pause came from the agent's own failed move, or when the source's Echo is already playing something else. Then the paused session is a leftover and room cleanup turns that room off after 30 s.

### When every room is off

The agent setting **When All Rooms Are Off** decides what happens to a group's paused music once every room playing it is off and the music is stopped:

- **Go Back to One Echo**: a few seconds after the stop, the paused music is moved to one Echo: the Echo of the most used room in that music (the agent counts the time each Echo Device room is on with its music playing, over the last 30 days, kept across restarts and updates, and shows it in the report), or the group's lead Echo with no history yet or on a tie, with the same move request as any other. The next Play on a screen or room turning on then plays on that Echo only. If a different room turns on first, the music is moved to that room's Echo before it plays. Amazon starts the music playing on the Echo it is moved to (seen in testing), so the agent pauses it there right after the move, and puts no room back on while the move runs. The Alexa app's move request has no way to keep the music paused (it carries only the session, the targets and the controller). The state after the move is read back; if the Echo is still playing it gets one more pause, and both are shown in the agent report.
- **Keep the Group** (default): the paused music stays on the group, so Play on any of its screens, or one room turning on with Resume Music, starts every Echo in the group again (and Room Follows Echo turns their rooms back on).

When one room is then turned on with Resume Music (Echo Device 2026.12.31.29 and later), the agent moves the paused music to the Echos whose rooms are on instead of pressing Play on the whole group. A move starts the music on its target, so the rooms that are off stay quiet. Rooms turned on within about 2 s share one move (to the user's group with exactly those Echos, or a C4 group). Play on an Echo's screen or by voice goes straight to Amazon and brings back the whole group. If no move fits or Amazon refuses it (for example after a long pause the music may be gone), Play goes to the whole group, and the report marks it FALLBACK.

### Measured timings

Measured on one system (Control4 CORE 3, OS 4.3.0, Echos on the same network, Amazon's Canadian service) on 2026-12-31. Your numbers may differ with your network and Amazon region.

| Step | Time |
|---|---|
| Make a two-Echo speaker group | about 1.5 s |
| Until Amazon offers the new group as a place to move the playing music | first check after the group was made (about 2 s from the start) |
| Move the music to an Echo or group (from the request to sound) | a short pause of about 1 to 2 s |
| Delete a speaker group (checked against Amazon's group list) | gone at the first check, about 1.5 s |
| Make a group again with the same name straight after deleting it | accepted at once, about 1.8 s, no name clash |

Because a deleted name can be used again at once, dynamic groups (-1) don't run into leftover names. If Amazon ever refuses a name that is still taken, the agent adds " 2" and tries once more. So a move to a group that already exists takes about as long as a move to a single Echo, and a move that needs a new group adds about 2 seconds. That is why groups are kept and reused by default rather than made fresh each time.

## Graphics

### Icons

![Composer and Navigator icons used by these drivers](docs/icons.png)

Built from the published `.c4z` files with `python3 tools/icon_sheet.py`. Run it again after changing any icon.

### Live values in announcements

Put another driver's value into what Alexa says with `{device:VARIABLE}`: the driver's name as Composer shows it (or its device id), and the variable's name as listed under that driver in Programming (or its number). The value is read at the moment the announcement is made. It works in the agent's Announcement fields, in the **Announce Text** command, and in `ALEXA_ANNOUNCE` from other drivers.

**Example 1: a smoker probe**
1. Programming, Device Events: the grill driver's event for the probe reaching its target.
2. Device Actions: **Alexa Account Agent**, command **Announce Text**.
3. Text: `The brisket is at {Traeger Grill:PROBE_TEMP_F} degrees` (the grill driver's name as Composer shows it), Echo: **All Echos**.
4. When the event fires with the probe at 203, every Echo says "The brisket is at 203 degrees".

**Example 2: a robot vacuum**
1. Device Events: the vacuum driver's **Room Cleaning Finished**.
2. Device Actions: **Alexa Account Agent**, **Announce Text**, Text: `The vacuum finished the {Dyson Vac Setup:ROOM_EVENT_NAME}`, Echo: one Echo.
3. After the kitchen is cleaned, that Echo says "The vacuum finished the Kitchen".

Saved announcements work the same way: put the text in **Announcement 1** and use **Announce**, or try it with **Test Announcement**.

**When a value can't be found** (a misspelt name, or a driver that was removed), that part is said as "unknown" ("The brisket is at unknown degrees"), the rest is still said, and the agent report's Announcements line names what wasn't found. Numbers lose trailing zeros (195.50 is said as 195.5).

### Ideas and examples

Ideas for Announcements (Programming, Device Actions, **Alexa Account Agent**). The names in braces are the driver names as Composer shows them by default; use yours. Variables and events are from this project's published drivers.

**With other drivers' values**

| Idea | Event | Command | Text |
|---|---|---|---|
| Smoker probe done | Traeger Grill: *Probe Target Reached* | Announce Text, All Echos | `The brisket is done at {Traeger Grill:PROBE_TEMP_F} degrees` |
| Smoker warming up | Traeger Grill: *Preheat Complete* | Announce Text, kitchen Echo | `The grill is ready at {Traeger Grill:GRILL_TEMP_F} degrees` |
| Pellets running out | Traeger Grill: *Pellets Low* | Announce Text, All Echos | `Pellets are at {Traeger Grill:PELLET_LEVEL} percent` |
| Oven ready | Whirlpool Oven: *Preheat Complete* | Announce Text, kitchen Echo | `The oven is at {Whirlpool Oven:CURRENT_TEMP_F} degrees` |
| Oven probe | Whirlpool Oven: *Probe Target Reached* | Announce Text, All Echos | `The roast is at {Whirlpool Oven:PROBE_TEMP_F} degrees` |
| Room cleaned | Dyson Vac Setup: *Room Cleaning Finished* | Announce Text, one Echo | `The vacuum finished the {Dyson Vac Setup:ROOM_EVENT_NAME}` |
| Bin full | Dyson Vac Setup: *Bin Full* | Announce (saved: *The vacuum bin is full*) | `The vacuum bin is full` |
| Breaker tripped | Leviton Smart Breaker: *Breaker Tripped* | Announce Text, All Echos | `The kitchen breaker tripped. It was drawing {Leviton Smart Breaker:POWER_W} watts` |
| Filter | Carrier Thermostat: *Filter Needs Changing* | Announce Text, one Echo | `The furnace filter is at {Carrier Thermostat:FILTER_USED} percent` |
| Morning weather | Scheduler: 7:00 AM weekdays | Announce Text, bedroom Echo | `Good morning. It is {Carrier Thermostat:OUTDOOR_TEMP} degrees outside` |

**With Control4 alone**

| Idea | Event | Command and text |
|---|---|---|
| Door left open | A door contact: *Opened*, with a delay of 5 minutes and a condition that it is still open | Announce (saved: *The back door is still open*) |
| Bedtime reminder | Scheduler: 9:30 PM school nights | Announce Text, the kids' room Echo: *Time to get ready for bed* |
| Doorbell | Doorbell or intercom button press | Announce Text, All Echos: *Someone is at the front door* |
| Keypad button | A keypad button press | Announce (any saved announcement), e.g. *Dinner is ready* |
| Leaving | A scene or the last room turned off | Announce Text, one Echo: *The house is in away mode* |

**Music:** play a station you like, run *Capture What's Playing*, and it becomes a row in For You on every Echo Device. Put My Likes and My Soundtrack on the first page with the *My Likes and My Soundtrack* setting.

Tips: an announcement interrupts what the Echo plays for a moment, and Do Not Disturb silences it on that Echo. Keep it short (250 characters at most). Try a new text with *Test Announcement* on one Echo before using All Echos.

### Default pictures for For You and Now Playing

![Default pictures for music services and sections](docs/browse-icons.png)

Echo Device shows these when Amazon gives no cover: one per music service (drawn for this driver in the service's colours with its name, not the services' own logos), a general one for other services, and ones for Recently Played, radio, books, lists and Now Playing. They are in `src/device/www/icons/browse/` and are loaded from this repo.

![My Likes and My Soundtrack](docs/pinned-icons.png)

My Likes and My Soundtrack have pictures of their own (`my_likes.png`, `my_soundtrack.png`, drawn for this driver). Amazon gives neither a fixed id. From 2027.01.01.25 both rows ask Alexa in words ("play My Likes playlist from Amazon Music", "play My Soundtrack from Amazon Music"), so Alexa keeps them as a playlist or station with their name; playing My Likes from its Recently Played entry loads the songs, but Alexa no longer knows them as a playlist. Both rows confirmed playing on an Echo Show 10 with Alexa Account Agent 2027.01.01.5 (the typed request is not confirmed yet).

## Tested equipment

Only what was confirmed on real hardware is listed here.

| Model | Type | Firmware | Driver version | Verified | Notes |
|---|---|---|---|---|---|
| Echo Show 10 (generation not recorded), Echo Show 8 (2nd generation, model A8H3N2), Echo Spot (1st generation) | Echos without Fire TV, one Echo Device each, in one three-Echo room speaker group | Not recorded | Echo Device 2026.12.31.28, Alexa Account Agent 2026.12.31.30 to 2026.12.31.32 | Dropping a room: with the three playing as the saved group, turning one room off made a two-Echo group and moved the music to it (HTTP 200, a short pause, about 5 s from room off); that Echo stopped and the other two kept playing. Adding a room: turning that room back on moved the music to the saved three-Echo group in one move (HTTP 200), and the two-Echo group the agent had made was deleted | Amazon listed the targets as "discouraged" (network mismatch) and the moves still worked. One Echo once dropped out of the music by itself; from 2026.12.31.33 its room turns off, and from 2026.12.31.34 an add or drop counts every room Control4 shows on the music (not confirmed yet) |
| Echo Show 10 (generation not recorded) | Smart display without Fire TV, used with Echo Device | Not recorded | Echo Device 2026.12.31.7 to 2026.12.31.10, Alexa Account Agent 2026.12.31.3 | On an Android phone: the Now Playing screen shows the cover, "artist - album" and the progress bar; the transport bar shows thumbs down, previous, play/pause, next and thumbs up with their icons; a song liked earlier shows a solid thumbs up; the Queue screen's menu (music note button) lists the track actions; installing new versions through the updater | Pressing thumbs up from Control4 reaches Alexa (2026.12.31.10). The solid icon shows on an open app straight away, with the other buttons staying in place, from 2026.12.31.19 (confirmed on Android). A like can't be taken back (an Amazon limit, the same on the Echo's own screen). Shuffle, repeat and thumbs down presses not confirmed yet. Phones show at most five transport buttons and the bar doesn't scroll |
| Echo Show 10 (generation not recorded) | Smart display without Fire TV, used with Echo Device | Not recorded | Echo Device 2026.12.30.27 to 2026.12.31.4 (test builds), Alexa Account Agent 2026.12.30.27 to 2026.12.31.2 | Media service source (delete and re-add from 2026.12.30.23): For You browsing with cover art and starting items on the Echo; picking an item opens Now Playing; title, artist and cover art on the Now Playing screen; room off stops the music; room on resumes it; the room turns on by itself when music starts on the Echo; the Now Playing row; Update Driver keeps settings and room connections | Room off sending the Echo home, room-on volume, Night Mode and the default pictures not confirmed yet. The Navigator shows these screens as lists |
| Echo Show 10 (generation not recorded) | Smart display without Fire TV, used with Echo Device | Not recorded | 2026.12.30.17 | Delete and re-add: Echo Device plus Echo Device Speaker (one input, one speaker output, one room output); the room's volume slider sets the Echo's level; Composer's device controls open without errors for both devices; the speaker is hidden from the Navigators | Mute, holds, Do Not Disturb and keypad links on this version not confirmed yet |
| Echo Show 10 (generation not recorded) | Smart display without Fire TV, used with Echo Device | Not recorded | 2026.12.30.9 | Adding the driver: it connected itself to the room's Audio End-Point and Audio Volume, linked to the Alexa Account Agent, and read the Echo's volume; Composer's device controls open without errors | Room volume, mute, holds and Do Not Disturb not confirmed yet |
| Echo Show 15 (1st generation) | Smart display with Fire TV | Fire OS 7575.1 | 2026.12.30.3 | Updater install from 2026.12.30.1 (pairing and Alexa sign-in kept), then adding the Alexa Account Agent: the agent took over the Echo Show's sign-in by itself, connected and listed the account's Echos, and the Echo Show read its volume and Do Not Disturb through the agent | Setting Do Not Disturb and the keypad links not confirmed yet |
| Echo Show 15 (1st generation) | Smart display with Fire TV | Fire OS 7575.1 | 2026.12.30.1 | Update Driver from the earlier build (pairing and Alexa sign-in kept), cloud volume by the direct speaker-volume call: setting levels from the Control4 volume slider, with Control4 and the Echo staying in step | Mute, volume up/down holds and feedback from voice changes not confirmed yet |
| Echo Show 15 (1st generation) | Smart display with Fire TV | Fire OS 7575.1 | 10 (before date versions) | PIN pairing, remote keys, opening Fire TV, Sleep to the Alexa home screen, launching apps from minidrivers, Alexa sign-in from the Composer tab, Alexa device list, cloud volume by the routine method, typing into Fire TV search from the tile | Amazon limited the routine method when volume changed quickly (HTTP 429), which led to the direct method in 2026.12.30.1 |

Control4 controller tested: CORE 3 running OS 4.3.0

## Music services

Now playing and transport depend on what the music service reports to Amazon. Only what was confirmed on real hardware is listed here.

| Service | Now playing read from Amazon | Shown in the Navigator | Play / pause / next / previous | Driver version |
|---|---|---|---|---|
| Amazon Music | Title, artist, album, cover art, playing state, track length and position | Title, "artist - album" and cover art on the Now Playing screen (from Echo Device 2026.12.31.1, album from 2026.12.31.6); a song's earlier thumbs up shown as a solid icon (2026.12.31.7); transport buttons, only those Amazon allows at the moment; starting items from For You | Play, pause, next and previous confirmed from the Navigator's transport bar and the Composer actions, including while the Echo plays in a speaker group (Amazon accepts a command in under a second; the group takes 2-3 s to react) | Echo Device 2026.12.30.22 to 2026.12.31.10, Alexa Account Agent 2026.12.30.22 to 2026.12.31.3 |
| iHeartRadio | Station name, station logo, playing state | Station name as the title and the service as the artist (from Echo Device 2026.12.30.30); starting stations from For You | Next and previous are not offered by the service for live stations | Echo Device 2026.12.30.30, Alexa Account Agent 2026.12.30.30 |

## Untested or partly tested

These have not been confirmed on an Echo yet. Reports are welcome.

| Model / feature | Status | Notes |
|---|---|---|
| Do Not Disturb, and the Do Not Disturb / Mute / Volume keypad links (2026.12.30.3) | Untested | Simulated tests pass |
| Echo Device mute, holds and Do Not Disturb (2026.12.30.9) | Untested | Simulated tests pass. The room volume slider is confirmed (see above) |
| Selecting Echo Device as a room source | Untested | Automatic room connections, the volume slider and hiding the speaker are confirmed (see above) |
| The Echo's own mute (2026.12.30.1) | Untested | Direct volume levels are confirmed (see above) |
| Volume up/down holds and Volume Refresh feedback from voice changes (2026.12.30.1) | Untested | Simulated tests pass |
| Remote tile with Remote / Search / Apps tabs | Untested | The earlier single Search page was confirmed |
| Echo Show 21 | Untested | Uses the same Fire TV service as the Echo Show 15 |
| Other Fire TV devices | Untested | The local remote service is the same, but this driver treats the device as an always-on display |
| Fire TV Key volume | Not working on Echo Show 15 | The Echo ignores the Fire TV volume keys |
| Speaker groups as linked rooms, group connections, saved groups as one Echo Device, Volume Controls, playback keypad buttons (2026.12.31.23) | Untested | Simulated tests pass. Needs Echo Device deleted and re-added |
| Alexa regions other than amazon.ca | Untested | amazon.com, amazon.co.uk, amazon.com.au and amazon.de are in the list |

## Planned improvements

1. **A much easier Amazon sign-in.** Signing the Alexa Account Agent in to Amazon takes several manual steps today: sign in in a browser, then paste the address of the page you land on back into Composer. Making this much simpler is the top priority.

## Known limitations

- **A room missing from Control4's list of rooms to link:** when Echo Device is added, it connects the room's Audio End-Point and Audio Volume to its speaker only if they are free, and never replaces a connection. If another device held them at that moment, the room plays the Echo but may not be offered when linking rooms from the app. Free those room connections in Composer, then delete and re-add the Echo Device: its report should then say "Connected: source to speaker, Audio End-Point, Audio Volume".

- The Echo's local Fire TV service has no number keys, colour buttons or speaker volume. Number buttons type digits into text fields instead.
- The Echo Show cannot sideload apps. Apps must come from the Amazon Appstore, and the minidriver's Fire TV ID (`UM_AMAZON`) must match the Appstore package name.
- Cloud volume needs internet access and an Amazon sign-in. If Amazon changes its service, only volume stops. Everything else stays local.
- The driver connects by IP address, so give the Echo a DHCP reservation.

## Requirements

- Control4 OS 3.0 or later (tested on 4.3.0)
- Echo Show with FireTV: an Echo Show 15 or 21 on the same network as the controller
- Cloud volume, Do Not Disturb and Echo Device: internet access and the Amazon account the Echos are registered to

## Installation

### Echo Show with FireTV

1. Download `echo_show_firetv.c4z` from the newest folder in [`c4z/`](c4z/). Keep the file name, because the remote tile's page address depends on it.
2. In Composer Pro, add **Echo Show with FireTV** to the room and connect it as the room's video and audio end point.
3. Set **Device IP**, run **Show Pairing PIN on Echo**, and type the PIN from the Echo into **Pairing PIN**.
4. Bind Universal Minidrivers to **App 1** to **App 25**. The **Mini Apps** property lists what each one will launch.
5. Optional cloud volume and Do Not Disturb: add the **Alexa Account Agent** and sign it in (see below), set **Volume Control** to **Alexa Cloud**, then choose the Echo in **Alexa Device**.
6. Optional: make the **Echo Show Search** tile visible in the room's Navigator menu (rename it to "Echo Show Remote" if you like).
7. Refresh Navigators.

### Alexa Account Agent and Echo Device

1. Download `alexa_account_agent.c4z` and `echo_device.c4z` from the newest folder in [`c4z/`](c4z/), then add **Alexa Account Agent** to the project (Agents) and sign in from its **Alexa Sign-in** tab. An Echo Show with FireTV that signed in by itself in an earlier version hands its sign-in over instead.
2. Add **Echo Device** for each Echo and choose it in **Alexa Device**. For an Echo that plays as one zone with others in an Alexa speaker group, picking that one Echo is enough; picking the saved group ("*name* (group)") makes the whole group one device instead.
3. When first added, the driver connects its source to its speaker, and its speaker to the room's **Audio End-Point** and **Audio Volume**, where those are empty (see **Room Connections**; **Connect to Room** makes the empty ones again). For keypads, connect a button to any of the button links (Do Not Disturb, Mute, Volume Up/Down, Play/Pause, Next, Previous, Thumbs Up/Down, Shuffle, Repeat) and set the LED behaviour to Follow Connection.

Each driver's Documentation tab has the full property, action and troubleshooting reference.

## Updates

The driver checks this repo for new releases. **Current Version** and **Server Version** (newest stable) are shown in Properties. **Available Versions** lists every newer release with its status (beta, stable...). Pick one and run **Install Selected Version**, or run **Update to Latest Stable**. **Automatic Updates** (off by default) installs stable releases once they have been stable for **Stable Days** days. Updates keep the driver's pairing, Amazon sign-in, bindings and programming. Release notes are in [`releases.json`](releases.json).

**Echo Device 2026.12.30.23 or earlier:** do not update to 2026.12.31.5 or later. Those versions use a media player source, and later versions use a media service source, which Control4 only creates when the driver is added. Delete the Echo Device and add it again with the newest file instead; it connects itself to the room again on the first add.

## Driver Hub

When the THEORY Driver Hub agent is installed, the drivers report to it. Read-only actions: **Echo Show Report** and **Read Echo Volume** (Echo Show with FireTV), **Echo Device Report** (Echo Device) and **Alexa Agent Report** (agent). Reports leave out IP addresses, tokens, serial numbers and account details.

## Adding a new device or feature

- **Local Fire TV control:** `Request`, `SendKey`, `LaunchApp` and the pairing functions in `src/driver/driver.lua`.
- **Shared code** is in `src/common/` and is packaged into each driver that uses it:
  - `alexa_account.lua`: Amazon sign-in, the session, and every Alexa call (volume, mute, Do Not Disturb, readings). They all go through `AlexaApi.send` and one request queue, so another call can be added in one place.
  - `echo_volume.lua`: the volume, mute and Do Not Disturb model (instant feedback, holds, pacing, retries).
  - `echo_controls.lua`: keypad buttons, variables, events and programming commands.
- **Which Alexa devices are listed:** the `SPEAKERS` table in `alexa_account.lua` (device families ECHO, KNIGHT, ROOK).

To report a device:

1. Install the driver and turn on Debug Mode.
2. Run **Print Diagnostics**. It prints the driver state and the Echo's status reply, without addresses or account details.
3. Open an issue with the model, Fire OS version, what works, what doesn't, and that output.
4. Or make the change yourself, run the tests (below) from the repo root, and open a pull request.

## Reporting problems

Open an issue with the driver version, Control4 OS version, Echo model and Fire OS version, what you expected, what happened, and the Lua output with Debug Mode on. Remove anything personal (IP addresses, device names, serial numbers, Amazon sign-in addresses) before posting.

## Building from source

Each `.c4z` file is a zip of its driver folder plus the shared files it uses:

```
python3 tools/build.py 2026.12.30.9      # writes c4z/2026.12.30.9/*.c4z
```

Simulated tests (Lua 5.1), from the repo root:

```
lua src/test_harness.lua    # Echo Show with FireTV volume model
lua src/test_family.lua     # all three drivers together: first installs, agent, sign-in hand-over and reboots, Do Not Disturb, keypads, updates
```

Releases are recorded in `releases.json` with `tools/releases.py`.

## Licence

Copyright (c) 2026-2027 Steven Stogrin and THEORY. Released under the MIT licence, see [LICENSE](LICENSE): anyone may use, change, share or sell this code, as long as the copyright and licence notice stay with it. It comes with no warranty.
