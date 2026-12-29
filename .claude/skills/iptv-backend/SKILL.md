---
name: iptv-backend
description: How Plezilo's IPTV sources work (MediaBackend.iptv, the sixth backend) — M3U/M3U8 playlists, Xtream Codes logins and XMLTV guides read and stored on the device, Live TV with groups, catch-up, reminders, the IPTV player OSD, the 2/4-channel multiview, Xtream movies and series, local recording — and how to change, test and debug them. Use whenever you touch lib/services/iptv/, IptvConnection, IptvMediaItem, the add-source or source-settings screens, the Live TV Channels tab or group bar, the IPTV live OSD, or when a user reports an IPTV playlist, guide, catch-up, playback or recording problem.
---

# IPTV sources (`MediaBackend.iptv`)

An IPTV source is something the user brings: an M3U playlist (address or file) or an Xtream Codes login,
plus XMLTV guides. There is no media server: Plezilo reads the playlist and guide itself, stores them in its
own database and plays the provider's stream addresses directly. Follow `media-backend-integration` for the
app wiring; this skill holds the formats, the architecture and the pitfalls.

## Rules (non-negotiable)

- **No sources ship with the app.** No sample playlists, no provider names, no links to IPTV services, no
  wording that suggests where to get streams. Test data lives in `test/` and names `*.example` / `iptv.test`
  hosts only.
- **Credentials:** the playlist address, the Xtream server, username and password and the guide addresses are
  encrypted at rest (`CredentialVault._tokenKeysForKind('iptv')`: `m3uUrl`, `xtreamServer`, `xtreamUsername`,
  `xtreamPassword`, `epgUrls` — the guide list is stored as one newline-joined string for that reason).
- **Never log a stream or API address.** Xtream URLs carry the login in the path (`/live/u/p/1.ts`) or the
  query (`player_api.php?username=&password=`). `IptvClient._registerSecrets` registers the password,
  username, server and playlist addresses with `LogRedactionManager`; every log line still names only
  decisions (`[iptv] …`), counts and status codes. The database stores no Xtream stream URL: channels keep
  their `xtream_id`, the address is built when played or recorded.
- Decisions are logged with the `[iptv]` prefix.

## Architecture

| Piece | File |
|---|---|
| Connection (settings, secrets) | `IptvConnection` in `lib/connection/connection.dart` (id `iptv-<time><random>`, no `:`; also the server id) |
| Item variant | `MediaItem.iptv` / `IptvMediaItem` (`lib/media/media_item.dart`); ids in `iptv_ids.dart` (`m`, `s`, `s<id>.<n>`, `e<series>.<ep>`, `c<channel>`, `r<recording>`) |
| Capabilities | `ServerCapabilities.iptv`: liveTv, liveTvDvr (local recording), richHubs, continueWatchingRemoval, no transcoding |
| M3U parser | `m3u_parser.dart` (line-based, constant memory) |
| XMLTV parser | `xmltv_parser.dart` (XML events via `package:xml` `XmlEventDecoder`, gzip sniffed by magic bytes) |
| Xtream API | `xtream_api.dart` (`player_api.php` actions, `xmltv.php`, stream and timeshift URLs) |
| Catch-up URLs | `iptv_catchup.dart` (`default`/`append`/`shift`/`flussonic`/`xc`, placeholders) |
| Guide matching | `iptv_epg_matching.dart` (manual → `tvg-id` exact/case-insensitive → normalised name) |
| Database | `iptv_store.dart`: `IptvDatabase` is its **own** drift database (`iptv.sqlite`, plain SQL, no codegen), `IptvStore` the queries |
| Refresh | `iptv_sync_worker.dart` (the import), `iptv_sync_service.dart` (scheduling, background isolate, status) |
| Client | `iptv_client.dart` (+ parts `iptv_client_live.dart`, `iptv_client_dvr.dart`) |
| Cache | `IptvApiCache` (detail items only), registered in `main.dart` |
| Recording, reminders, parental gate | `iptv_recorder.dart`, `iptv_client_dvr.dart` (DVR adapter, series rules), `iptv_reminders.dart`, `iptv_os_notifications.dart`, `iptv_parental.dart`; Android `kotlin/.../iptv/IptvRecordingService.kt` |
| Removal | `iptv_source_cleanup.dart` (called by `ProfileConnectionCleanup`) |
| Screens | `lib/screens/settings/add_iptv_screen.dart`, `iptv_source_settings_screen.dart`, `iptv_group_editor_screen.dart`, `iptv_channel_editor_screen.dart`; Live TV: `tabs/channels_tab.dart`, `live_tv_group_bar.dart`, `iptv_live_actions.dart`; player: `video_player/live_channel_zapper.dart`, `video_player/parts/live_osd.dart`, `widgets/video_controls/iptv/live_channel_osd.dart` |

Why a separate database: guides of hundreds of thousands of rows must not weigh on the app database's
migrations, backups or tvOS recovery store, and a source's data must be droppable at once. The main isolate
opens it with `NativeDatabase.createInBackground` (queries never run on the UI isolate); the refresh worker
opens the same file in its own isolate (`IptvDatabase.openSync`); WAL mode lets both work.

### Refresh

- `IptvSyncService.watch` is called by `MultiServerManager.addIptvConnection` (every bind). It checks every
  15 min; a source is refreshed when its playlist or guide is older than its interval (or never read; a
  failure is retried after 30 min). `refresh()` shares a running refresh of the same source and runs sources
  one at a time.
- **Automatic refreshes start late** (2.74.0 crash on a 10k-channel Fire TV): the app's service
  (`_production()`) waits `startDelay` 60 s **and** `homeLoaded()` (called by `DiscoverScreen` once its first
  load settles), at most `startDeadline` 3 min; asked refreshes (`refresh()`: add source, *Refresh now*, Live TV
  retry) run at once. The add screen queues the new source's guide itself. Tests construct the service with
  zero delays (the default), so `watch` checks at once.
- **Crash-loop guard**: `_run` writes meta `refresh_running_since` before any refresh and clears it at the end
  (success or a caught failure). The first `check` of a source per run (`_checkMarker`, shared by concurrent
  checks) that finds it left behind means the app died mid-refresh: it counts `refresh_interrupted`, records the
  playlist sync error `interrupted` (settings show `t.iptv.refreshInterrupted`), and skips that source's
  automatic refresh for the rest of the run; from the second interruption in a row it also sets
  `refresh_hold_until` = now + playlist interval. A refresh that finishes clears all three. Manual refresh is
  never blocked. `[iptv] last refresh did not finish …` names the decision.
- The work runs in `Isolate.run` (`_spawn(job)`: the closure holds only the job; `IptvConnection` is plain
  data). Progress comes back over a `SendPort` into `statusOf(id)` (the settings page shows it). **The isolate
  shares the isolate group's heap and GC with the UI** (so does drift's background database isolate): anything
  the import holds at once freezes the UI and can get the app killed on a low-RAM TV. Never build a whole list.
- **Lists stream into staging tables**: `channels_staging`, `vod_staging`, `epg_channels_staging` (schema 3),
  written about 2000 rows at a time (`IptvSyncWorker.importBatch`) and swapped in by one transaction each
  (`commitChannelImport`, `commitVodImport`, `commitEpgChannelImport`, like `commitProgrammeImport`). A failed or
  cut-off import never commits, so the old data stays. M3U lines go straight to staged batches (the header's
  catch-up defaults are known from the first line). Xtream `get_live_streams` / `get_vod_streams` / `get_series`
  go through `XtreamApi.forEachRow`: `JsonArraySplitter` (`json_array_splitter.dart`) splits the byte stream into
  top-level elements (strings, escapes and depth tracked; an object keyed by index yields its values; `null`,
  `{}` and scalars yield nothing; HTML or an early end is a `FormatException` → `not json`) and each element is
  `jsonDecode`d alone; network chunks are fed in 32 KB slices so a batch stays near 2000 rows. Only category
  names and group order are kept while rows stream. `maxListRows` (5 million) only stops an endless answer.
  `liveStreams()` etc. still return whole lists, for small lists and tests only.
- **Refresh order** (`runIptvRefreshSteps`, used by the isolate job and in-process): live channels
  (`importPlaylist(c, withVod: false)`), then the guide (`importEpg`), then Xtream movies and series
  (`importVod`, its own sync kind `vod`). Each step is caught and recorded on its own; the first error is
  reported. `refresh(vod:)` defaults to `playlist`; the add screen imports the playlist alone, then queues guide
  + VOD. `importPlaylist(c)` without `withVod: false` still imports VOD too (tests and helpers).
- **Guide downloads**: 120 s for the answer to start, then a 60 s stall timeout per chunk (`'stalled'`), no total
  cap; the source's User-Agent (else `Plezilo`) and Referer are sent; gzip is sniffed from the magic bytes
  (`XmltvStreamParser.decodeBytes`), whatever the content type says. Meta `guide_state`
  (`IptvMetaKeys.guideState`): `{own: ok|empty|failed|none, error, programmes}` for the source's own guide
  (Xtream `xmltv.php`, the playlist header's); the settings "Guide" row turns it into a sentence (origin ·
  programmes · channels read from the provider · updated …, plus the failure and the fallback). "Refresh guide"
  reads only the guide.
- **Xtream per-channel guide fallback** (`iptv_client_guide.dart`, `_IptvGuideFallback`): a channel with an
  Xtream stream id and nothing stored for the next hour under its `IptvChannel.guideKey` (`epg_id`, else
  `xs:<stream id>`) has its listing read from `get_simple_data_table` (else `get_short_epg&limit=12`) and stored in
  `programmes` (`putChannelProgrammes`), with `epg_fetched` (schema 4) giving a 2 h freshness (a failure is also
  marked, so a failing provider is not hammered). At most 4 at once, one in flight per channel. Listings use
  `start_timestamp`/`stop_timestamp`, else `start`/`end` in the server's local time minus
  `XtreamAccount.serverOffset` (`XtreamApi.parseListings`). Triggers: `nowNext` (banner, channel list, mini guide;
  waits up to 8 s) and the guide grid through `LiveTvGuideOnDemand.channelsShown` (the grid reports channel rows
  as they are built, debounced; it reloads its schedule on `guideFilled` = `IptvDataRevision.guide`). A guide
  refresh's commit clears `epg_fetched`. Never `await` `_inFlight.remove(...)` in `whenComplete` (it returned the
  future itself and deadlocked).
- Guide matching and the guide's wanted ids read channels with `forEachChannelGuideKey` (a few columns, 5000 a
  page), never `store.channels`.
- Playlist: channels are swapped in by one transaction. Ids are stable across refreshes — Xtream `x<stream_id>`,
  M3U `sha1(group, name, tvg-id)[:16]` (`~2` for duplicates) — because favourites, recents and the user's
  channel changes are keyed by them. Stream addresses often carry rotating tokens, so they are not part of
  the id.
- Guide: every guide address (the user's, then the source's own: header `url-tvg`/`x-tvg-url`, or Xtream
  `xmltv.php`) is streamed into `programmes_staging`, then swapped in with one transaction
  (`commitProgrammeImport`), so the guide is never seen half imported. Only guide channels some playlist
  channel can use are kept (wanted ids and normalised names), only inside the window (past N days for
  catch-up, future M days), and a guide channel already covered by an earlier guide is skipped. If every
  guide fails the previous guide stays.
- After either import `rematch` stores each channel's guide id. Time shift is applied when read
  (`source epgShiftMinutes + channel shiftMinutes + tvg-shift hours`), never stored.
- `IptvDataRevision.bump(id)` after a refresh or a user change; `onSourceUpdated` (wired in `MainScreen`)
  re-checks Live TV availability and libraries; the Live TV screen reloads on `IptvDataRevision.changes` and
  `IptvParentalGate.revision`.

**2.96.0:** a refresh asked for while another runs shares it only when that one covers it (same settings, same
parts); otherwise one follow-up runs after it. A failed refresh is not retried for 30 minutes, also after an
earlier success. When some guides of a source fail, `commitProgrammeImport(keepOthers: true)` replaces only the
channels the others brought. Old programmes are pruned at every guide import.

**2.99.0:** a playlist entry needs an address with a scheme (`_hasScheme`), so an error page answered with 200 is
"the playlist has no channels" and the old list stays. A guide that fails half way takes its staged rows back
(`unstageProgrammes`); the failure is recorded beside the success. `refresh(again: true)` always runs once more (a
channel mapped by hand). A source removed during its refresh is cleared again at the end (`_forgotten`). A recording
whose channel cannot be resolved is tried every 30 s until its stop; `main.dart`'s resolver builds a client of its own
for a source no open profile has. Failed recordings stay listed 14 days (`LiveTvRecording.failure`). The group and
channel editors ask for the PIN while groups are locked (`_openUnlocked`). `LiveTvScreen` keeps its body on reloads;
`GuideTab.reloadPrograms` keeps position and focus.

**Login in playlist addresses** (`IptvLoginMask`): a `get.php?username=&password=` playlist writes its login into
every address. `channels.url`, `catchup_source`, `vod.url` and the header guides are stored with a mark in its
place; `liveUrlOf`, `catchupUrlOf`, `streamUrlFor` and `guideUrls` put it back from the encrypted connection.
Never use a stored `url` directly. Addresses of other forms (a token in the query) are stored as they are.
Every address about to be opened goes through `LogRedactionManager.registerStreamUrl` (players print it).

### Live TV

- `IptvClient.shownChannels()` is the one channel list: hidden channels, hidden groups and (while locked) the
  parental groups left out, group order (user's, then source's), playlist order inside, numbered by
  `numberChannels` (user's number, then `tvg-chno`/Xtream `num` in playlist mode, the rest after the highest
  number; duplicates renumbered). Cached per parental/data revision.
- **What must not build the full list** (per launch, on the UI isolate): `isAvailable` (a count unless the list
  is warm), Home's favourites row and `nowNext` (`_shownByIds` / `_warmChannels`: one-row reads, number = the
  channel's own until the list is built), search (`store.searchChannels` + `channelIdsByEpg`), Continue Watching
  and the Home/library hubs (SQL `LIMIT`; `store.groups(..., withCounts: false)` for hidden categories, and one
  grouped count instead of a correlated count per group; `added` sorts on `v.added` so `vod_added` serves it).
  Live TV's guide/Channels tab and zapping still use `shownChannels()`.
- `_IptvLiveTvSupport` implements `LiveTvSupport`, `LiveTvChannelGroups` (groups, recents) and
  `LiveTvRecordedItems`. Favourites are local (`favorites` table), `serverSlice` mode, store key
  `iptv:<id>`.
- `LiveTvChannel` gained `group`, `catchupDays`, `radio` (not in JSON). The group bar and Channels tab appear
  only when a Live TV source implements `LiveTvChannelGroups`, so Plex/Jellyfin/Tofa are unchanged.
- A **Favorites tab** (`LiveTvTab.favorites`, after Guide, same `LiveTvChannelGroups` gate) lists the favourite
  channels in their saved order with the Channels tab's rows (`ChannelsTab` with `emptyMessage`); the reorder
  button shows on it too. A channel is added or removed with the star (touch, mouse), holding OK or the Menu key
  on a Channels row (`enableLongPress`: without it a remote could never favourite from that tab), or the guide's
  long press / `F`; each toggle shows "Added/Removed … to/from favorites".
- `IptvLiveSession`: `streamUrlAt()` is the live address; for a catch-up channel `captureBuffer` spans the
  archive (`catchup-days` back to now) and `streamUrlAt(offset)` builds the archive address for that point
  (the live edge, within 45 s, plays live again). The player's existing time-shift machinery does the rest
  (seek bar, skip, "watch from start", `startLivePlaylistFromBeginning` = mpv `live_start_index=0` only on
  time-shifted opens; plain live opens never get it). `reportTimeline` returns a fresh window. `recover()`
  waits with back-off (1, 2, 4, 8, 15 s), probing the address, then hands itself back.
  `LiveTvStreamHeaders` carries the source's and the channel's user-agent/referrer to every open
  (`_openLiveStream` reads it from the session).
- `LiveTvSessionArgs.startAtEpoch` starts a tune at a chosen point of the window (catch-up of a past
  programme); IPTV launches default to joining live (`navigateToLiveTv` maps `ask` to `live` for IPTV).

### Player OSD (IPTV only)

`_initLiveOsd` builds a `LiveChannelZapper` (pure, tested) and a `LiveChannelOsdController` when the session
is IPTV. `PlexVideoControls.liveKeyHandler` offers keys to it first. With the controls down: Up/Down,
Channel±, Page Up/Down zap (queued); digits type a number (1.8 s timeout, OK commits; exact number, else
prefix); Last/`L` or a lone `0` recalls; Info/`I` banner; Menu/`M` raises the controls; OK opens the mini
guide; Left opens it on a channel without an archive (with one, Left/Right seek). With the controls up only
digits and Channel± keys are taken. Back is untouched. The mini guide offers Watch from start, Record and
Player controls above the channel list.

### Multiview (2 or 4 channels at once; Android only)

`MultiviewScreen` (`lib/screens/livetv/multiview_screen.dart`) shows two (side by side) or four (2×2) IPTV
channels. Each box picks its own channel (Select / tap on the focused box / long-press / Menu opens a side
picker with search and "Remove channel"; Channel± / Page Up/Down step the box through the list). **The box with
focus plays its sound**, the others run at volume 0; an empty box with focus is silent. Entry points: the Live TV
app bar's grid button (`canOfferIptvMultiview`: platform supported and an IPTV channel present) and the mini
guide's "Multiview" button, which stops the player first (`_exitPlayerRoute(stop: true)`) and puts the
channel in the first box.

The main player owns one native surface, so the multiview has its own players: `MultiviewPlugin.kt`
(`com.plezy/multiview` + `/events`) runs up to four ExoPlayers, each into a Flutter `SurfaceProducer` texture,
with the source's headers (`setDefaultRequestProperties`, default UA "Plezilo"), TS flags for live streams, decoder
fallback, and `setMaxVideoSize` (1080p for two boxes, 720p for four, so adaptive streams pick a smaller
variant). Audio focus is taken once for all boxes (ExoPlayer's own handling would make them pause each other).
Errors report the code name only. `MultiviewController` (pure Dart, `MultiviewBackend` is faked in
`test/services/iptv/multiview_test.dart`) owns the boxes: focus → volumes, layout switches (two keeps boxes 1–2
and stops 3–4; four restarts 3–4), reconnect with back-off (2, 4, 8, 15 s; gives up after 8 tries with Try
again). `MultiviewBackend.isSupported` is Android only: Apple, Windows and Linux have no texture player yet
(the entry points stay hidden there). Log lines: `[iptv] multiview opened|layout|tile N of M tuned|dropped
<code>|gave up`.

### Xtream movies and series

Libraries `movies` / `series` (only with `includeVod` and rows present). Categories are the genre filter
(`MediaFilterField.genre` → category ids) and the Genres tab. Details come from `get_vod_info` /
`get_series_info` (cached 30 min in memory, shared in-flight, mapped items also in `IptvApiCache` for a slow
or offline provider). Progress and watched state are local (`progress` table); past 90 % counts as watched;
Continue Watching rows are built from the stored `meta`. `marksWatchedOnPlaybackStopped` is false, so the
player's explicit mark is what stores "watched". Downloads are off (`MediaBackend.supportsDownloads`).

**M3U movie files** (opt-in `IptvConnection.m3uMoviesAsVod`, off by default, "Treat movie files as movies"):
`IptvSyncWorker.looksLikeMovie` routes an entry to the `vod` table (kind movie, id `m<sha1>`, category = its
group) when its address ends in a video-file extension (`mp4 mkv avi mov m4v wmv flv webm mpg mpeg divx ogv
3gp`), or its group matches `\b(movies?|vod|films?|series|cinema)\b` and the address is not `.ts`/`.m3u8`/
`/live/`; an entry with catch-up stays a channel. Such rows keep `url` and `headers` (vod columns added in
schema 2; Xtream rows never store an address). `streamUrlFor` plays `row.url`, and `streamHeaders` adds the
entry's headers (`_itemHeaders`, set by the last `streamUrlFor`; the resolver reads `streamHeaders` right
after `getPlaybackInitialization`). Turning the setting off empties the library on the next refresh.

**Stream headers reach both players** (checked in code, round 2): VOD uses `PlaybackContext.streamHeaders`
(= `client.streamHeaders`) → `Media.headers`; live uses `LiveTvStreamHeaders.streamHeaders` (source + channel
headers). ExoPlayer: `ExoPlayerCore.open` → `httpDataSourceFactory.setDefaultRequestProperties(headers)`; the
DefaultHttp and Cronet factories set no `userAgent` of their own (Media3 1.11 overrides `User-Agent` only when
the factory has one), so the source's `User-Agent` and `Referer` are sent. mpv (desktop and the Android
fallback): file-local `http-header-fields` on `loadfile`; FFmpeg's http protocol skips its own `User-Agent`
when the header list has one. A new factory `.setUserAgent(...)` would silently override IPTV user-agents.

### Recording

`IptvRecorder` (runs in the app process): TS copied byte for byte with reconnects; HLS by polling the best
variant and appending segments. Files in `<app support>/iptv_recordings/<id>.ts`. `restore()` at start-up marks
cut-off recordings `failed/interrupted`, missed ones `failed/missed`, re-arms scheduled ones. Finished
recordings list through `LiveTvRecordedItems` and play from `file://`.

DVR adapter (`_IptvDvr`): the template offers "Record episode" (typeEpisode) and "Record series" (typeSeries,
settings `new_only` bool, `any_channel` bool, `keep_last` int ≥ 0, labelled with the shared
`liveTv.recordSettings.*` strings). Keys: a recording `iptvrec:<id>`, a rule `iptvrule:<id>`;
`fetchSchedule` tags airings set to record (`subscriptionID` / `grandparentSubscriptionID`) so the guide and
details sheet show them. **Series rules** (`recording_rules` table, `IptvRecordingRule`): match the stored
guide by exact lower-cased title (`programmesTitled`), on the rule's channel or any shown channel with the same
guide id, `newOnly` uses XMLTV `<new/>` (`programmes.is_new`; Xtream's short guide has no such flag).
`IptvClientRules.expandRecordingRules()` schedules each matching future airing once: an episode key
`ep:<episode-num>` else `sub:<sub-title>` else `at:<start>` (per rule; failed ones may be retried; cancelled
ones are not), and never a channel+start already booked. It runs when a rule is made or edited (edit cancels the
rule's scheduled airings first), after every refresh (`IptvSyncService.onGuideRefreshed`, wired in `main.dart`,
independent of the UI) and at start-up after `restore()`. `keep_last` is enforced after each successful
recording of the rule and on edit (`IptvRecorder.enforceKeepLast`, oldest completed recordings and files go).
Deleting a rule cancels its scheduled airings and keeps finished recordings.

**Android background** (`IptvRecordingService`, `com.plezy/iptv_recording`): the recorder sends `setState`
(active titles, next scheduled start) on every change. While a recording runs or one is due within 12 h,
`PlezyActivity.onPause` starts a foreground service (type `specialUse` from Android 14, because Android 15 ends
a `dataSync` one after 6 hours; `dataSync` below) with an ongoing notification ("Plezilo is
recording" / "has a recording due"); `onResume` stops it, and it stops when nothing is armed. It must start
from `onPause` (Android 12+ refuses a foreground-service start from the background). It keeps the process
alive while the app is in the background; swiping Plezilo away still ends it, and a recording due while the
app is closed does not start (the scheduled message says so: `liveTv.iptvRecordingScheduled`). The service holds
a wake lock from an hour before a recording (an inexact alarm wakes it then) and a Wi-Fi lock while one runs;
Dart timers stop while the device sleeps, so `_arm` re-checks the clock every 30 s. A running service is
refreshed in place, never started again. iOS/desktop:
no change (iOS suspends a backgrounded app; desktop apps keep running).

**Interruptions** (2.96.0): no data for 25 s, a drop or a refusal reconnects with a back-off (a connection counts
as working after 64 KiB); the recorder gives up after 7 failures only while nothing is recorded. After an exit
`restore()` carries on in the same file while the programme is on, else lists the part as the recording; `bytes`
is always the file's length. HLS segments are told apart by sequence number and path (tokens change).

**Multiview** stops every tile while the app is hidden and tunes them again on return; tiles decode sound only
(no passthrough); a lasting audio-focus loss is asked for again at the next box picked.

### Reminders

`IptvReminders` (stored in `reminders`) with an `IptvReminderNotifier`: `IptvOsNotifications`
(flutter_local_notifications 22.x, BSD-3; v23 needs compileSdk 37) on Android, iOS, macOS, Windows and Linux,
never on TV (`platformSupported`; the tvOS build wires plugins by hand and has none). Android, iOS, macOS and
Windows schedule with `zonedSchedule` (UTC `TZDateTime`, `inexactAllowWhileIdle`: no exact-alarm permission),
so the notification shows while Plezilo is closed; Linux has no scheduling, so `tick()` calls `showNow` when
due. Permission is asked on the first reminder; refused (or failing) falls back to the in-app dialog
(`onDue`). The payload is a small JSON of the reminder; selecting it (also when it launched the app) calls
`onOpen` → `tuneIptvReminder`. Android: core library desugaring is on (the plugin needs it), receivers
`ScheduledNotificationReceiver` / `ScheduledNotificationBootReceiver` are in the manifest; Windows uses its
own AUMID/GUID; iOS sets the `UNUserNotificationCenter` delegate in `AppDelegate`.

## Formats and quirks the parsers accept

- M3U: BOM, CRLF, no `#EXTM3U`, blank lines, attributes glued to the duration (`-1tvg-id=`), unquoted or
  single-quoted values, commas inside quotes, commas in the title, `#EXTGRP`, `#EXTVLCOPT:http-user-agent /
  http-referrer / http-origin`, `#KODIPROP:inputstream.adaptive.stream_headers|manifest_headers`, and
  `url|User-Agent=…&Referer=…` (URL-encoded values; the suffix wins). Header `url-tvg`/`x-tvg-url`/`tvg-url`
  (comma-separated), `catchup`, `catchup-source`, `catchup-days`, `tvg-shift` (playlist-wide defaults).
- XMLTV: `YYYYMMDDhhmmss ±hhmm` (seconds/zone optional; no zone = UTC; `+02:00` accepted), CDATA, entities,
  `episode-num` `xmltv_ns` (zero-based) and `onscreen`, a programme without `stop` lasts an hour, gzip
  whatever the URL says, UTF-8 with malformed bytes replaced.
- Xtream: numbers as strings, `tv_archive` as `1`/`"1"`, rows as a list or an object keyed by index,
  `epg_listings` titles/descriptions in base64, series `episodes` as an object keyed by season or a list of
  lists, `backdrop_path` as list or string. `auth: 0` or HTTP 401/403 = refused login (`HealthStatus.authError`).
  An unreachable provider still reads as online when the device has data (channels and guide are local).
- Archive time in Xtream timeshift URLs is the server's local time: the offset is derived from
  `server_info.time_now` vs `timestamp_now` (rounded to 15 min).

## Unverified (needs a real provider or device)

- Catch-up URL shapes per provider (`flussonic` variants, `default` templates with unusual placeholders,
  whether a given Xtream server wants the path or `timeshift.php` route — the latter is a source setting).
- Xtream servers whose `xmltv.php` is huge or broken: the short guide (`get_short_epg`) only backs the
  banner and mini guide, not the grid.
- Providers that check `User-Agent`/`Referer` on every request (the code path is verified, see above; a
  provider rejecting ExoPlayer's other default headers is not).
- HLS recording of providers with encrypted segments (not supported: segments are copied as fetched).
- Android background recording on aggressive OEM battery savers (the foreground service should hold; not
  tried on a device), and iOS (a backgrounded app is suspended: recordings stop).
- System notifications on each platform (Windows toasts need the installed app's AUMID; Linux needs a
  notification daemon), including the Windows/macOS desktop CI builds of the plugin.
- Series-rule matching on real guides (exact title only; providers that put the episode in the title get one
  rule per episode).
- Memory on a real low-RAM TV box with a 100k+ row provider: the import holds about one batch at a time (tested
  with 200k synthetic movies, `iptv_large_source_test.dart`), but the first `shownChannels()` (Live TV, zapping)
  still maps every channel once.
- 100–300 MB guides on low-RAM TV boxes: designed for it (streaming, batches of 2000/5000 rows, a staging
  swap) but only tested with ~20 MB synthetic guides.

- Multiview on a real TV box: four simultaneous decoders (720p cap) may exceed what a low-end box (Fire TV
  Stick, older Amlogic) can decode; ExoPlayer then falls back to a software decoder or the box shows "This
  channel isn't playing". Providers that limit an account to one or two connections refuse the extra boxes.

## Declined, and why

- **Recordings that start while Plezilo is closed**: would need a scheduled background job per platform
  (Android alarms + a service started from them, which Android 12+ restricts; nothing comparable on iOS);
  recordings run while the app runs (Android: also in the background) and are marked missed otherwise.
- **System notifications on TV**: Android TV has no notification shade, and the tvOS build has no plugin;
  TV keeps the in-app dialog.
- **M3U series libraries**: entries in a Series group become movies (one per entry); grouping episodes
  into shows would need title parsing M3U does not support reliably.
- **Encrypted streams / DRM (`#KODIPROP` licence keys)**: recorded for diagnostics only, not used.
- **Server-side favourites or progress**: Xtream has none; both are per device.

## Testing

- Unit tests: `test/services/iptv/` (parsers with 60k-entry and 200k-programme synthetic inputs, catch-up
  templates, sync and client against the fake provider, connection/vault/removal, reminders, recording);
  `test/screens/video_player/live_channel_zapper_test.dart`; widgets: `test/screens/settings/add_iptv_screen_test.dart`,
  `iptv_source_settings_screen_test.dart`, `test/screens/livetv/live_tv_iptv_test.dart`,
  `test/widgets/video_controls/live_channel_osd_test.dart`.
- `test/services/iptv/fake_iptv_server.dart` is a fake provider: `player_api.php` (every action used),
  `xmltv.php`, `/playlist.m3u`, `/epg.xml(.gz)` and dummy TS streams. `start()` binds a real socket;
  `respond(uri)` answers in process (`fakeIptvHttpClient` in `iptv_test_helpers.dart`) for widget tests,
  where sockets are blocked. Widget tests turn `logos` off (image loading needs platform plugins there).
- By hand: `dart run scripts/iptv_fake_server.dart --port 8899 --channels 50`, then add
  `http://127.0.0.1:8899/playlist.m3u` (M3U) or server `http://127.0.0.1:8899`, user `demo`, password
  `secret` (Xtream). From an Android emulator the host is `10.0.2.2`. The dummy streams are not decodable
  video; they exercise the plumbing (recording, reconnects), not the picture.
- Widget-test pitfall: futures created outside the test's fake-async zone (in `setUp`) never complete inside
  `testWidgets`; `LiveChannelZapper` therefore creates its queue lazily. DB work in widget tests needs
  `tester.runAsync`.

## From the full review (2.99.0)
- Android with ExoPlayer on: a live `.ts` address goes straight to mpv (`isTransportStreamUrl`, `ExoPlayerPlugin.handleOpen`); every
  other live address is opened as HLS. Tuning waits at most 1 s for a provider's guide (`nowNext(wait:)`).
- Lists built lazily (group chips, channel rows, the mini guide) have no node to focus out of view: scroll first, focus next frame.
- A Live TV read that fails throws (Jellyfin `_fetchItemsArray`, Plex `_throwIfAllFailed`); the screen keeps that server's old rows.
- Log out runs `IptvSourceCleanup.remove` for every source (`logoutAllProfiles`).
