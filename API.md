# Echo API reference

Endpoint notes for the Echo family (Alexa Account Agent, Echo Device, Echo Show with FireTV). Last updated 2027-01-01.
Every endpoint and message the drivers use or have used. No real tokens, serials, customer ids or account details.

**Used**: a driver calls it today. **Not used**: known, not called. **Confirmed**: seen working on real Echos (date). **Simulated**: only in the test suites.

## Transport and auth

- Two separate services:
  - **Alexa web service** (cloud, unofficial): volume, mute, Do Not Disturb, now playing, transport, For You browsing, speaker groups and moving music. Reached by the Alexa Account Agent, which holds the one Amazon sign-in for the project. It can change without notice.
  - **Fire TV local service** (on the home network): remote keys, apps and text on an Echo Show with Fire TV. Used only by Echo Show with FireTV.
- Alexa host per region (the **Alexa Region** property): amazon.com uses `pitangui.amazon.com`; amazon.ca, amazon.co.uk, amazon.com.au and amazon.de use `alexa.<domain>`. Sign-in and token calls go to `api.<domain>` and `www.<domain>`.
- Alexa web headers: a browser `User-Agent`, `Referer` and `Origin` of the Alexa web page, `Cookie` (the session cookies), `csrf` (the csrf cookie value), `Accept: application/json`, and `Content-Type: application/json; charset=UTF-8` on bodies.
- A session lasts up to 20 hours; a 401/403 signs in again and retries once. A 429 carries a retry delay that the agent honours. All Alexa calls go through one queue in the agent.

## Sign-in (Amazon device registration)

### GET www.<domain>/ap/signin?... (opened by the user, not by the driver)
- The agent builds an OpenID/OAuth 2 sign-in link: `openid.oa2.client_id` = `device:<random id>`, `openid.oa2.response_type=code`, `openid.oa2.scope=device_auth_access`, PKCE `code_challenge_method=S256`, return page `/ap/maplanding`, the Alexa app's association handle.
- The user signs in in any browser and pastes back the address of the blank landing page, which holds `openid.oa2.authorization_code`. The password never reaches the driver.
- Used: yes (Alexa Sign-in tab, Create Sign-in Link action). Confirmed 2026-12-31.

### POST api.<domain>/auth/register
- Request JSON: `requested_extensions` (device_info, customer_info), `registration_data` (domain `Device`, app name and version, device type `A2IVLV5VM2W81` = the Alexa app, a random device serial, model and OS fields), `auth_data` (`client_id`, `authorization_code`, `code_verifier`, `code_algorithm` SHA-256, `client_domain` DeviceLegacy), `requested_token_type` (bearer, mac_dms, website_cookies).
- Returns: `response.success.tokens.bearer.refresh_token` (kept in the agent), `response.success.extensions.device_info.device_serial_number` (the identity this sign-in registered as; used as the controller when moving music).
- Used: yes. Confirmed 2026-12-31. The registration shows in the Amazon account's device list under the agent's app name.

### POST api.<domain>/ap/exchangetoken/cookies
- Request (form): `app_name`, `requested_token_type=auth_cookies`, `domain=www.<domain>`, `source_token_type=refresh_token`, `source_token`. Header `x-amzn-identity-auth-domain: api.<domain>`.
- Returns: `response.tokens.cookies` (per domain, `Name` / `Value` pairs): the session cookies.
- Used: yes (each session start). Confirmed 2026-12-30.

### GET <alexa>/api/language
- Returns: the account language. Used only because the answer sets the `csrf` cookie. If no csrf comes, the agent also loads `/templates/oobe/d-device-pick.handlebars` and the device list, which set it too.
- Used: yes. Confirmed 2026-12-30.

### GET <alexa>/api/users/me
- Returns: the customer; field read: `id` (customer id, used in routine bodies). 401/403 = sign-in rejected.
- Used: yes. Confirmed 2026-12-30.

## Devices and groups

### GET <alexa>/api/devices-v2/device?cached=false
- Returns: `devices[]`. Fields read: `serialNumber`, `deviceType`, `deviceFamily` (ECHO, KNIGHT, ROOK = Echos with a speaker; WHA = a saved speaker group), `accountName` (name in the app), `online`, `clusterMembers` (serials in a WHA group; offline Echos are left out). Sign-ins of type `A2IVLV5VM2W81` (Alexa app identities) are noted for the report.
- Used: yes (Echo list, groups, app identity). Confirmed 2026-12-30.

### GET <alexa>/api/wholeHomeAudio/v1/groups
- Returns: every speaker group with its full member list (also offline Echos): `id`, `name`, `members` (serial, device type), `mrmCategory` (USER_CREATED_MRM = the app's multi-room music group, USER_MODIFIED_SPACE_MRM = a room's speaker group, WHACS_CREATED_MRM / AUTO_MRM = Amazon's automatic "Everywhere", SMART_HOME_CREATED_MRM).
- Used: yes (group matching; Amazon's automatic groups are never matched). Confirmed 2026-12-31.

### POST <alexa>/api/wholeHomeAudio/v1/groups
- Request: `name`, `groupType` `A3C9PE6TNYLTCH`, `isCustomName` true, `members[]` (`dsn`, `deviceType`, `speakerChannel` "all"), `createOrUpdateClusterRequestContext.ingressMetadata` {`platform` APP, `category` UserCreated}.
- Returns: the new group (id). It is listed as a move target about 0.3 to 2 s later.
- Used: yes (agent makes "C4 - <rooms>" groups on the fly when no saved group matches). Confirmed 2026-12-31 (made in about 1.7 s).

### DELETE <alexa>/api/lemur/tail/{groupId}  and  DELETE <alexa>/api/wholeHomeAudio/v1/groups/{groupId}
- Lemur with body `{"clusterType":"A3C9PE6TNYLTCH"}`, then lemur with no body, then the whole-home call, tried in turn; the agent checks the group is really gone (Amazon can answer 200 and keep it).
- Used: yes, only for groups named "C4 - " that the agent made, never one that is playing. Confirmed 2026-12-31.

### GET / POST / DELETE <alexa>/api/phoenix/group/
- Returns: Alexa smart-home groups (rooms) as `applianceGroups[]` with `name`, `groupId`. POST makes one (`groupType` APPLIANCE, empty lists).
- Used: only to find and delete the empty group "C4" that earlier agent builds made. Nothing is created now. Confirmed 2026-12-31.

## Volume and Do Not Disturb

| Method | Path | Request / returns | Used | Confirmed |
|---|---|---|---|---|
| GET | `/api/devices/deviceType/dsn/audio/v1/allDeviceVolumes` | Returns the volume (0 to 100) and mute state of every Echo | yes (agent polls) | 2026-12-30 |
| POST | `/api/devices/{deviceType}/{serial}/audio/v2/speakerVolume` | `dsn`, `deviceType`, `volume`, `synchronous` true | yes | 2026-12-30 |
| POST | `/api/devices/{deviceType}/{serial}/audio/v2/speakerVolume/mute` | `dsn`, `deviceType`, `mute`, `synchronous` true | yes | 2026-12-30 |
| GET | `/api/dnd/device-status-list` | Returns each device's Do Not Disturb state | yes | 2026-12-30 (reads) |
| PUT | `/api/dnd/status` | `deviceSerialNumber`, `deviceType`, `enabled` | yes | not confirmed |

When Amazon refuses the direct volume call, the driver falls back to a one-step routine (below) with `Alexa.DeviceControls.Volume`, if the **Volume Method** allows it.

## Routines (spoken-style actions)

### POST <alexa>/api/behaviors/preview
- Body: `behaviorId` PREVIEW, `status` ENABLED, `sequenceJson` (a Sequence with one ParallelNode holding an OpaquePayloadOperationNode). Node types used:
  - `Alexa.DeviceControls.Volume` (device, customer id, locale, value): volume fallback.
  - `Alexa.DeviceControls.Stop`: the same as saying "Alexa, stop" to one Echo.
  - `Alexa.TextCommand` (text, e.g. "go home"): typed as if spoken. Also used for Voice Request (captured stations set to Voice Request, My Likes and My Soundtrack from agent 2027.01.01.25): "play <title> playlist|station from <service>[ on <group>]". Not confirmed for music yet.
  - `AlexaAnnouncement` (skill `amzn1.ask.1p.routines.messaging`; `expireAfter`, `content[]` with locale, display title/body and speak text, `target` customer id + devices by serial and `deviceTypeId`): says typed text on the chosen Echos. Used for Announcements. Confirmed 2027-01-01 (heard on the Echos); one-Echo targeting not confirmed yet.
  - `Alexa.Music.PlaySearchPhrase` (device, customer id, locale, `searchPhrase`, `sanitizedSearchPhrase`, `musicProviderId` e.g. AMAZON_MUSIC): plays music by name, the same as asking Alexa for it. Used for the My Likes and My Soundtrack rows until agent 2027.01.01.24. Confirmed 2027-01-01 (My Soundtrack played from its row).
- Returns: 200 with no useful body. Rate limited (429) quickly.
- Used: yes. Stop confirmed 2026-12-30. "Go home" after a stop: Amazon answers 200 but the screen stays (not working).

### POST <alexa>/api/behaviors/operation/validate
- Body: `type` (node type) and `operationPayload` (the node's payload as a JSON string).
- Returns: `result` (VALID when Amazon accepts it) and `operationPayload` (the checked payload, sent on to behaviors/preview). If the check fails, the payload is sent as built.
- Used: yes, before `Alexa.Music.PlaySearchPhrase`. The play worked 2027-01-01; whether Amazon answered VALID was not recorded.

## Now playing and transport

### GET <alexa>/api/np/list-media-sessions?deviceSerialNumber=&deviceType=
- Returns: `mediaSessionList[]` for the whole account (whichever Echo is asked). Each session: `taskSessionId`, `endpointList` (the Echos and groups playing it; singletons and clusters with `memberList`), and now-playing info: state (PLAYING, PAUSED...), `infoText` (title, subText1/2 = artist, album), `mainArt` (image URLs), `provider` (service name), `progress` (length and position in ms), `transport` (next, previous, playPause, shuffle, repeat, thumbsUp, thumbsDown as ENABLED / DISABLED / HIDDEN / SELECTED), `mediaId`.
- Used: yes (one shared read about every 8 s covers all Echos). Confirmed 2026-12-30.

### POST <alexa>/api/np/command?deviceSerialNumber=&deviceType=
- Body: `{"type":"PlayCommand"|"PauseCommand"|"NextCommand"|"PreviousCommand"}`, `{"type":"ShuffleCommand","shuffle":bool}`, `{"type":"RepeatCommand","repeat":bool}`.
- Sent to the group when the Echo is playing in one (404 from one tries the other).
- Used: yes. Play/pause/next/previous confirmed 2026-12-30. Shuffle/repeat presses: not confirmed.

### POST <alexa>/api/media/thumbs-up  and  /api/media/thumbs-down
- Body: `deviceSerialNumber`, `deviceType`, `referenceId` (the `mediaId` playing), `mediaOwnerCustomerId`, `goToNext`.
- Used: yes. Thumbs up confirmed 2026-12-31. Amazon has no call to remove a like.

### GET <alexa>/api/np/list-targets?deviceSerialNumber=&deviceType=&taskSessionId=
- Returns: `targetList[]`: each `endpoint` (an Echo or group, as Amazon writes it) with a cast eligibility (UNCONSTRAINED, or DISCOURAGED with a reason such as STATIC_GROUP_NETWORK_MISMATCH, IN_OTHER_NETWORK, IN_OTHER_MEDIA_QUEUE). DISCOURAGED does not block a move.
- Used: yes (asked as the agent's own app identity). Confirmed 2026-12-31.

### POST <alexa>/api/np/cast-media-session
- Body: `taskSessionId`, `controllerEndpoint` `{"id":{"deviceSerialNumber","deviceType"}}` (the agent's own app identity from sign-in), `targetEndpointList` = the target group endpoint copied from list-targets, plus each member as an `NPSingletonEndpoint` (types `NPSingletonEndpoint` / `NPClusterEndpoint` with `memberList`, model `com.amazon.dee.web.coral.model`).
- Returns: `successfulEndpoints`, `rejectedEndpoints`. A move always starts playback on the target; there is no keep-paused option. Without `controllerEndpoint`: 400.
- Used: yes (room added or dropped from the music). Confirmed 2026-12-31.

### Read-only diagnostics (hub probe only)
`/api/np/player`, `/api/media/state`, `/api/media/queue`, `/api/media/historical-queue`, `/api/music/recently-played-with-books`, `/api/music/allowedProviders`: read by the agent's hub probe only. `/api/np/player` answers with nulls; the two history calls answered empty. Not used otherwise.

## For You browsing

| Method | Path | Returns | Used | Confirmed |
|---|---|---|---|---|
| GET | `/api/entertainment/v1/screen` | `sections[]` (Recently Played, radio, service recommendations...), each with `mediaCollection.contentToken` | yes | 2026-12-30 |
| GET | `/api/entertainment/v1/mediaCollections?contentToken=` | A section's items: title, subtitle, images (sizes), and an action: play (method, path, body template with `$dsn` / `$deviceType`, usually PUT `/api/entertainment/v1/player/queue`), browse (its own content token), or open app (skipped) | yes | 2026-12-30 |

Empty sections are hidden. Tokens stay in the agent; the Echo drivers only see short item keys.

My Likes and My Soundtrack: Amazon gives neither a fixed id. Played by voice, each plays as a queue made for that play (`QueueEverywhereReference` with a `queueId`; `metadataType` PLAYLIST or STATION; the name in `nowPlayingData.infoText.subText2`). After a play, Recently Played lists My Likes by name with a normal play action; My Soundtrack only appears under the song's title. So the agent pins both at the top of the Amazon Music section: My Likes plays its Recently Played entry when there is one, otherwise both ask by name (`Alexa.Music.PlaySearchPhrase`). Confirmed 2027-01-01: what Amazon returns, and both rows play on an Echo Show (Alexa Account Agent 2027.01.01.5).

## Fire TV local service (Echo Show with FireTV)

- HTTPS on port **8080** of the Echo Show (self-signed certificate, not verified), header `x-api-key` (a fixed value in the source) and, after pairing, `x-client-token`. JSON bodies.
- DIAL wake: `POST http://<ip>:8009/apps/FireTVRemote` reopens the 8080 service when it has gone idle (about 0.5 s). The driver wakes and retries once when a call gets no answer.

| Method | Path | Request / returns | Used | Confirmed |
|---|---|---|---|---|
| POST | `/v1/FireTV/pin/display` | `friendlyName`: shows a PIN on the screen (no token needed) | yes | 2026-12-30 |
| POST | `/v1/FireTV/pin/verify` | `pin`: returns the client token in `description`; 429 = too many tries | yes | 2026-12-30 |
| POST | `/v1/FireTV?action=<key>` | Keys (home, back, menu, dpad, select, sleep...); optional `keyActionType` keyDown / keyUp for holds | yes | 2026-12-30 (volume keys do nothing on an Echo Show 15) |
| POST | `/v1/media?action=play` | Play/pause | yes | not confirmed |
| POST | `/v1/media?action=scan` | `direction`, `durationInSeconds`, `speed`, optional key action | yes | not confirmed |
| POST | `/v1/FireTV/app/{package}` | Launch an app; `/v1/FireTV/app/settings` opens Settings | yes | 2026-12-30 |
| GET | `/v1/FireTV/appsV2` (fallback `/v1/FireTV/apps`) | Installed apps (name, package) | yes (List Apps action) | 2026-12-30 |
| GET / POST | `/v1/FireTV/keyboard` | GET: keyboard `state`; POST `text`: fill the field | yes | not confirmed |
| POST | `/v1/FireTV/text` | `text`: one character (older Fire OS) | yes | not confirmed |
| GET | `/v1/FireTV/status` | Device status | diagnostics only | |

## Messages between the drivers

Control4 `SendToDevice`; all parameters are strings. `REQ` pairs an answer with its request.

Echo driver to agent:

| Message | Parameters | Meaning |
|---|---|---|
| `ALEXA_HELLO` | `DEVICE_ID`, `LABEL`, `ECHO_ID`, `HAS_SIGNIN`, `DND_BYPASS` (+ `NP`, `SRC`, `SPK`, `ROOM`, `PAUSE_OFF` from Echo Device) | Register for one Echo |
| `ALEXA_SEND` | `DEVICE_ID`, `REQ`, `LABEL`, `KIND` (level, mute, dnd), `VALUE`, `PREF` (+ `GROUP_VOL`) | Change volume, mute or DND |
| `ALEXA_READ` | `DEVICE_ID`, `REQ`, `LABEL` | Read volume, mute, DND |
| `ALEXA_NP_READ` | `DEVICE_ID`, `REQ`, `LABEL` | Read now playing |
| `ALEXA_NP_COMMAND` | `DEVICE_ID`, `REQ`, `LABEL`, `CMD` (Play, Pause, Next, Previous, Stop, ShuffleOn/Off, RepeatOn/Off, ThumbsUp, ThumbsDown) | Transport |
| `ALEXA_BROWSE` | `DEVICE_ID`, `REQ`, `LABEL`, `ID` (empty = sections) | For You list |
| `ALEXA_PLAY_ITEM` | `DEVICE_ID`, `REQ`, `LABEL`, `ID` | Play a For You item |
| `ALEXA_ROOM_OFF` / `ALEXA_ROOM_JOIN` | `DEVICE_ID` | A linked room turned off / on |
| `ALEXA_BYE` | `DEVICE_ID` | Driver removed |
| `ALEXA_SHARE_TOKEN` | the old sign-in | Echo Show hands its earlier sign-in to the agent (only when asked) |

Agent to Echo driver:

| Message | Parameters | Meaning |
|---|---|---|
| `ALEXA_DEVICES` / `ALEXA_AGENT_HELLO` | `LIST`, `IDS` (each entry's id, a short code made from its serial, same order as LIST), `STATUS`, `SIGNED_IN`, `CONNECTED`, `AGENT_ID` | Echo list and sign-in state |
| `ALEXA_RESULT` | `REQ`, `CODE`, `RETRY_MS`, `METHOD` (browse adds `ITEMS`, `COUNT`) | Outcome of a request |
| `ALEXA_STATE` | `LABEL`, `VOLUME`, `MUTED`, `DND`, `REQ` | Readings |
| `ALEXA_NP` | `STATE`, `TITLE`, `ARTIST`, `ALBUM`, `ART`, `PROVIDER`, `LENGTH`, `POSITION`, `NEXT`, `PREVIOUS`, `PLAYPAUSE`, `SHUFFLE`, `REPEAT`, `THUMBS_UP`, `THUMBS_DOWN` (+ `PUSH`, `LINK_ROLE`, `LINK_SRC`, `LINK_LEADER`, `LINK_GROUP_DEVICE`) | Now playing, asked or pushed every ~8 s |
| `ALEXA_PEERS` | `LIST` (device:source:speaker;...) | Other Echo Devices, for the group connections |
| `ALEXA_GROUP_STOP` | | Every linked room is off: stop the music |
| `ALEXA_SHARE_REQUEST` | | Agent asks the Echo Show for its earlier sign-in |

The agent's own page (Alexa Sign-in tab) sends `ALEXA_SIGNIN_LINK`, `ALEXA_SIGNIN_COMPLETE`, `ALEXA_STATUS_REQUEST`; `ECHO_UI` carries page data. Used: all. Confirmed 2026-12-30 and 2026-12-31 on the Echo models in the README tested table.
