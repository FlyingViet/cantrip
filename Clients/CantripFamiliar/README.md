# Familiar (`CantripFamiliar`)

A personal companion for iPhone and iPhone Duo, paired with your Cantrip Mac. It has three parts:

- **Suggestions:** cards from Cantrip Home's Proactive Scout, in any area of your life or work.
  Nothing runs until you tap **Approve**. Then the work starts on the Mac and its outcome shows up
  on the card. **Edit** changes what Familiar will do before you approve (on Macs that support it;
  older Macs open the Companion with the prompt instead). **Later** snoozes the card, and **Dismiss**
  hides it so the Scout won't suggest that topic again for a while. **Never suggest this** mutes
  the topic. Sending messages, spending money, placing orders and booking still need Cantrip's own
  confirmation after you approve.
- **Dashboard:** tiles for Today, Bills, Follow-ups, Interviews and Trips, built from the records of
  your Home trackers, with This week and Coming up above and below them. This week also has the events in your Mac's
  calendar, on each day they cover (on iPhone it's on Home). A tracker that
  is missing or hasn't run says so instead of showing filler. Tap a tile for detail, or ask the
  Companion about it. Account numbers and confirmation codes stay off the screen.
- **Companion:** chat and full-duplex voice with Familiar, which has the same tools and context as
  Cantrip Home. Any card or tile can be handed to it.

On iPhone, Home lists the three parts and a back button (top-left) returns. On an unfolded iPhone
Duo, Suggestions and Dashboard sit on the left screen and the Companion stays on the right, split
at the fold. The time and battery fit in the camera-safe band.

Familiar's notifications (its own APNs topic) and its conversation stay
separate from Cantrip Agent. Private replies and private suggestions send redacted pushes.

## Building

Familiar shares pairing, networking, Keychain, card rendering and voice sources with
`../CantripIOS/Sources`:

```sh
cd Clients/CantripFamiliar
xcodegen generate
open CantripFamiliar.xcodeproj
```

`FamiliarSectionsUITests` drives the three parts against a paired Mac on loopback when the runner
sets `TEST_RUNNER_FAMILIAR_QA_URL` and `TEST_RUNNER_FAMILIAR_QA_TOKEN`; it skips otherwise.
`-FamiliarUITestSection suggestions|dashboard|companion` opens a part directly in DEBUG builds.

See [../../docs/spaces-and-familiar.md](../../docs/spaces-and-familiar.md) for the host APIs and
Proactive Scout configuration.
