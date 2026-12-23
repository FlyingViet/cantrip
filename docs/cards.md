# Cards

Every card under a reply (weather, places, link previews, flights, builds, and cards from tools) uses
one format: a **card document** made of a few building blocks. Each client draws each block
once, so a new kind of card needs no client code. Paired clients read them from `cards` on a
reply snapshot (`GET /api/v1/sessions/{id}`); the reply's main card comes first, then link cards.

The older keys (`placeCard`, `weatherCard`, `linkPreviews`) are still sent for clients from
before cards, and replies saved before cards are converted when they're sent, so old history
still draws.

## When a reply gets a card

The model decides by ending its reply with a fenced block, and Cantrip shows a card only when it
can resolve or check the data, so a wrong block shows nothing:

| Source | How | Values come from |
|---|---|---|
| `places` block | Names real places | MapKit and OpenStreetMap |
| `weather` block | Names a place | Open-Meteo |
| Link previews | Public links in the reply (up to three) | The page's Open Graph data and the site's icon, cached on the Mac |
| Tool results Cantrip knows | Automatic, e.g. a Kiwi.com `search-flight` or Uber Eats `uber_eats_menu` / `uber_eats_search` result | The tool's result (Uber Eats menus prioritize dishes recommended in the reply and cache their photos on the Mac) |
| `"cantrip/card"` in a tool's JSON result | Any tool (or MCP server) can return a ready card | The tool |
| `card` block | The model writes labels and copies values from a tool it cites | Checked against that tool's output |
| Build cards | Automatic when an agent runs a build, test run, upload or data transfer (see [Build cards](#build-cards)) | The command itself and this Mac's earlier runs of it |

A reply has at most one **main card**: a places card, else a weather card, else a checked
`card` block, else a tool card. Other `card` blocks, and any `card` block whose values can't be
checked, stay in the reply as formatted text (headings, lists and tables) instead of being dropped. Link cards for links the
main card already covers are dropped: a place's website or a link named for a place, weather
sites under a forecast, and pages on the same site as one of the card's actions.

Cards are for answers whose core is real structured data that's easier to see than read
(places, forecasts, flights, packages, prices), never for prose.

Build cards aren't a reply's main card: they report work the reply did, so they come first,
before its main card and link cards. A reply has one build card however many builds it runs
(see [One card per reply](#one-card-per-reply)).

### The `card` block

```card
{"title": "Package 1Z999", "cite": {"tool": "track_package"},
 "blocks": [{"type": "keyValue", "rows": [{"key": "Status", "value": "In transit"}]}]}
```

`title` and `subtitle` become a header. Models may use `header`, `stat`, `keyValue`, `list`,
`strip`, `chart`, `badges` and `notice` blocks (no maps or images). Every number, time and link
in the card must appear in the cited tool's output; words are labels and pass. A card that
cites no tool is checked against everything the turn's tools returned and what the user wrote.

### Build cards

When an agent in a tab runs a build, test run or upload, a card shows it live under the reply:
how long it has been running, then its result and total time. Cantrip recognizes the command a
shell step runs (not words in its arguments): `xcodebuild` (not `-list` and other queries),
`swift build`/`swift test`, `make` (not `clean`, `help` or dry runs), Gradle, npm/pnpm/yarn/bun
scripts named for building or packaging (`build`, `package:win`, `dist`…), `expo export`/`run:*`/
`prebuild`, `eas build`/`submit`, fastlane lanes, App Store uploads (`altool --upload-app`,
iTMSTransporter), `notarytool submit`, Cargo, Go, .NET, Flutter, CMake/Ninja, Docker and Bazel
builds, and scripts named `build`, `release` or `archive`. Wrappers such as `cd … &&`, `xcrun`,
`bundle exec`, `npx`, `timeout`, `script -q`, `perl -e '… exec @ARGV'` and `cantrip env run … --`
are looked through, and so are interpreters: `python -u build-x.py`, `node scripts/build.js` and
`python -m tool` count as the script or module they run. It works in subagents too, so a
`watch-*` agent that reads a build's shell finishes its card.

Every number is real:

- **Elapsed time** counts from when the step started; clients tick it themselves once a
  second, redrawing only the card's progress block. A build that waits for a build slot
  ([Heavy builds take turns](updating-and-troubleshooting.md#heavy-builds-take-turns)) shows
  **Waiting for a build slot** with what's running instead, and its time starts with the slot.
- **Estimate**: the median of the last five successful runs of the same command in the same
  folder (simulator IDs, temporary folders and long numbers don't make it a different command),
  kept in `~/.cache/Cantrip/build-history.json` on the Mac. The first run has none: the bar is
  indeterminate and the card says so. Past the estimate the bar is indeterminate again and the
  card says it's taking longer than usual.
- **Steps**: a `[12/345]` counter the tool prints (SwiftPM, Ninja, CMake) moves the bar where
  the backend streams command output (Copilot and Codex).
- **Result**: the tool's own failure line first (`** BUILD FAILED **`, Gradle's `BUILD FAILED`,
  `make: ***`), since a piped `| tail` exits 0; then the exit code; then a success line; then the
  step's state. A command that moved to a background shell (Copilot's `async` mode or a sync wait
  that timed out, Claude Code's `run_in_background`) keeps running until the backend reports the
  shell finished, or a `read_bash` result does. Stopping the run marks it Stopped; one that
  ended without a result Cantrip could read (or was cut off when Cantrip quit) says Ended and
  shows no duration.
- Successful and failed runs are timed for next time; stopped and unknown ones aren't. A
  command refused before it started (the agent policy, a hook or the user) gets no card.

A build card is a header (the command, such as `xcodebuild test · Hermes`, and its folder) and
a `progress` block. Only Cantrip makes `progress` blocks: tool and model cards can't use them.

#### One card per reply

A reply that runs several builds, tests, uploads or transfers keeps one card (its `id` is the
first build's, so clients update it in place) instead of a card per command:

- The newest build still running leads, with its header and `progress` block; once none is
  running, the newest build leads with its result.
- Up to three other builds running at the same time follow with their own `progress` block,
  labeled with their command.
- Finished builds are a `list` titled **Earlier steps**, in the order they ran: the command, its
  folder when it isn't the leading build's, the result as a note tinted by its tone
  (`Succeeded`, `Failed · Exit code 65`, `Stopped at 27.0 GB of 29.1 GB`), and how long it took.
  Only the latest five are listed; the title then says how many there were
  (`Earlier steps · latest 5 of 8`).
- The list starts collapsed (`collapsed: true`) to its title and a summary in `subtitle`:
  `4 steps · 1 failed` (red), `3 steps · 1 stopped` (amber), `2 steps · all succeeded` (green);
  the step count is left out when the title already has it. Choosing the title shows the rows,
  and each client keeps that card's list open while it runs, as the card updates in place.

A reply with one build gets exactly the card above.

#### Transfer cards

Data transfers get the same card (`type` `"transfer"`), following the bytes they move: `rsync`
and `scp` (not dry runs; to a `host:` is Uploading, from one Downloading, else Copying),
`rclone copy`/`sync`/`move`, `aws s3 cp`/`sync`/`mv`, curl and wget downloads of big files
(archives, disk images, apps, media, models such as `.zip`, `.xip`, `.ipa`, `.dmg`, `.gguf`; or
resumed with `-C`/`-c`, or with curl's progress bar), aria2c, `hf`/`huggingface-cli download`,
`ollama pull`, device copies and installs (`devicectl device copy to`/`from` and `install app`,
ios-deploy, `pymobiledevice3 afc push`/`pull` and `apps install`, ideviceinstaller, `adb push`/
`pull`/`install`), and scripts named for moving data (`push-…`, `upload_…`, `download-…`,
`sync-…`, `transfer-…`, `copy-…`, `backup-…`), such as `python -u push-fefw-usb.py`. API calls,
pages and small files get no card.

- **Progress** comes from what the command prints, newest first: sizes of a total (`Transferred
  6102712320/29051813685 bytes`, tqdm's `555M/1.23G`, rclone's `555 MiB / 1.2 GiB`, `1.2 GB of
  4.7 GB`), curl's progress meter, or else a percentage (wget, rsync, adb). Sizes win over a
  nearby percentage, which can be one file's. Cantrip reads it from streamed output (Copilot,
  Codex), from a background shell's output when an agent reads it (`read_bash`, Claude Code's
  `BashOutput`), and from the result when the command ends. The card moves once per whole
  percent.
- **Rate and time left**: measured between Cantrip's first and newest readings (at least 5
  seconds apart), so a resumed transfer's earlier bytes don't count; the block's
  `expectedSeconds` is when it will finish at that rate, which clients count down like a build's
  estimate. A reading that goes back (another file, a restart) starts the measurement again.
  Until a transfer prints progress its card is a build card's: elapsed time, and the usual time
  from earlier runs. The line under the bar reads `27.0 GB of 29.1 GB · 34.5 MB/s` (or `45%`).
- **Where the data goes**: a copy's title names what it moves and where, `rsync · Game → studio`
  (a host, `this Mac` for a download, or the destination folder for a local copy). The header's
  `lines` (instead of the folder the command ran in) are `From this Mac: ~/Coding/Game/` and
  `To studio: /Users/me/Builds/Game/source/`, then what else it does (`Skips .git · Deletes files
  the source doesn't have`). Downloads come from the URL's host and path (never its query, which
  can hold a token), installs and device copies go to `the device` (`the Android device` for adb),
  model pulls from `Hugging Face` or `ollama.com`. Scripts get no route. Several commands in one
  call are titled `make build then make test`, since → means a transfer's direction.
- **Before any progress**: the line under the bar says the bar is only the earlier runs' time:
  `No progress from rsync · usually 17s (4 earlier runs)` when the command won't print any (rsync
  without `--progress`, `-P` or `--info=progress2`; `curl -s`, `wget -q`, `scp -q`, rclone without
  `-P` or `-v`, `aws s3 --quiet`), else `No progress printed yet · …`.
- **Result**: as for builds; a failed or stopped transfer says where it got to (`Exit code 1 at
  27.0 GB of 29.1 GB`), and a finished one its size and average rate.

The header's icon follows the direction: an up arrow for uploads, transfers to a device and
installs, a down arrow for downloads, two arrows for copies and syncs.

### Tool cards and MCP Apps

A tool can put a card document under the key `"cantrip/card"` at the top level of its JSON
result. Cantrip shows it as the tool's card (images and unknown blocks are dropped). This is
separate from, and works next to, [MCP Apps](https://github.com/modelcontextprotocol/ext-apps)
HTML views (`ui://` resources), which Cantrip already shows for Copilot.

## Document

```json
{"version": 1, "id": "…", "type": "weather", "style": "panel",
 "accessibilityLabel": "Weather for Seattle, WA",
 "action": {"kind": "open", "label": "Open", "url": "https://…"},
 "source": {"kind": "resolver", "name": "Open-Meteo", "attribution": "Weather data by Open-Meteo.com",
            "url": "https://open-meteo.com/", "updatedAt": "2026-11-01T22:15:00Z"},
 "fallbackText": "…",
 "blocks": [ … ]}
```

- `type` names the card for logs and tests; clients never branch on it.
- `style`: `panel` (default) or `link` (a compact card; the whole card opens `action.url`).
- `source.kind`: `resolver`, `tool`, `preview`, `records`, `build` or `view`. A panel card with `attribution` or
  `updatedAt` ends with a footer: "Updated 3:39 PM" and the attribution, linked to `url`.
- `fallbackText`: the card as plain text, for a client that can't draw it.
- Actions open their `url` only when it's `https`, `http` or `tel`.

## Blocks

| Block | Fields | Drawn as |
|---|---|---|
| `header` | `title`, `subtitle`, `subtitleSymbol`, `subtitleImageID`, `symbol`, `tone`, `lines`, `stat` | Title (15 pt semibold), subtitle with its icon, then `lines` (first 13 pt, others 12 pt muted); a leading icon for `symbol`, tinted by `tone` (accent when there's none); `stat` on the trailing side (icon and 40 pt light value). Link cards draw `subtitleImageID`, the site's icon from `GET /api/v1/link-previews/image?id=`, at 14–16 pt before the domain |
| `stat` | `value`, `label`, `symbol`, `detail`, `accessibilityLabel` | A big value (34 pt light) with its icon, label above and detail below |
| `keyValue` | `rows: [{key, value, symbol}]` | Rows: muted key on the leading side, value on the trailing side |
| `strip` | `items: [{label, symbol, value, note, accessibilityLabel}]` | A horizontally scrolling strip of 52 pt columns: label, icon, note (blue), value |
| `chart` | `kind` (`range`, `bar`, `line` or `pie`), `title`, `min`, `max`, `items: [{label, symbol, note, tone, low, high, lowText, highText, accessibilityLabel}]` | `range`/`bar`: rows with a bar from `low` to `high` on the `min`…`max` scale (blue to yellow), `lowText` and `highText` beside it. `line`: one accent line through the `high` values in order (dots at each point) on the `min`…`max` scale, the first, middle and last labels under it, every point an accessibility element. `pie`: a donut of the `high` values (an item's `tone`, else `#4C9DFF`, `#34C759`, `#FFCC00`, `#AF52DE`, `#5AC8FA`, `#FF9F0A`, `#FF6482`, `#8E8E93` in order) with a legend of label, `highText` and share. Line and pie items carry `low` too, so clients that only know bars draw them as bars. A `title` sits above the chart (13 pt semibold) |
| `list` | `title`, `mapLinked`, `collapsed`, `subtitle`, `tone`, `items: [{id, title, subtitle, detail, symbol, glyph, imageID, badges, note, tone, trailing, pinID, actions}]` | Rows: optional leading rounded thumbnail (`imageID` from the Mac's preview cache), title, subtitle, badges, detail, note (tinted by `tone`), `trailing` on the trailing side, action buttons. With `collapsed: true` (and a `title`), only the title shows, as a button with a chevron and the list's `subtitle` on the trailing side tinted by its `tone`; choosing it shows the rows (VoiceOver and screen readers hear it as expanded or collapsed) |
| `map` | `latitude`, `longitude`, `latitudeDelta`, `longitudeDelta`, `pins: [{id, title, latitude, longitude, glyph, symbol}]`, `attribution` | An interactive map with labeled pins, zoom buttons and the attribution |
| `image` | `imageID`, `aspectRatio` | A hero image from `GET /api/v1/link-previews/image?id=`; only images the Mac cached |
| `badges` | `badges: [{text, tone, symbol}]` | A wrapping row of pills |
| `notice` | `symbol`, `title`, `text`, `tone` | A status message, such as "Forecast unavailable" and why |
| `section` | `title`, `subtitle`, `symbol` | A grouped-list heading that starts a group: 13 pt semibold title at 72% white with its icon, subtitle 12 pt at 60%, 18 pt above |
| `tabs` | `tabs: [{title, symbol, count}]` | A segmented control; the next `count` blocks belong to each tab in turn (counts past the end stop there), and only the selected tab's blocks show, the first at first. Clients without it draw every block in order |
| `table` | `title`, `columns: [{title, align}]`, `tableRows: [{id, cells: [{text, tone, symbol}], accessibilityLabel}]` | A header row (12 pt semibold, 60% white), then rows of 13 pt cells with hairlines between them; `align` is `leading`, `trailing` or `center`; a cell's text is tinted by its `tone`. Up to 6 columns and 50 rows; it scrolls sideways when it doesn't fit, and screen readers read each row's `accessibilityLabel` (the web and Windows draw a real table with column headers) |
| `actions` | `buttons: [{id, kind, label, symbol, style, confirmTitle, confirmMessage}]` | Views only (see [Views](views.md)): a wrapping row of bordered buttons, `style` `prominent` filled with the accent. Choosing one asks first (`confirmTitle`, `confirmMessage`, the label to go ahead, Cancel), then posts the view's action. Never drawn under a reply, and dropped from tool and model cards |
| `progress` | `status` (`running`, `succeeded`, `failed`, `stopped`, `ended`), `label`, `tone`, `startedAt`, `finishedAt` (ISO 8601), `expectedSeconds`, `fraction`, `detail` | The label (accent while running, else `tone`) with the elapsed time on the trailing side (`1:23`, `1:02:09`), a 5 pt bar, then `detail` and the time left. Running: the client counts from `startedAt` once a second; the bar fills to `fraction`, else to elapsed ÷ `expectedSeconds`, else (and past the estimate) a segment 35% of the bar's width sweeps one way, in from past the left end and out past the right, every 1.6 s with ease-in-out, timed from the clock (a still, dim bar under Reduce Motion); "About 1:20 left" from `expectedSeconds`, "Longer than usual" past it. Finished: the time from `startedAt` to `finishedAt` and a full bar; `ended` has neither |

A `list` with `mapLinked: true` right after a `map` is that map's legend: its items' `pinID`s
are the map's pins. Where the card is at least 600 pt wide the list floats over the map,
otherwise it sits under it; choosing a row focuses its pin.

Badge and note tones: `positive` green, `negative` red, `warning` amber, `accent` blue,
`neutral` muted. Symbols are SF Symbol names; the web and Windows clients map the ones Cantrip
uses to Lucide icons and otherwise draw `glyph` (an emoji) when there is one.

Tool cards may use `table`, `section` and `tabs` too (their values are checked like any other).

Every row and strip item has an `accessibilityLabel` (VoiceOver and screen readers read it
instead of the separate fields), and the card's own label names it. Clients skip block types
they don't know; a card with nothing they can draw shows its `fallbackText`.

Panel cards share the map card's geometry: up to 680 pt wide (760 px on the web), 16 pt corners,
a 1 pt border at 14% opacity, always dark, with white text at AA contrast.

## Cards on Cantrip Home

Scheduled-task and incident runs keep their cards with their results
(`cards` on Background runs and on a task's runs), and workspaces show cards
built from their records (`workspaceCards` in the tasks snapshot, and a
record's weather and map cards from `GET /api/v1/home/tasks/<task>/records/<record>/cards`).
`source.kind` is `records` for a card built from a workspace's records. Clients
draw them with the same block views; see [Cantrip Home](cantrip-home.md#background-runs).

[Views](views.md) are whole screens Home makes on request (dashboards, status boards, comparison
tables). Cantrip builds each one into a card document from its bindings (`source.kind` `view`, up
to 48 blocks), and clients draw it with the same block views, plus the view's `actions` buttons on
its own screen. The reply that saves a view shows its preview (no buttons, at most 12 blocks).

## Clients

Each client has one view per block and nothing per card type:

| Client | Renderer | Notes |
|---|---|---|
| Mac launcher | `Sources/Cantrip/CardViews.swift` | MapKit map; link cards reuse the link preview card |
| Browser Remote | `appendCards` in `RemoteControlServer.swift` | OpenStreetMap tiles through the Mac; Lucide icons |
| Cantrip Agent (iPhone, Duo) and Cantrip Gateway for Mac | `CantripCards.swift` in the iOS app | Older Macs' `weatherCard`, `placeCard` and `linkPreviews` are drawn as the same blocks |
| Cantrip Gateway for Windows | `windows/src/gateway/ui/transcript/Cards.tsx` in the Gateway repo | `tel:` actions show the number as text |
| Cantrip for Windows | `windows/src/renderer/cards.ts` | Replies: weather only, built in its main process. Its read-only Cantrip Home window draws the paired Mac's cards (run results, the background log, workspaces, records, views), build cards' `progress` blocks included; on a view it offers only Refresh and open-link buttons. `map` and `image` blocks are skipped |

Actions open only `https`, `http` and `tel` URLs (public hosts only), on every client.
