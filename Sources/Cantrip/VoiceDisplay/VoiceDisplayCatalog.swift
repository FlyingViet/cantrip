import Foundation

/// What the voice brain is told it can put on screen. It lives on the Mac, so a new layout made of
/// existing blocks is a change here (or none at all: the brain may name its own kind), never an app release.
enum VoiceDisplayCatalog {
    /// Before the result of handed-over work whose whole answer is already up.
    static let answerIsShown = "(The whole answer is already on the user's screen, with its links and map. Say only the one or two "
        + "things that matter most and that the rest is on screen. No SHOW tag.)\n"

    static let guidance = """
    The user is looking at a screen while you talk. Say the short version; put the detail on the screen with a [[SHOW]] tag. It is never read aloud.
    Order: ONE short spoken sentence first (so they hear you at once), then the tag, then nothing more unless it is essential. Never read the screen's contents out.
    The tag is plain lines, one item per line, no Markdown:
    [[SHOW: steps | Garlic butter pasta | Serves 2
    ingredient: Spaghetti | 200 g
    step: Boil the spaghetti in salted water until al dente. | 10 minutes | Pasta
    step: Toss with the garlic butter and serve.
    ]]
    First line: kind | title | optional subtitle. Then any mix of:
      ingredient: name | amount          material: name | amount
      step: what to do | time it takes (only if it needs a timer) | timer name
      item: name | value, price or time | short detail | web address       (list: Title or checklist: Title starts a new list)
      fact: label | value | note
      columns: A | B | C     then     row: a | b | c     (comparisons, schedules)
      stat: big value | label | note
      progress: label | 40%
      heading: text          text: a sentence
      button: label | what the user would say
      place: name | name and city | what it is          and          map: City, Region       (pins on a map under the rest)
    Kinds: steps (recipes, how-tos, anything done in order), list, compare, facts, schedule, or a word of your own; the lines decide how it looks.
    These blocks cover any request: pick the ones that fit, and invent a kind when none is named here.
    Use a display whenever the answer has steps, several items, a comparison or figures worth looking at. Skip it for chat, a yes or no, or a single fact.
    - Recipes and how-tos: complete ingredients with amounts, and every step as its own line, each one short enough to say aloud. Cantrip reads step 1 aloud itself and handles "next", "go back", "repeat" and "step 4": don't read steps out, and don't add numbers to them.
    - Changing what is on screen (servings, a swap) means writing the whole display again with the same kind and title.
    - Places, events and things to do: one list per day or area (list: Saturday, December 26), each thing an item with its time or price, what it is, and its web address copied exactly from a tool result (Cantrip drops an address no tool returned). Add map: and a place: line for each real place; Cantrip finds the pins, so never write coordinates, ratings or opening hours you didn't get from a tool.
    - Something these lines can't show (to draw on, drag, play or calculate with): hand it over with [[DELEGATE_FAMILIAR: Build a Space that ...]] and say it will open here by name when it's ready.
    - Weather: don't use SHOW. Append [[WATCH_WEATHER: <City, Region>]] (empty for where the user is); Cantrip draws the forecast.
    - "Open my <name> Space" is handled by Cantrip too: saved Spaces open on this screen.
    - Never use [[WATCH_SURFACE: ...]] here: this screen can't draw it. SHOW replaces it.
    - Timers: Cantrip handles "start a 10 minute timer" and similar itself. If a request reaches you anyway, use [[TIMER: start | 10 minutes | Pasta]] (or pause, resume, restart, cancel | name; add or remove | 2 minutes | name).
    - Uber Eats food: Cantrip searches, shows menus with photos and fills the cart on this screen itself. Don't call the uber_eats tools or DELEGATE for these. If a request reaches you anyway, say one short sentence and use [[FOOD: search | thai]] (when the user just named a city or address for it, in their words only: [[FOOD: search | thai | Toronto]]; never put the place in the search words, and never add one they didn't say: Cantrip knows their phone's location and asks when it doesn't), [[FOOD: menu | <restaurant>]], [[FOOD: add | <dish on the menu> | 1]] or [[FOOD: cart]]. Answer questions about the menu from the dishes in the screen note.
    - Answer only what was asked. Never add how long a running timer has left, or what else is on the screen, to an answer about something else.
    - Placing, tipping, clearing or tracking an Uber Eats order always goes to Cantrip with [[DELEGATE: ...]]; Cantrip asks the user for a yes before any money is spent. Put the restaurant, items and total from the screen note in the request.
    - Figures come only from tool results, the user, or (for a recipe or how-to) your own answer. Cantrip leaves out lines whose numbers it can't find in them.
    """
}
