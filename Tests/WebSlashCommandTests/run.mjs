// Browser Remote slash-command suggestions: runs the web client's own matching, choosing and
// caching functions, read from the webAppTemplate Swift string literal.
import { readdirSync, readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import vm from "node:vm";

const root = fileURLToPath(new URL("../..", import.meta.url));
const swift = readFileSync(`${root}Sources/Cantrip/RemoteControl/RemoteWebApp.swift`, "utf8");
const connectorsSwift = readFileSync(`${root}Sources/Cantrip/RemoteControl/RemoteWebApp+Connectors.swift`, "utf8");
let failures = 0, passes = 0;
function expect(condition, message) {
    if (condition) passes++;
    else { failures++; console.log(`FAIL: ${message}`); }
}
function same(actual, expected, message) {
    const a = JSON.stringify(actual), e = JSON.stringify(expected);
    expect(a === e, `${message}\n  expected ${e}\n  actual   ${a}`);
}

// The page source is a Swift multi-line literal: undo its escapes so the code runs as browsers see it.
function swiftUnescape(text) {
    return text.replace(/\\(u\{[0-9a-fA-F]+\}|\n|.)/g, (match, escape) => {
        if (escape.startsWith("u{")) return String.fromCodePoint(parseInt(escape.slice(2, -1), 16));
        const simple = { "\\": "\\", '"': '"', "'": "'", n: "\n", t: "\t", r: "\r", 0: "\0", "\n": "" }[escape];
        if (simple === undefined) throw new Error(`Unsupported Swift escape ${match} (interpolation in the web template?)`);
        return simple;
    });
}
function extractSwiftMultilineLiteral(source, declaration) {
    const rawMarker = `${declaration} = #"""`;
    const rawIdx = source.indexOf(rawMarker);
    if (rawIdx >= 0) {
        const bodyStart = rawIdx + rawMarker.length;
        const bodyEnd = source.indexOf('\n    """#', bodyStart);
        if (bodyEnd < 0) throw new Error(`Unterminated raw multiline literal for ${declaration}`);
        return source.slice(bodyStart, bodyEnd).replace(/\\/g, "\\\\");
    }
    const marker = `${declaration} = """`;
    const idx = source.indexOf(marker);
    if (idx < 0) throw new Error(`Missing ${marker}`);
    const bodyStart = idx + marker.length;
    const bodyEnd = source.indexOf('\n    """', bodyStart);
    if (bodyEnd < 0) throw new Error(`Unterminated multiline literal for ${declaration}`);
    return source.slice(bodyStart, bodyEnd);
}
// Every script and style the template pulls in, found by name, so a new one needs no entry here.
const webAppSources = readdirSync(`${root}Sources/Cantrip/RemoteControl`).filter(name => /^RemoteWebApp.*\.swift$/.test(name))
    .map(name => readFileSync(`${root}Sources/Cantrip/RemoteControl/${name}`, "utf8"));
function webAppPart(name) {
    const declaration = `static let ${name}`;
    const source = webAppSources.find(text => text.includes(`${declaration} = #"""`) || text.includes(`${declaration} = """`));
    if (!source) throw new Error(`The web template uses ${name}, which no RemoteWebApp file defines`);
    return extractSwiftMultilineLiteral(source, declaration);
}
function expandTemplateInterpolations(text) {
    return text.replace(/\\\(RemoteControlServer\.(webApp\w+)\)/g, (_, name) => webAppPart(name));
}
function templateSlice(startMarker, endMarker) {
    const template = expandTemplateInterpolations(swift.slice(swift.indexOf('static let webAppTemplate = """')));
    const start = template.indexOf(startMarker);
    const end = template.indexOf(endMarker, start + 1);
    if (start < 0 || end < 0) throw new Error(`Missing ${startMarker} .. ${endMarker} in webAppTemplate`);
    return swiftUnescape(template.slice(start, end));
}

// The whole page script must parse: one bad escape (a "\n" that Swift turns into a real newline)
// stops every function in the browser Remote from being defined.
{
    const template = swift.slice(swift.indexOf('static let webAppTemplate = """') + 'static let webAppTemplate = """'.length);
    const html = swiftUnescape(expandTemplateInterpolations(template.slice(0, template.indexOf('\n    """')))
        .replace("__CONNECTOR_SCRIPT__", () => extractSwiftMultilineLiteral(connectorsSwift, "static let connectorWebScript")));
    const scripts = [...html.matchAll(/<script[^>]*>([\s\S]*?)<\/script>/g)].map(match => match[1]);
    expect(scripts.length > 0, "the page has a script");
    for (const script of scripts) {
        try { new vm.Script(script); passes++; }
        catch (error) { failures++; console.log(`FAIL: the page script doesn't parse: ${error.message}`); }
    }
}

// SSE resync: a host `resync` holds live text while one batched snapshot loads, then applies it
// in order; a snapshot that never lands stops holding after 15 s so the reply never freezes.
{
    const ctx = vm.createContext({ Date, historyCache: new Map(), forceFullResync: new Set(), sseResyncBuffers: new Map(),
        marked: [], refreshes: 0, applied: [] });
    vm.runInContext("function markUnreconciledSSE(s,m){if(m)marked.push(m)} function refresh(){refreshes++} function applyWebSSEEvent(s,e,p){applied.push(p.delta)}", ctx);
    vm.runInContext(templateSlice("    function beginWebResync(", "    // The host sends Swift Character offsets"), ctx);
    ctx.historyCache.set("t", { messages: [{ id: "u", role: "user" }, { id: "a", role: "assistant" }] });
    vm.runInContext('beginWebResync("t","live")', ctx);
    same([...ctx.marked], ["live", "a"], "resync marks the streaming reply and the cached tail for reconcile");
    same(ctx.refreshes, 1, "resync fetches one snapshot");
    same(vm.runInContext('holdForWebResync("t",{delta:"x"})&&holdForWebResync("t",{delta:"y"})', ctx), true, "live text is held while the snapshot loads");
    same([...ctx.applied], [], "held text is not applied over the stale transcript");
    vm.runInContext('flushWebResync("t")', ctx);
    same([...ctx.applied], ["x", "y"], "held text applies in order after the snapshot");
    same(vm.runInContext('holdForWebResync("t",{delta:"z"})', ctx), false, "after the flush, live text applies directly");
    vm.runInContext('beginWebResync("new",null)', ctx);
    same(ctx.forceFullResync.has("new"), true, "an uncached tab gets a full snapshot");
    vm.runInContext('sseResyncBuffers.get("new").at=Date.now()-16000', ctx);
    same(vm.runInContext('holdForWebResync("new",{delta:"late"})', ctx), false, "a snapshot that never lands stops holding text");
}

// Settings' Backends in the browser: a sign-in that takes a pasted code.
{
    const make = tag => ({ tag, children: [], dataset: {}, attributes: {}, value: "", textContent: "",
        setAttribute(name, value) { this.attributes[name] = value; },
        append(...nodes) { this.children.push(...nodes); }, replaceChildren(...nodes) { this.children = nodes; },
        focus() { ctx.document.activeElement = this; },
        get childElementCount() { return this.children.length; },
        all() { return this.children.flatMap(c => typeof c === "string" ? [] : [c, ...c.all()]); },
        querySelectorAll() { return this.all().filter(n => n.tag === "input" && n.dataset.backend); } });
    const list = make("div"), sent = [];
    const ctx = vm.createContext({ document: { activeElement: null, createElement: make }, queueMicrotask: f => f(), navigator: {},
        $: () => list, el: (tag, name, text) => Object.assign(make(tag), { className: name, textContent: text ?? "" }), backendsAction: body => sent.push(body) });
    vm.runInContext('let backendsState=null,backendsShown="";' + templateSlice("    const backendStates=", "    let skillsState="), ctx);
    const url = "https://claude.example/authorize?client_id=stub&state=one";
    const show = (signIn, more = {}) => { ctx.next = { backends: [{ id: "claude", name: "Claude Code", state: "signedOut", signedIn: false, summary: "", ...more, signIn: { mode: "pasteCode", hint: "", ...signIn } }] };
        vm.runInContext("backendsState=next;renderBackends()", ctx); };
    const named = label => list.all().find(n => n.attributes["aria-label"] === label);
    show({});
    named("Sign in to Claude Code").onclick();
    same(sent.pop(), { action: "signIn", id: "claude", method: "code" }, "Sign in asks for a link and a pasted code");
    show({ mode: "terminal" });
    named("Sign in to Claude Code").onclick();
    same(sent.pop(), { action: "signIn", id: "claude" }, "an older Mac is asked as before");
    show({ codeEntry: "starting" });
    expect(!named("Claude Code sign-in code") && named("Cancel the Claude Code sign-in"), "no field before the link, but Cancel");
    show({ codeEntry: "waiting", url });
    same(named("Open link, Claude Code sign-in").href, url, "the link");
    let field = named("Claude Code sign-in code");
    field.value = "half-pasted"; field.focus();
    show({ codeEntry: "waiting", url });
    expect(named("Claude Code sign-in code") === field, "a poll that changed nothing leaves the field alone");
    show({ codeEntry: "waiting", url }, { checking: true });
    field = named("Claude Code sign-in code");
    same([field.value, ctx.document.activeElement === field], ["half-pasted", true], "one that did keeps the code and the focus");
    list.all().find(n => n.tag === "form").onsubmit({ preventDefault() {} });
    same([sent.pop(), field.value], [{ action: "submitSignInCode", id: "claude", code: "half-pasted" }, ""], "Submit sends the code and empties the field");
    show({ codeEntry: "checking", url });
    expect(!named("Claude Code sign-in code"), "no field while it's checked");
    show({ message: "Sign-in cancelled.", offersTerminal: true });
    named("Use Terminal on Mac, Claude Code sign-in").onclick();
    same(sent.pop(), { action: "signIn", id: "claude", method: "terminal" }, "Terminal is the other way");
}

const pure = vm.createContext({});
vm.runInContext(templateSlice("    function slashToken(", "    const slashCache="), pure);
const { slashToken, matchCommands, chooseCommand, commandTitle, slashCommandsStale } = pure;

// Generic fixture from the slash-command contract.
const fixture = {
    backend: "Copilot", workdir: "/tmp/project", revision: "r1", status: null, commands: [
        { name: "plan", description: "Create an implementation plan before coding", kind: "builtin", source: "Copilot", inputHint: "prompt", requiresInput: false, aliases: [], insert: "/plan ", availability: "runs", note: null, action: null },
        { name: "usage", description: "Display session usage metrics and statistics", kind: "builtin", source: "Copilot", inputHint: null, requiresInput: false, aliases: [], insert: "/usage ", availability: "runs", note: null, action: null },
        { name: "model", description: "Select the AI model for this session", kind: "builtin", source: "Copilot", inputHint: "model", requiresInput: false, aliases: [], insert: "/model ", availability: "cantrip", note: "Opens this tab's model settings.", action: "modelSettings" },
        { name: "allow-all", description: "Enable all permissions", kind: "builtin", source: "Copilot", inputHint: "[on|off|show]", requiresInput: false, aliases: ["yolo"], insert: "/allow-all ", availability: "unavailable", note: "Cantrip's approval settings decide what Copilot may do in this tab.", action: null },
        { name: "fixture-skill", description: "Fixture project skill for tests", kind: "skill", source: "Project", inputHint: "instructions for the skill", requiresInput: false, aliases: [], insert: "/fixture-skill ", availability: "runs", note: null, action: null },
        { name: "review-helper", description: "Review the current diff", kind: "custom", source: "Personal", inputHint: null, requiresInput: false, aliases: [], insert: "/review-helper ", availability: "runs", note: null, action: null },
    ],
};
const byName = Object.fromEntries(fixture.commands.map(command => [command.name, command]));
function suggest(text) {
    const query = slashToken(text);
    if (query === null) return null;
    const { rows, highlighted } = matchCommands(fixture.commands, query);
    return { rows: rows.map(row => [row.command.name, row.score]), highlighted };
}

// When the list shows.
same(slashToken("/"), "", "a lone slash opens the full list");
same(slashToken("/PL"), "pl", "the token is lowercased");
same(slashToken("/tmp/x"), null, "path text never suggests");
same(slashToken("/Users/someone/project"), null, "absolute paths never suggest");
same(slashToken("/plan x"), null, "a space closes the list while the argument is typed");
same(slashToken("/plan "), null, "a trailing space closes the list");
same(slashToken(" /plan"), null, "leading whitespace never suggests");
same(slashToken("/plan\nmore"), null, "multiline text never suggests");
same(slashToken("/plan\t"), null, "tabs count as whitespace");
same(slashToken("plan"), null, "text without a leading slash never suggests");
same(slashToken(""), null, "an empty composer never suggests");

// Expected filter results with the fixture.
same(suggest("/"), { rows: [["plan", 1], ["usage", 1], ["model", 1], ["fixture-skill", 1], ["review-helper", 1], ["allow-all", 1]], highlighted: -1 },
    "/ lists every command in host order, unavailable last, nothing highlighted");
same(suggest("/u"), { rows: [["usage", 1], ["fixture-skill", 3]], highlighted: 0 }, "/u highlights usage; fixture-skill contains u");
same(suggest("/pl"), { rows: [["plan", 1]], highlighted: 0 }, "/pl highlights plan only");
same(suggest("/re"), { rows: [["review-helper", 1], ["fixture-skill", 3]], highlighted: 0 }, "/re highlights review-helper; fixture contains re");
same(suggest("/yo"), { rows: [["allow-all", 2]], highlighted: -1 }, "/yo matches the alias but never highlights an unavailable row");
same(suggest("/tmp/x"), null, "/tmp/x shows no list");
same(suggest("/plan x"), null, "/plan x shows no list");
same(suggest(" /plan"), null, " /plan shows no list");

// Score rules.
same(suggest("/usage"), { rows: [["usage", 0]], highlighted: 0 }, "an exact name scores 0");
same(suggest("/USAGE"), { rows: [["usage", 0]], highlighted: 0 }, "matching ignores case");
same(suggest("/se"), { rows: [["usage", 4], ["model", 4]], highlighted: -1 }, "description words match from two characters, unhighlighted");
same(suggest("/c"), { rows: [], highlighted: -1 }, "a one-character token never matches descriptions");
same(suggest("/fixtureskill"), { rows: [["fixture-skill", 3]], highlighted: -1 }, "separators are ignored when matching inside names");
same(suggest("/allow_all"), { rows: [["allow-all", 3]], highlighted: -1 }, "separator-insensitive matches stay unhighlighted when unavailable");
same(suggest("/zzz"), { rows: [], highlighted: -1 }, "no match closes the list");
const many = Array.from({ length: 60 }, (_, index) => ({ name: `cmd${index}`, description: "", insert: `/cmd${index} `, availability: "runs" }));
same(matchCommands(many, "").rows.length, 50, "at most 50 rows are shown");
same(matchCommands(many, "cmd5").rows.map(row => row.command.name), ["cmd5", "cmd50", "cmd51", "cmd52", "cmd53", "cmd54", "cmd55", "cmd56", "cmd57", "cmd58", "cmd59"],
    "equal scores keep the host order after the exact match");
const shadowed = [{ name: "beta", description: "", availability: "unavailable" }, { name: "betamax", description: "", availability: "runs" }];
same(matchCommands(shadowed, "beta").rows.map(row => row.command.name), ["betamax", "beta"], "unavailable rows sort after available ones regardless of score");
same(matchCommands(shadowed, "beta").highlighted, 0, "the available prefix match is highlighted ahead of an exact unavailable match");

// Choosing a row.
same(chooseCommand(byName["usage"], "return", true), { kind: "send", text: "/usage ", send: "/usage" }, "Return sends an argument-free command, trimmed");
same(chooseCommand(byName["usage"], "tab", true), { kind: "insert", text: "/usage " }, "Tab inserts without sending");
same(chooseCommand(byName["review-helper"], "return", false), { kind: "send", text: "/review-helper ", send: "/review-helper" }, "a custom command without input runs on Return");
same(chooseCommand(byName["plan"], "return", true), { kind: "insert", text: "/plan " }, "an input hint keeps focus for the argument");
same(chooseCommand(byName["fixture-skill"], "return", true), { kind: "insert", text: "/fixture-skill " }, "skills with hints insert");
same(chooseCommand({ ...byName["usage"], requiresInput: true }, "return", true), { kind: "insert", text: "/usage " }, "requiresInput inserts even without a hint");
same(chooseCommand({ ...byName["usage"], inputHint: "  " }, "return", true), { kind: "send", text: "/usage ", send: "/usage" }, "a blank hint counts as no hint");
same(chooseCommand(byName["allow-all"], "return", true), { kind: "none" }, "unavailable rows are not choosable with Return");
same(chooseCommand(byName["allow-all"], "tab", true), { kind: "none" }, "unavailable rows are not choosable with Tab");
same(chooseCommand(byName["model"], "return", true), { kind: "modelSettings", text: "" }, "modelSettings clears the token and opens settings");
same(chooseCommand(byName["model"], "tab", true), { kind: "modelSettings", text: "" }, "Tab also opens model settings");
same(chooseCommand(byName["model"], "return", false), { kind: "insert", text: "/model " }, "without model settings the row just inserts");
same(chooseCommand({ ...byName["plan"], action: "somethingNew" }, "return", true), { kind: "insert", text: "/plan " }, "unknown actions just insert");
const codex = { name: "imagegen", description: "Generate images", kind: "skill", source: "System", inputHint: null, requiresInput: false, aliases: [], insert: "$imagegen ", availability: "runs", note: null, action: null };
same(chooseCommand(codex, "tab", false), { kind: "insert", text: "$imagegen " }, "Codex skills insert their $mention exactly");
same(chooseCommand(codex, "return", false), { kind: "send", text: "$imagegen ", send: "$imagegen" }, "Codex skills send the host's insert text, never a built one");
same(chooseCommand({ ...codex, inputHint: "prompt" }, "return", false), { kind: "insert", text: "$imagegen " }, "Codex skills with a hint keep focus");
same(chooseCommand({ ...codex, insert: "" }, "return", false), { kind: "none" }, "a row without insert text is never built by the client");
same(slashToken("$imagegen "), null, "an inserted $skill closes the list");
same(matchCommands([codex], "image").rows.map(row => [row.command.name, row.score]), [["imagegen", 1]], "Codex skills match by name");

// Row titles show the first token of the insert text.
same(commandTitle(codex), "$imagegen", "a Codex skill row is titled with its $mention");
same(commandTitle(byName["plan"]), "/plan", "a slash command row is titled with its slash name");
same(commandTitle({ name: "fixture", insert: "/fixture-run now " }), "/fixture-run", "the title is the insert's first token, not the name");

// Cache freshness.
const session = { id: "a", workdir: "/tmp/project", modelSettingsRevision: 3 };
const entry = { data: { commands: [] }, at: 1_000, workdir: "/tmp/project", modelRevision: 3 };
expect(slashCommandsStale(undefined, session, 1_000), "a missing cache entry is fetched");
expect(slashCommandsStale({ ...entry, data: null }, session, 1_000), "a failed or pending first fetch is retried on the next slash entry");
expect(!slashCommandsStale(entry, session, 30_999), "a fresh entry is reused");
expect(slashCommandsStale(entry, session, 31_000), "entries older than 30 s are refetched");
expect(slashCommandsStale(entry, { ...session, workdir: "/tmp/other" }, 2_000), "a new workdir refetches");
expect(slashCommandsStale(entry, { ...session, modelSettingsRevision: 4 }, 2_000), "a backend or model change refetches");

// Fetching: one request per tab; responses are kept only for their tab, pairing and sequence.
const pending = [], synced = [];
const fetching = vm.createContext({
    sessionItems: [{ id: "a", supportsBackendCommands: true, workdir: "/w", modelSettingsRevision: 1 },
        { id: "b", supportsBackendCommands: true, workdir: "/w", modelSettingsRevision: 1 },
        { id: "old", workdir: "/w", modelSettingsRevision: 1 }],
    selected: "a", token: "t1",
    api: path => new Promise((resolve, reject) => pending.push({ path, resolve, reject })),
    syncSlashCommands: () => synced.push("sync"),
});
vm.runInContext(`${templateSlice("    function slashToken(", "    function slashOption(")}
    var cache = slashCache, load = id => loadSlashCommands(sessionItems.find(s => s.id === id));`, fetching);
const settle = () => new Promise(resolve => setImmediate(resolve));
fetching.load("old");
same(pending.length, 0, "older hosts without supportsBackendCommands are never asked");
fetching.load("a"); fetching.load("a");
same(pending.map(request => request.path), ["/api/v1/sessions/a/commands"], "one request per tab while it is pending");
pending.shift().resolve({ ...fixture });
await settle();
same(fetching.cache.get("a").data.commands.length, 6, "the response is cached for its tab");
same(synced.length, 1, "the open composer re-renders in place when commands arrive");
fetching.load("a");
same(pending.length, 0, "a fresh cache is reused");
vm.runInContext(`sessionItems[0].modelSettingsRevision = 2`, fetching);
fetching.load("a");
same(pending.length, 1, "a backend change refetches on the next slash entry");
vm.runInContext(`token = "t2"`, fetching);
fetching.load("a");
same(pending.length, 2, "a new pairing never reuses another pairing's cache");
pending[0].resolve({ ...fixture, revision: "stale" });
await settle();
same(fetching.cache.get("a").data, null, "a response for an earlier pairing is dropped");
pending.splice(0, 2)[1].reject(new Error("Offline"));
await settle();
same(fetching.cache.get("a").pending, 0, "a failure releases the tab for the next slash entry");
same(fetching.cache.get("a").data, null, "a failure shows nothing");
vm.runInContext(`selected = "b"`, fetching);
fetching.load("b");
pending.shift().resolve({ ...fixture, commands: [fixture.commands[0], { description: "missing name" }] });
await settle();
same(fetching.cache.get("b").data.commands.map(command => command.name), ["plan"], "rows without a name are ignored");
fetching.load("a");
same(pending.length, 1, "each tab has its own cache entry");
pending.shift().resolve({ error: "nope" });
await settle();
same(fetching.cache.get("a").data, null, "an invalid response is treated as a failure");

// @-mentions: the same rules as TabMentions on the Mac (query, matching, encoding, display).
const mentions = vm.createContext({ sessionItems: [], selected: null, token: "t", slashState: { open: false }, tabMentionLists: new Map() });
vm.runInContext(templateSlice("    const mentionTokenPattern=", "    function promptSlice"), mentions);
vm.runInContext(templateSlice("    function currentMentions(", "    function removeMention("), mentions);
const tv = "11111111-2222-3333-4444-555555555555", remote = "AAAAAAAA-2222-3333-4444-555555555555";
same(mentions.mentionQuery("mail a@b.com"), null, "an email address never opens the tab list");
same(mentions.mentionQuery("x@handle"), null, "an @ inside a word never opens the tab list");
same(mentions.mentionQuery("hi @ba"), { at: 3, query: "ba" }, "@ at a word start opens it");
same(mentions.mentionQuery("(@tv"), { at: 1, query: "tv" }, "@ after a bracket opens it");
same(mentions.mentionQuery("@ab cd", 3), { at: 0, query: "ab" }, "the query ends at the caret");
same(mentions.mentionQuery("hi @ "), null, "@ followed by a space is plain text");
same(mentions.mentionQuery("@[TV](x"), null, "a token is never a query");
same(mentions.mentionQuery("@" + "a".repeat(49)), null, "an @ far back is ignored");
same(mentions.mentionLabel("  Fix [the]\n TV  "), "Fix the TV", "labels are one line without brackets");
const candidates = [{ id: "1", title: "Sony TV", project: null }, { id: "2", title: "Bass Compass", project: "bass-compass" },
    { id: "3", title: "Café Ops", project: null }, { id: "4", title: "Cantrip", project: "Cantrip" }];
const titles = query => mentions.matchMentions(query, candidates).map(row => row.title);
same(titles("ba"), ["Bass Compass"], "@ba finds Bass Compass");
same(titles("bass c"), ["Bass Compass"], "words match word starts");
same(titles("cafe"), ["Café Ops"], "matching ignores diacritics");
same(titles("CA"), ["Café Ops", "Cantrip"], "title prefixes keep list order");
same(titles("bass x"), [], "no match");
const picks = [{ id: tv, label: "TV" }, { id: remote, label: "TV Remote" }];
const encoded = mentions.encodeMentions("ask @TV and @TV Remote, mail a@TV (@TV) @TVs", picks);
same(encoded, `ask @[TV](cantrip-tab:${tv}) and @[TV Remote](cantrip-tab:${remote}), mail a@TV (@[TV](cantrip-tab:${tv})) @TVs`,
    "picked mentions become tokens; longer labels first; never inside words");
same(mentions.plainMentions(encoded), "ask @TV and @TV Remote, mail a@TV (@TV) @TVs", "tokens read as @Label");
same(mentions.mentionProject("/Users/me"), null, "the home folder isn't a project");
same(mentions.mentionProject("/Users/me/Coding/Cantrip/"), "Cantrip", "the project is the folder name");
same(mentions.mentionPickedAt("Ask @Sony TV so", 4, [{ id: tv, label: "Sony TV" }]), true, "the list stays closed at a picked mention");
same(mentions.mentionPickedAt("@Sony TVs", 0, [{ id: tv, label: "Sony TV" }]), false, "a longer word isn't the pick");
same(mentions.uniqueMentionLabel({ id: remote, title: "Sony TV", project: "tv-two" }, [{ id: tv, label: "Sony TV" }]), "Sony TV (tv-two)",
    "a second tab with the same title gets its project");
same(mentions.uniqueMentionLabel({ id: remote, title: "Sony TV", project: null }, [{ id: tv, label: "Sony TV" }]), "Sony TV 2", "or a number");
same(mentions.uniqueMentionLabel({ id: tv, title: "Sony TV", project: null }, [{ id: tv, label: "Sony TV" }]), "Sony TV", "re-picking keeps the label");
same(mentions.uniqueMentionLabel({ id: remote, title: "x".repeat(70), project: null }, [{ id: tv, label: "x".repeat(60) }, { id: "c", label: "x".repeat(58) + " 2" }]),
    "x".repeat(58) + " 3", "a full-length title still gets a number that fits");
vm.runInContext(`selected = "tab"; tabMentionLists.set("tab", ${JSON.stringify(picks)}); var draftValue = "only @TV Remote here", rendered = 0;
  globalThis.$ = id => id === "draft" ? { get value() { return draftValue } } : null; globalThis.renderMentionChips = () => rendered++;`, mentions);
mentions.pruneMentions();
same(mentions.currentMentions().map(pick => pick.label), ["TV Remote"], "@TV Remote doesn't keep the @TV pick");
vm.runInContext(`draftValue = "x"`, mentions);
mentions.pruneMentions();
same(mentions.currentMentions(), [], "deleting a mention's text drops its chip");

// Privacy Gate: the route badge under prompts and the policy editor's section, on a minimal DOM.
{
    class FakeNode {
        constructor(tag) {
            Object.assign(this, { tagName: tag, children: [], attributes: {}, dataset: {}, className: "", textContent: "", value: "", disabled: false, checked: false, options: [], isConnected: true });
            const classes = new Set();
            this.classList = { toggle: (name, on) => { if (on) classes.add(name); else classes.delete(name) }, contains: name => classes.has(name) };
        }
        append(...items) { for (const item of items) { if (item?.tagName === "option") this.options.push(item); this.children.push(item) } }
        replaceChildren(...items) { for (const child of this.children) if (typeof child === "object") child.isConnected = false; this.children = []; this.append(...items) }
        setAttribute(name, value) { this.attributes[name] = String(value) }
        get text() { return this.textContent + this.children.map(child => typeof child === "string" ? child : child.text).join("") }
        all() { return this.children.flatMap(child => typeof child === "string" ? [] : [child, ...child.all()]) }
        querySelectorAll() { return this.all().filter(node => node.dataset.focusKey) }
        focus() { privacyDOM.focused = this }
    }
    const elements = {}, calls = [], posts = [];
    const tags = { privacyChatRoute: "select", privacyMode: "select", privacyGateEnabled: "input", policyEditor: "dialog" };
    const privacyDOM = { focused: null };
    const context = vm.createContext({
        privacyDOM, calls, posts,
        $: id => elements[id] || (elements[id] = Object.assign(new FakeNode(tags[id] || "div"), { id, open: id === "policyEditor" })),
        document: {
            body: new FakeNode("body"),
            get activeElement() { return privacyDOM.focused || this.body },
            createElement: tag => new FakeNode(tag),
            createElementNS: (_, tag) => new FakeNode(tag),
        },
        Option: class extends FakeNode { constructor(label, value) { super("option"); this.textContent = label; this.value = value } },
        api: async (path, options = {}) => {
            calls.push({ path, method: options.method || "GET" });
            if (path === "/api/v1/home/tasks") return { revision: "r1", tasks: [{ id: "11111111-1111-4111-8111-111111111111", title: "Morning digest" }] };
            if (path === "/api/v1/policy/privacy-test") return { ok: true, address: "https://llm-server.local/v1", model: "fixture-classifier", latencyMs: 412, route: "cloud", probabilities: { local: 0.02, cloud: 0.97, redactApprove: 0.01 } };
            throw new Error(`unexpected ${path}`);
        },
    });
    vm.runInContext(`var policyState=null,policySaving=false,privacyTasks=null,privacyTest=null,privacyFocus=null;
      async function policyPost(body,errorBox){posts.push({body,errorBox});return true}
      function el(tag,cls="",text){const n=document.createElement(tag);if(cls)n.className=cls;if(text!==undefined)n.textContent=text;return n}`, context);
    vm.runInContext(templateSlice("    // Privacy Gate: where each", "    function el(tag,cls=\"\",text)"), context);
    const run = code => vm.runInContext(code, context);
    const settle = () => new Promise(resolve => setTimeout(resolve, 0));
    context.$("privacyGate").append(...["privacyGateEnabled", "privacyMode", "privacyTest", "privacyChatRoute", "privacyTasks", "privacyRules"].map(id => context.$(id)));

    const badge = run(`privacyBadge({route:"local",mode:"enforce",applied:true,label:"Ran locally · secrets",detail:"Rule secrets matched in the request (3 ms)."})`);
    expect(badge.className.includes("privacy-badge") && badge.className.includes("enforce") && badge.className.includes("route-local"), "an enforced local badge uses the accent class");
    same([badge.title, badge.attributes.role, badge.text], ["Rule secrets matched in the request (3 ms).", "note", "Ran locally · secrets"], "the badge shows the label with the detail as its tooltip");
    expect(badge.attributes["aria-label"].includes("Ran locally · secrets") && badge.attributes["aria-label"].includes("Rule secrets matched"), "the badge's accessible label has the label and the detail");
    expect(badge.children[0].tagName === "svg" && badge.children[0].innerHTML.includes("path"), "each route has a glyph");
    const observed = run(`privacyBadge({route:"cloud",mode:"observe",applied:false,label:"Would run in the cloud",detail:"Classifier"})`);
    expect(observed.className.includes("observe") && !observed.className.includes("enforce"), "observe mode is quiet");
    const unknown = run(`privacyBadge({route:"elsewhere",mode:"observe",label:"",detail:""})`);
    expect(!unknown.className.includes("route-") && unknown.text === "Privacy check", "an unknown route still renders");
    const slot = run(`privacyBadge({label:"Privacy check"},true)`);
    expect(slot.className.includes("privacy-slot") && slot.attributes["aria-hidden"] === "true" && !slot.title, "a slot is invisible and silent");
    same(run(`privacyPendingID([{id:"a",role:"user",privacy:{route:"local"}},{id:"b",role:"assistant"},{id:"c",role:"user"},{id:"d",role:"assistant"}])`), "c",
        "the latest prompt without a badge holds its line once the conversation has badges");
    same(run(`privacyPendingID([{id:"a",role:"user"},{id:"b",role:"user"}])`), null, "conversations without badges reserve nothing");
    same(run(`privacyPendingID([{id:"a",role:"user"},{id:"b",role:"user",privacy:{route:"cloud"}}])`), null, "nothing is pending once the latest prompt has its badge");

    run(`renderPrivacyGate({policy:{revision:1,enabled:true,rules:[]}})`);
    expect(context.$("privacyGate").classList.contains("hidden"), "a Mac without the Privacy Gate hides the section");
    const stale = "22222222-2222-4222-8222-222222222222";
    run(`policyState={policy:{revision:7,privacyGate:{enabled:true,mode:"observe",appliesTo:["homeChat","homeTasks"],defaultRoute:"cloud",uncertainRoute:"redactApprove",
        classifier:{enabled:true,baseURL:"",model:"",timeoutMs:2500},chat:"auto",tasks:{"${stale}":"local"},stickyTurns:3,
        rules:[{id:"secrets",route:"local",enabled:true,detectors:["secret"],scope:["request","earlier","memory","context"]},{id:"personal-details",route:"redactApprove",enabled:false,detectors:["email","phone"],privateTerms:true},{id:"code",route:"cloud",enabled:true,repoWorkdir:true}]}},
      privacyClassifier:{address:"https://llm-server.local/v1",model:"fixture-classifier",from:"privateLocal",log:"~/.cache/Cantrip/privacy/decisions.jsonl"}};renderPrivacyGate(policyState)`);
    await settle();
    expect(!context.$("privacyGate").classList.contains("hidden"), "the section shows when the Mac has the Privacy Gate");
    same(context.$("privacyClassifier").textContent, "fixture-classifier at https://llm-server.local/v1, from Private Local", "the classifier says where it is");
    same([context.$("privacyGateEnabled").checked, context.$("privacyMode").value, context.$("privacyChatRoute").value, context.$("privacyChatRoute").options.length], [true, "observe", "auto", 4],
        "on, observing, and Home chat decides each time");
    same(calls.filter(call => call.path === "/api/v1/home/tasks").length, 1, "Home's tasks load once for the pickers");
    const taskRows = context.$("privacyTasks").children.filter(row => row.className === "privacy-route");
    same(taskRows.map(row => [row.children[0].textContent, row.children[1].value]), [["Morning digest", "auto"], ["A task that no longer exists", "local"]],
        "each task gets a picker, including a route left for a removed task");
    const ruleRows = context.$("privacyRules").children;
    same(ruleRows.map(row => [row.children[0].children[0].textContent, row.children[0].children[1].text, row.children[0].children[2].children[0].checked]),
        [["secrets", "Local", true], ["personal-details", "Ask first", false], ["code", "Cloud", true]], "rules show their ID, route and switch");
    expect(ruleRows[1].className.includes("off") && ruleRows[1].children[1].textContent.includes("email addresses") && ruleRows[1].children[1].textContent.includes("private terms"), "rules say what they match");

    ruleRows[1].children[0].children[2].children[0].checked = true;
    ruleRows[1].children[0].children[2].children[0].onchange();
    let post = posts.at(-1);
    same([post.errorBox, post.body.privacyGate.rules.map(rule => rule.enabled), post.body.privacyGate.mode, post.body.privacyGate.tasks, post.body.privacyGate.classifier.timeoutMs, post.body.privacyGate.stickyTurns],
        ["privacyGateError", [true, true, true], "observe", { [stale]: "local" }, 2500, 3], "a rule switch sends the whole section with one change");
    context.$("privacyMode").value = "enforce"; context.$("privacyMode").onchange();
    post = posts.at(-1);
    same([post.body.privacyGate.mode, post.body.privacyGate.rules[1].enabled, post.body.privacyGate.enabled], ["enforce", false, true], "the mode switch changes only the mode");
    context.$("privacyGateEnabled").checked = false; context.$("privacyGateEnabled").onchange();
    same(posts.at(-1).body.privacyGate.enabled, false, "the gate turns off");
    context.$("privacyChatRoute").value = "local"; context.$("privacyChatRoute").onchange();
    same(posts.at(-1).body, { privacyRoute: { task: null, route: "local" } }, "Home chat's route has no task");
    taskRows[0].children[1].value = "cloudWithPrivateTools"; taskRows[0].children[1].onchange();
    same(posts.at(-1).body, { privacyRoute: { task: "11111111-1111-4111-8111-111111111111", route: "cloudWithPrivateTools" } }, "a task's route names the task");
    run(`renderPrivacyGate(policyState)`);
    expect(context.privacyDOM.focused?.dataset.focusKey === "task:11111111-1111-4111-8111-111111111111" && context.privacyDOM.focused !== taskRows[0].children[1],
        "the re-rendered picker gets focus back");

    context.$("privacyTest").onclick();
    await settle();
    same(context.$("privacyTestResult").textContent, "Answered in 412 ms: Cloud · cloud probability 97%", "the test shows the route, latency and cloud probability");
    same(calls.at(-1), { path: "/api/v1/policy/privacy-test", method: "POST" }, "the test is a POST");
    same(run(`privacyTestText({ok:false,error:"The classifier timed out after 2500 ms."})`), "Didn't work: The classifier timed out after 2500 ms.", "a failed test shows the error");
    same(run(`privacyClassifierText({classifier:{enabled:true}},{from:"none",problem:"Private Local isn't set up.",log:"x"})`), "No classifier: Private Local isn't set up.", "a missing classifier says why");
    run(`renderPrivacyGate({policy:{revision:8,privacyGate:{enabled:true,mode:"observe",classifier:{enabled:true},chat:"auto",tasks:{},
        rules:[{id:"personal-hints",route:"redactApprove",enabled:true,detectors:["name"],privateTerms:true,scope:["request"],askClassifier:true}]}}})`);
    const hint = context.$("privacyRules").children[0].children[0];
    same([hint.children[0].textContent, hint.children[1].text], ["personal-hints", "Classifier decides"],
        "a rule that hands requests to the classifier says so, not its fallback route");
}

// Model Settings' Backend picker: shows another backend's settings unsaved; Save sends `backend` only when it changed.
{
    const elements = {}, calls = [];
    const node = () => {
        const classes = new Set();
        return { children: [], value: "", textContent: "", disabled: false, checked: false, showModal() {}, close() {}, addEventListener() {},
            classList: { toggle: (name, on) => { if (on) classes.add(name); else classes.delete(name) }, contains: name => classes.has(name) },
            replaceChildren(...items) { this.children = items }, append(...items) { this.children.push(...items) } };
    };
    const blank = { model: "", effort: "", contextTier: "" };
    const base = { selection: blank, defaults: blank, usesDefaults: true, revision: "r1", models: [{ id: "model-a", reasoningEfforts: [], contextTiers: [] }],
        tiers: [], isRefreshing: false, backend: "Copilot", macBackend: "Copilot",
        backends: [{ id: "Copilot", label: "Copilot", available: true }, { id: "Claude Code", label: "Claude Code", available: true, note: "Signed out on the Mac" },
            { id: "Codex", label: "Codex", available: false, note: "Not installed on the Mac" }] };
    const responses = { "": base, "?backend=Claude%20Code": { ...base, backend: "Claude Code", usesDefaults: false,
        selection: { model: "model-c", effort: "high", contextTier: "" }, models: [{ id: "model-c", reasoningEfforts: ["high"], contextTiers: [] }] } };
    const context = vm.createContext({ calls, responses, token: "t", setTimeout,
        $: id => elements[id] || (elements[id] = node()), document: { createElement: () => node() }, refresh: async () => {},
        api: async (path, options) => {
            if (!path.startsWith("/api/v1/sessions/")) throw new Error("not in this test");
            calls.push({ path, body: options ? JSON.parse(options.body) : null });
            return responses[path.slice(path.indexOf("/model-settings") + "/model-settings".length).replace(/[?&]refresh=true$/, "")];
        } });
    vm.runInContext(templateSlice("    let modelEditorState", "    let editingTab"), context);
    const run = code => vm.runInContext(code, context), settle = () => new Promise(resolve => setTimeout(resolve, 0)), $ = context.$;
    run(`editModelSettings({id:"tab-a",title:"Fixture"})`);
    await settle();
    same([$("modelBackendLabel").classList.contains("hidden"), $("modelBackend").value, $("modelBackend").children.map(option => [option.textContent, option.disabled])],
        [false, "mac", [["Mac's backend (Copilot)", false], ["Copilot", false], ["Claude Code — Signed out on the Mac", false], ["Codex — Not installed on the Mac", true]]],
        "the picker follows the Mac's backend and lists each backend with its note");
    $("modelBackend").value = "Claude Code"; $("modelBackend").onchange();
    await settle();
    same([calls.at(-1).path, run(`[modelEditorState.draft.model,modelEditorState.usesDefaults,modelEditorState.data.revision]`), $("modelBackendNote").textContent],
        ["/api/v1/sessions/tab-a/model-settings?backend=Claude%20Code", ["model-c", false, "r1"],
            "The next message runs on Claude Code and continues this conversation with the recent history."], "choosing a backend shows its models and the tab's pick there");
    $("modelRefresh").onclick();
    await settle();
    same(calls.at(-1).path, "/api/v1/sessions/tab-a/model-settings?backend=Claude%20Code&refresh=true", "Refresh models refreshes the backend shown");
    $("modelForm").onsubmit({ preventDefault() {} });
    await settle();
    same(calls.at(-1).body, { revision: "r1", usesDefaults: false, model: "model-c", effort: "high", contextTier: "", backend: "Claude Code" }, "Save sends the backend with its model");
    responses[""] = { ...base, backend: "Claude Code", ownBackend: "Claude Code" };
    responses["?backend=mac"] = { ...base, macBackend: "Local Model", unavailableReason: "Local Model has no per-tab models." };
    run(`editModelSettings({id:"tab-a",title:"Fixture"})`);
    await settle();
    $("modelBackend").value = "mac"; $("modelBackend").onchange();
    await settle();
    same([$("modelSave").disabled, $("modelError").textContent], [false, ""], "a backend without per-tab models can still be chosen");
    $("modelForm").onsubmit({ preventDefault() {} });
    await settle();
    same(calls.at(-1).body, { revision: "r1", backend: null }, "back to the Mac's backend without per-tab models saves only the backend");
}

// Paged history cacheSession: moving a child-tab card to the end with the same ID must drop the stale earlier copy.
{
    const historyCache = new Map(), expandedHistory = new Set(), historyPaused = new Set(), forceFullResync = new Set();
    const context = vm.createContext({
        historyCache, expandedHistory, historyPaused, forceFullResync,
        initialHistoryGroups: 10, sidebarLayout: false,
        historySuffix: messages => messages,
    });
    vm.runInContext(templateSlice("    function cacheSession(", "    function scheduleRefresh("), context);
    context.cacheSession({
        id: "tab-1", historyStartID: "u1", supportsPagedHistory: true, hasOlderMessages: false,
        messages: [
            { id: "u1", role: "user", text: "First" },
            { id: "card-1", role: "assistant", text: "Waiting", childResult: { state: "finished" } },
            { id: "u2", role: "user", text: "Second" },
            { id: "a2", role: "assistant", text: "Done" },
        ],
    });
    const merged = context.cacheSession({
        id: "tab-1", historyStartID: "u1", supportsPagedHistory: true, hasOlderMessages: true,
        messages: [
            { id: "u2", role: "user", text: "Second" },
            { id: "a2", role: "assistant", text: "Done" },
            { id: "card-1", role: "assistant", text: "Merged", childResult: { state: "merged" } },
        ],
    });
    same(merged.messages.map(m => m.id), ["u1", "u2", "a2", "card-1"], "moved child card ID is deduplicated from cached prefix");
    same(merged.messages.at(-1).childResult.state, "merged", "moved child card keeps the newest merged state");
}

// Live streaming reply identification: trailing child-tab cards (wire role "assistant") must not steal live status.
{
    const expanded = new Set();
    const makeNode = tag => ({
        tagName: tag, children: [], className: "", textContent: "", open: false,
        append(...items) { this.children.push(...items); },
        addEventListener() {},
    });
    const context = vm.createContext({
        expanded,
        document: { createElement: makeNode },
        statusIcon: state => ({ state }),
        appendProse(parent, text) { parent.children.push({ prose: text }); },
        appendSubagents() {},
        replyBlockStarts(text) {
            const starts = [];
            let offset = 0, afterBlank = true;
            for (const line of text.split("\n")) {
                if (!line.trim()) afterBlank = true;
                else { if (afterBlank) starts.push(offset); afterBlank = false; }
                offset += line.length + 1;
            }
            return starts;
        },
        remember(el, key) { el.key = key; return el; },
    });
    vm.runInContext(templateSlice("    function isAssistantReply(", "    function browserSlot("), context);
    vm.runInContext(templateSlice("    function webLiveReplyID(", "    function applyWebStatus("), context);
    vm.runInContext(swiftUnescape(webAppPart("webAppReplyCheckpointScript")), context);
    vm.runInContext(templateSlice("    function appendReplyText(", "    function renderPinnedSubagents("), context);
    const liveReply = {
        id: "r-live", role: "assistant", text: "Note one.\n\nNote two.",
        activities: [{ id: "b1", browser: true, state: "running" }],
        work: { noteBlocks: 2, notes: 2, steps: 5, hasAnswer: false },
    };
    const childCard = {
        id: "c-card", role: "assistant", text: "Child merged.", activities: [],
        childResult: { id: "child-1", state: "merged" },
    };
    const session = { id: "s1", isStreaming: true, isLocalPrivate: false, messages: [liveReply, childCard] };
    same(context.isAssistantReply(liveReply), true, "real assistant reply matches isAssistantReply");
    same(context.isAssistantReply(childCard), false, "child-tab card does not match isAssistantReply");
    same(context.isLiveBrowserMessage(session, liveReply), true, "live browser preview stays on real reply when child card follows");
    same(context.isLiveBrowserMessage(session, childCard), false, "child-tab card is never a live browser message");
    const row = makeNode("article");
    context.appendReplyText(row, liveReply, liveReply.text, [], session);
    const disclosure = row.children.find(child => child.tagName === "details");
    expect(Boolean(disclosure) && disclosure.className.includes("work-notes"),
        "long-running reply stays folded in work-notes when trailing child-tab cards are rendered");
}

// Queue UI in Web RemoteWebApp+Queue: summary-first cards, active-wait banner, semantic pills, and merge order.
{
    const makeNode = tag => ({
        tagName: tag, children: [], className: "", textContent: "", attributes: {}, dataset: {}, disabled: false, title: "",
        draggable: false, type: "", checked: false,
        classList: { add() {}, remove() {} },
        append(...items) { this.children.push(...items); },
        replaceChildren(...items) { this.children = [...items]; },
        setAttribute(k, v) { this.attributes[k] = String(v); },
        addEventListener() {},
        focus() {},
        remove() {},
    });
    const collectText = node => {
        if (!node) return "";
        if (typeof node === "string") return node;
        return [node.textContent || "", ...(node.children || []).map(collectText)].join(" ");
    };
    const context = vm.createContext({
        document: { createElement: makeNode, body: makeNode("body"), addEventListener() {} },
        window: { confirm: () => true },
        plainMentions: s => s,
        action() {},
        queueAction() {},
        render() {},
    });
    vm.runInContext(templateSlice("    const queueUIState=", "    function render("), context);

    const summary = context.queueItemSummary({
        id: "q1",
        text: "(Handed off by Cantrip Home. This tab can't see the Home conversation, so this message carries everything needed.)\n\nGoal: Upgrade Queue UI across clients\n\nDepends on: Active CI build",
        handoffSummary: "Upgrade Queue UI across clients",
    });
    same(summary.title, "Upgrade Queue UI across clients", "Web summary prefers handoffSummary");
    same(summary.isHandoff, true, "Web summary detects Home handoff header");
    same(summary.deps, ["Active CI build"], "Web summary extracts Depends on");
    expect(!(summary.excerpt || "").includes("Handed off by Cantrip Home"), "Web excerpt strips handoff boilerplate");

    const waitingBannerEl = makeNode("div");
    waitingBannerEl.classList = {
        hidden: true,
        toggle(name, force) { if (name === "hidden") this.hidden = Boolean(force); },
    };
    waitingBannerEl.replaceChildren = function(...items) { this.children = [...items]; };
    const waitContext = vm.createContext({
        $: id => (id === "waitingBanner" ? waitingBannerEl : null),
        document: {
            createElement: makeNode,
            createElementNS: (_ns, tag) => makeNode(tag),
            createTextNode: text => ({ textContent: text }),
            body: makeNode("body"),
            addEventListener() {},
        },
        window: { confirm: () => true },
        plainMentions: s => s,
        action() {},
        queueAction() {},
        render() {},
    });
    vm.runInContext(swiftUnescape(webAppPart("webAppQueueScript")), waitContext);
    const futureUntil = Math.floor(Date.now() / 1000) + 1800;
    const waitTab = {
        id: "tab-w", title: "Studio Bench", isStreaming: false, pendingInputCount: 0, queuedCount: 0,
        isWaiting: true, activeWaitCount: 1, activeWaitTitles: ["Mac Studio benchmark"],
        activeWaits: [{ id: "w1", title: "Mac Studio benchmark", until: futureUntil }],
        activeWaitUntil: futureUntil,
    };
    same(waitContext.isSessionWaiting(waitTab), true, "Web detects passive waiting tab");
    same(waitContext.isSessionWaiting({ ...waitTab, isStreaming: true }), false, "Web working takes precedence over waiting");
    same(waitContext.isSessionWaiting({ ...waitTab, pendingInputCount: 1 }), false, "Web needs-input takes precedence over waiting");
    const waitText = waitContext.waitSummaryText(waitTab);
    expect(waitText.includes("Waiting on “Mac Studio benchmark”") && waitText.includes("until "),
        "Web waitSummaryText includes wait title and deadline");
    waitContext.renderWaitingBanner(waitTab);
    same(waitingBannerEl.classList.hidden, false, "Web shows #waitingBanner when tab is waiting");
    expect(collectText(waitingBannerEl).includes("Waiting on “Mac Studio benchmark”"), "Web #waitingBanner renders summary");
    waitContext.renderWaitingBanner({ ...waitTab, isWaiting: false, activeWaitCount: 0, activeWaits: [], activeWaitTitles: [] });
    same(waitingBannerEl.classList.hidden, true, "Web hides #waitingBanner once wait clears");
    same(waitContext.queueBannerSpec({ queued: [{ id: "q1" }], activeWaitCount: 1, activeWaitTitles: ["Mac Studio benchmark"] }).tone,
        "waiting", "Web active-wait queue banner uses waiting indigo tone");

    const held = context.queueList({
        id: "tab-wait",
        isCantripHome: false,
        queuePaused: false,
        queueHoldReason: "waiting on “Wait for benchmark”",
        activeWaitCount: 2,
        activeWaitTitles: ["Wait for benchmark", "Wait for deploy"],
        deliveryStatus: "Waiting for “Wait for benchmark” to finish before starting queued work.",
        supportsChildTabs: true,
        supportsQueueSendNow: true,
        supportsQueuePauseControl: true,
        supportsQueueEdit: true,
        supportsQueueMerge: true,
        supportsQueueReorder: true,
        queued: [
            { id: "q1", text: "Analyze benchmark output", mergedCount: 2, plan: { kind: "fork", reason: "Independent" } },
            { id: "q2", text: "Publish summary report" },
        ],
    });
    const text = collectText(held);
    expect(text.includes("Queue · 2"), "Web queue header shows count");
    expect(text.includes("Waiting on 2 active waits"), "Web queue banner surfaces active-wait hold");
    expect(text.includes("Pause queue"), "Web queue banner offers Pause queue when supported");
    expect(text.includes("Merged ×2"), "Web queue card renders merged pill");
    expect(text.includes("Child tab suggested"), "Web queue card renders child-tab suggestion pill");
    same(context.queueForkEligible({ supportsChildTabs: true }, { id: "q1", text: "Do thing" }, { isWaitNotice: false, deps: [] }), true,
        "Web fork eligibility allows plain prompts when supported");
    same(context.queueForkEligible({ supportsChildTabs: true }, { id: "q1", text: "Do thing" }, { isWaitNotice: true, deps: [] }), false,
        "Web fork eligibility hides wait notices");

    const pausedBar = context.tabControlBar({
        id: "tab-p", title: "Worker", isStreaming: false,
        tabPaused: true, tabPausedReason: "Hotfix first", supportsCleanPause: true, supportsTabSteering: true,
    });
    const pausedText = collectText(pausedBar);
    expect(pausedText.includes("Paused · Hotfix first"), "Web tab control bar shows paused state + reason");
    expect(pausedText.includes("Resume"), "Web tab control bar shows Resume button when paused");

    const steeredBar = context.tabControlBar({
        id: "tab-s", title: "Worker", isStreaming: true,
        tabPaused: false, steeredNote: "Focus on API compatibility", supportsCleanPause: true, supportsTabSteering: true,
    });
    const steeredText = collectText(steeredBar);
    expect(steeredText.includes("Steered · Focus on API compatibility"), "Web tab control bar shows transient Steered pill");
    expect(steeredText.includes("Steer…") && steeredText.includes("Clean Pause"), "Web tab control bar offers Steer and Clean Pause while streaming");

    const actCard = context.actionBrokerCard({
        id: "act-1", kind: "mail_send", verbTitle: "Send email", title: "Status update",
        headline: "Send email to ops@example.com", previewLines: ["To: ops@example.com", "Subject: Green build"],
        revision: 1, payloadDigest: "abcdef0123456789", state: "pending", requiresConfirm: true,
        riskLabel: "Sends email externally", statusLine: "Waiting for your approval.", actions: ["approve", "edit", "cancel"],
    });
    const actText = collectText(actCard);
    expect(actText.includes("Send email to ops@example.com"), "Web action card renders explicit target headline");
    expect(actText.includes("Approve") && actText.includes("Edit") && actText.includes("Cancel"), "Web action card renders Approve, Edit, Cancel buttons");
    // A refused approve says so on the card, and asks on the Mac only when told to.
    const actSent = [], actWays = "Not approved yet. Approve with the latest Cantrip on your iPhone.";
    Object.assign(context, { renderedPayload: "x", refresh: async () => {}, api: async (path, options) => { actSent.push(JSON.parse(options.body)); if (!JSON.parse(options.body).confirm) throw Error(actWays); } });
    const gatesCard = { id: "act-2", verbTitle: "Approve merge checks", headline: "Approve", revision: 1, payloadDigest: "ab", state: "pending", actions: ["approve", "cancel"] };
    const findButton = (node, text) => (node.children || []).map(c => c.textContent === text && c.onclick ? c : findButton(c, text)).find(Boolean);
    expect(!findButton(context.actionBrokerCard(gatesCard), "Edit"), "Web action card has no Edit where the card can't be edited");
    await findButton(context.actionBrokerCard(gatesCard), "Approve").onclick();
    const refusedCard = context.actionBrokerCard(gatesCard);
    expect(collectText(refusedCard).includes(actWays), "Web action card shows why it wasn't approved");
    await findButton(refusedCard, "Ask on the Mac Instead").onclick();
    same(actSent.map(b => b.confirm ?? null), [null, "mac"], "Web action card asks on the Mac only on request");
    expect(collectText(context.actionBrokerCard({ ...gatesCard, confirmation: "Waiting for you to confirm on Desk." })).includes("Waiting for you to confirm on Desk."), "Web action card shows the Mac is asking");

    const cmpContext = vm.createContext({
        document: {
            createElement: tag => ({
                tagName: tag, children: [], className: "", textContent: "", attributes: {}, style: {},
                append(...items) { this.children.push(...items); },
                replaceChildren(...items) { this.children = [...items]; },
                setAttribute(k, v) { this.attributes[k] = String(v); },
                addEventListener() {},
            }),
            body: makeNode("body"),
            addEventListener() {},
        },
        window: { confirm: () => true },
        plainMentions: s => s,
        loadLinkPreviewImage() {},
        action() {},
        queueAction() {},
        render() {},
    });
    vm.runInContext(templateSlice("    const queueUIState=", "    function render("), cmpContext);
    const cmpNode = cmpContext.imageCompareBlock({
        title: "Main Screen",
        beforeImageID: "aaaaaaaaaaaaaaaa",
        afterImageID: "bbbbbbbbbbbbbbbb",
        beforeLabel: "Baseline",
        afterLabel: "Candidate",
    });
    const cmpText = collectText(cmpNode);
    expect(cmpText.includes("Main Screen") && cmpText.includes("Baseline") && cmpText.includes("Candidate"),
        "Web imageCompareBlock renders title and before/after labels");

    // Option 1 Activity Strip + Inspector -> Activity (Web): folding, chronological ordering, resolved failures, timestamps.
    const inspEl = makeNode("aside");
    const actContext = vm.createContext({
        document: {
            createElement: makeNode,
            body: makeNode("body"),
            querySelectorAll: () => [],
        },
        $: id => (id === "activityInspector" ? inspEl : null),
        isAssistantReply: m => m.role === "assistant" && !m.childResult,
        subagentActive: () => false,
        replyBlockStarts: () => [0],
        appendProse(parent, text) { parent.children.push({ textContent: text }); },
        openAgentOutputModal() {},
        api: async () => ({}),
    });
    vm.runInContext(swiftUnescape(webAppPart("webAppActivityScript")), actContext);
    const baseSec = 1765500000;
    const msgs = [
        { id: "u1", role: "user", text: "Run tests and consult", createdAt: baseSec },
        {
            id: "a1", role: "assistant", text: "All tests pass and reviews are green.",
            createdAt: baseSec + 1, completedAt: baseSec + 120,
            activityTimeline: [
                { id: "reasoning:1", kind: "reasoning", title: "Plan checks", state: "completed", startedAt: baseSec + 2, finishedAt: baseSec + 2, timelineAt: baseSec + 2, sequence: 1 },
                { id: "build:b0", kind: "build", title: "swift test", state: "failed", startedAt: baseSec + 3, finishedAt: baseSec + 10, timelineAt: baseSec + 10, sequence: 2, durationSeconds: 7, exitCode: 1, logText: "err" },
                { id: "reasoning:2", kind: "reasoning", title: "Fix & re-run", state: "completed", startedAt: baseSec + 12, finishedAt: baseSec + 12, timelineAt: baseSec + 12, sequence: 3 },
                { id: "build:b1", kind: "build", title: "swift test", state: "succeeded", startedAt: baseSec + 15, finishedAt: baseSec + 69, timelineAt: baseSec + 69, sequence: 4, durationSeconds: 54, logText: "All tests passed." },
            ],
        },
        {
            id: "h1", role: "handoff", text: "Consulted @Design Critic", activityOwnerMessageID: "a1",
            handoffResult: {
                delegationID: "d1", tabID: "t1", tabTitle: "Design Critic", summary: "Review Option 1",
                state: "completed", detail: "Looks great", fullOutput: "GO", startedAt: baseSec + 20, finishedAt: baseSec + 110, kind: "ask", isAgent: true,
            },
        },
    ];
    const folded = actContext.foldWebConsultations(msgs);
    expect(folded.foldedIDs.has("h1") && folded.byOwner.get("a1").length === 1,
        "Web consultation folding absorbs ask handoff into owning assistant turn");
    const actModel = actContext.buildWebTurnActivityModel(msgs[1], folded.byOwner.get("a1"), { id: "s1", isLocalPrivate: false }, false);
    same(actModel.timeline.map(e => e.id), ["reasoning:1", "build:b0", "reasoning:2", "build:b1", "consult:d1"],
        "Web activity timeline preserves strict chronological completion order");
    same(actModel.resolvedFailed.length, 1, "Web activity model tucks earlier failed build once latest succeeded");
    const stripNode = actContext.renderWebActivityStrip(actModel);
    const stripText = collectText(stripNode);
    expect(stripText.includes("Activity") && stripText.includes("swift test 0:54") && stripText.includes("1 consult"),
        "Web Activity strip renders concise neutral summary with build duration & consult count");
    same(actContext.activityDuration(54), "0:54", "Web activityDuration formats sub-minute elapsed");
    same(actContext.activityDuration(113), "1m 53s", "Web activityDuration formats multi-minute elapsed");

    // A cancelled subagent or step says so in its row and Inspector card (Web), from either source of the timeline.
    const cancelled = { id: "c1", name: "Find tests", status: "cancelled", startedAt: baseSec, finishedAt: baseSec + 5 };
    const stoppedModels = [
        { subagents: [cancelled] },
        { activityTimeline: [{ id: "subagent:c1", kind: "subagent", title: "Find tests", state: "cancelled", startedAt: baseSec, finishedAt: baseSec + 5, timelineAt: baseSec + 5, sequence: 1 }] },
        { subagents: [{ ...cancelled, status: "completed" }] },
    ].map(more => actContext.buildWebTurnActivityModel({ id: "a9", role: "assistant", text: "Done.", createdAt: baseSec, completedAt: baseSec + 9, ...more }, [], { id: "s1" }, false));
    for (const [render, where] of [[(e, m) => actContext.renderWebStepRow(e, "a9", "s1", "k", () => {}), "row"], [(e, m) => actContext.renderInspectorEventCard(e, m), "Inspector card"]])
        same(stoppedModels.map(m => collectText(render(m.timeline[0], m)).includes("Stopped")), [true, true, false],
            `Web ${where} of a cancelled subagent reads Stopped, a completed one doesn't`);
    // While the Mac can't be reached, nothing in the sidebar layout looks as if it were running.
    const paused = swift.split("\n").find(line => line.includes("[data-cantrip-connected=false] .mascot-thinking-indicator") && line.includes("animation:none")) || "";
    expect([".status-icon.running", ".activity-strip-glyph .spinner"].every(s => paused.includes(`[data-cantrip-connected=false].remote-sidebar ${s}`)),
        "Web sidebar stops the status icon and the Activity strip's spinner while the host is disconnected");

    // Open approvals first in Live (Web): counted on the Inspector button, newest first, read only when the
    // Mac's revision moves, kept as a receipt once answered while the pane is open.
    {
        const node = tag => { const n = makeNode(tag); n.dataset ??= {}; n.scrollIntoView = () => { shown.push(n); }; return n; };
        const shown = [], fetched = [], panel = node("aside"), button = node("button");
        const card = (id, createdAt, more = {}) => ({ id, kind: "gates_trust", headline: `Card ${id}`, verbTitle: "Approve merge checks", state: "pending",
            targetSummary: `repo-${id}`, revision: 1, payloadDigest: "d", actions: ["approve", "cancel"], createdAt, updatedAt: 99, originTitle: "Cantrip Home", ...more });
        let list = { actions: [card("old", 1, { cancelNote: "Cancel means never asked again for this version." }), card("new", 5)], revision: "r1" };
        const ctx = vm.createContext({
            document: { createElement: node, body: node("body"), querySelectorAll: () => [], activeElement: null },
            $: id => ({ activityInspector: panel, toggleInspector: button })[id] || null,
            token: "t", sessionItems: [{ id: "s", title: "Tab", pendingInputCount: 1 }], confirm: () => true, renderedPayload: "", refresh: async () => {},
            isAssistantReply: () => false, subagentActive: () => false, openAgentOutputModal() {},
            api: async path => {
                fetched.push(path);
                if (path === "/api/v1/actions/open") return list;
                return { action: card(path.split("/").at(-1), 5, { state: "succeeded", actions: [], statusLine: "Approved" }) };
            },
        });
        vm.runInContext(swiftUnescape(webAppPart("webAppActivityScript")), ctx);
        vm.runInContext(templateSlice("    const actionCardNotes=", "    function openActionBrokerEditor("), ctx);
        vm.runInContext(templateSlice("    function childChip(", "    function childExcerpt("), ctx);
        const count = () => collectText(button), live = () => collectText(panel);
        ctx.drawInspectorCount();
        same(button.attributes["aria-label"], "Inspector, 1 waiting for you", "Web Inspector button counts questions waiting");
        ctx.sessionItems[0].pendingInputCount = 0;
        ctx.drawInspectorCount();
        expect(!/\d/.test(count()), "Web Inspector button shows no count at zero");
        await ctx.noteApprovals(undefined);
        same(fetched.length, 0, "Web asks an older Mac for no approvals");
        await ctx.noteApprovals("r1");
        await ctx.noteApprovals("r1");
        same(fetched, ["/api/v1/actions/open"], "Web reads open approvals once per revision, with the pane closed");
        expect(count().includes("2"), "Web Inspector button counts open approvals");
        button.onclick?.();
        ctx.openApproval("old");
        const text = live();
        expect(text.indexOf("Card new") >= 0 && text.indexOf("Card new") < text.indexOf("Card old") && text.indexOf("Card old") < text.indexOf("Running Now"),
            "Web Live lists approvals first, newest first");
        expect(text.includes("From Cantrip Home") && text.includes("Approve"), "Web Live shows the full card and where it came from");
        expect(text.indexOf("never asked again") >= 0 && text.lastIndexOf("Cancel") > text.indexOf("never asked again"),
            "Web says what Cancel means before the Cancel button");
        same(shown.at(-1)?.dataset.approval, "old", "Web brings the asked-for card into view");
        list = { actions: [list.actions[0]], revision: "r2" };
        await ctx.noteApprovals("r2");
        expect(live().includes("Card new") && live().includes("Approved"), "Web keeps an answered card's receipt while the pane is open");
        expect(count().includes("1") && !count().includes("2"), "Web count drops when a card is answered");
        ctx.closeActivityInspector();
        const chip = ctx.childChip({ state: "finished", statusLine: "Waiting for your approval", waitsForApproval: true, repoName: "repo-old" });
        same(chip.tagName, "button", "Web child label waiting for approval is a button");
        chip.onclick();
        expect(live().includes("Card old") && !live().includes("Card new"), "Web child label opens Live, without earlier receipts");
        same(ctx.childChip({ state: "working", statusLine: "Working" }).tagName, "span", "Web child label is plain text otherwise");
    }

    // Reasoning & Steps (Web): tool input/output collapsed per step; the view opens on the newest step,
    // follows new steps, stops when scrolled up, and Jump to latest re-pins (CantripScrollFollowState rules).
    {
        const fMakeNode = tag => {
            const classes = new Set();
            return {
                tagName: tag, children: [], style: {}, attributes: {}, dataset: {}, textContent: "", type: "",
                scrollTop: 0, scrollHeight: 0, clientHeight: 0, onclick: null, onscroll: null,
                get className() { return [...classes].join(" "); },
                set className(v) { classes.clear(); for (const c of String(v).split(/\s+/).filter(Boolean)) classes.add(c); },
                classList: {
                    add: c => classes.add(c),
                    remove: c => classes.delete(c),
                    toggle: (c, f) => { if (f === undefined ? !classes.has(c) : f) classes.add(c); else classes.delete(c); },
                    contains: c => classes.has(c),
                },
                append(...items) { this.children.push(...items); },
                replaceChildren(...items) { this.children = [...items]; },
                setAttribute(k, v) { this.attributes[k] = String(v); },
            };
        };
        const textOf = node => !node ? "" : typeof node === "string" ? node : [node.textContent || "", ...(node.children || []).map(textOf)].join(" ");
        const find = (node, pred) => { if (!node || typeof node !== "object") return null; if (pred(node)) return node; for (const c of node.children || []) { const hit = find(c, pred); if (hit) return hit; } return null; };
        const fetched = [];
        const fContext = vm.createContext({
            document: { createElement: fMakeNode, body: fMakeNode("body"), querySelectorAll: () => [] },
            $: () => null,
            isAssistantReply: m => m.role === "assistant",
            replyBlockStarts: () => [0],
            subagentActive: () => false,
            openAgentOutputModal() {},
            appendProse(parent, text) { parent.append(text); },
            api: async path => { fetched.push(path); return {}; },
        });
        vm.runInContext(swiftUnescape(webAppPart("webAppActivityScript")), fContext);
        const t0 = 1765500000;
        const shell = { id: "step:s1", kind: "step", title: "Launch 6 more sync-GPU reps", toolName: "Shell", state: "succeeded", startedAt: t0, finishedAt: t0 + 20, timelineAt: t0 + 20,
            detail: '{ "command": "ssh studio run-bench" }', logText: "[verify-gate] PASS (62/62)" };
        let refreshed = 0;
        let row = fContext.renderWebStepRow(shell, "m1", "s1", "follow:test", () => { refreshed++; });
        let rowText = textOf(row);
        expect(rowText.includes("Launch 6 more sync-GPU reps") && rowText.includes("Shell") && rowText.includes("Step") && rowText.includes("0:20"),
            "Web step row shows title, tool chip, kind and duration");
        expect(!rowText.includes("ssh studio") && !rowText.includes("verify-gate") && !find(row, n => n.tagName === "pre"),
            "Web step row hides INPUT/OUTPUT by default");
        const toggle = find(row, n => n.tagName === "button" && n.classList.contains("step-toggle"));
        same(toggle?.attributes["aria-expanded"], "false", "Web step header is a collapsed disclosure button");
        toggle.onclick();
        same(refreshed, 1, "Opening a step re-renders its body");
        row = fContext.renderWebStepRow(shell, "m1", "s1", "follow:test", () => {});
        rowText = textOf(row);
        expect(rowText.includes("ssh studio") && rowText.includes("verify-gate") && find(row, n => n.tagName === "button")?.attributes["aria-expanded"] === "true",
            "Web step shows INPUT/OUTPUT after tapping it, and stays open across re-renders");
        const failed = { ...shell, id: "step:s2", state: "failed", logText: "Compiling\nmain.swift:3: error: missing return\n" };
        const failedRow = fContext.renderWebStepRow(failed, "m1", "s1", "follow:test", () => {});
        expect(textOf(failedRow).includes("error: missing return") && !find(failedRow, n => n.tagName === "pre"),
            "Web failed step shows a one-line error summary without expanding");
        same(fContext.webStepErrorSummary("a\nb\n"), "b", "Web error summary falls back to the last line");
        const reasoningRow = fContext.renderWebStepRow({ id: "reasoning:1", kind: "note", title: "Note", detail: "Narrative", state: "completed" }, "m1", "s1", "follow:test", () => {});
        expect(!find(reasoningRow, n => n.classList?.contains?.("step-toggle")), "Web non-tool rows keep no input/output disclosure");

        // Follow the newest step.
        const el = fMakeNode("div");
        el.scrollHeight = 2000; el.clientHeight = 500;
        let st = fContext.attachWebFollow(el, "follow:scroll");
        same(el.scrollTop, 2000, "Web Reasoning & Steps opens scrolled to the newest step");
        const jump = () => find(el, n => n.classList?.contains?.("follow-jump"));
        expect(jump().classList.contains("hidden"), "Web Jump to latest hidden while following");
        // Streaming: a new step arrives and the body re-renders.
        el.children = []; el.scrollHeight = 2400;
        st = fContext.attachWebFollow(el, "follow:scroll");
        same(el.scrollTop, 2400, "Web auto-follows new steps during streaming");
        // The user scrolls up: stop following, show Jump to latest.
        el.scrollTop = 900; el.scrollHeight = 2400; el.onscroll();
        expect(!st.following && !jump().classList.contains("hidden"), "Web stops following when scrolled up and shows Jump to latest");
        el.children = []; el.scrollHeight = 2800;
        fContext.attachWebFollow(el, "follow:scroll");
        same(el.scrollTop, 900, "Web keeps the reader's place while new steps stream in");
        jump().onclick();
        expect(st.following && el.scrollTop === 2800 && jump().classList.contains("hidden"), "Web Jump to latest re-pins to the newest step");
        el.children = []; el.scrollHeight = 3000;
        fContext.attachWebFollow(el, "follow:scroll");
        same(el.scrollTop, 3000, "Web follows again after Jump to latest");
        el.scrollTop = 2000; el.onscroll();
        el.scrollTop = 2480; el.onscroll();
        expect(st.following, "Web scrolling back within 48px of the bottom re-pins");
        // Opening a step's details keeps the reader's place.
        fContext.webFollowKeepPlace("follow:scroll");
        el.children = []; el.scrollHeight = 3600;
        fContext.attachWebFollow(el, "follow:scroll");
        same(el.scrollTop, 2480, "Web opening a step's details doesn't jump to the bottom");
    }

    // Inspector -> Reasoning tab + inline turn Reasoning chip (Web RemoteWebApp+Activity).
    const rMakeNode = tag => {
        const classes = new Set();
        return {
            tagName: tag, children: [], style: {}, attributes: {}, dataset: {}, textContent: "", disabled: false,
            get className() { return [...classes].join(" "); },
            set className(v) { classes.clear(); for (const c of String(v).split(/\s+/).filter(Boolean)) classes.add(c); },
            classList: {
                add: c => classes.add(c),
                remove: c => classes.delete(c),
                toggle: (c, f) => { if (f === undefined) { if (classes.has(c)) classes.delete(c); else classes.add(c); } else if (f) classes.add(c); else classes.delete(c); },
                contains: c => classes.has(c),
            },
            append(...items) { this.children.push(...items); },
            replaceChildren(...items) { this.children = [...items]; },
            setAttribute(k, v) { this.attributes[k] = String(v); },
            scrollIntoView() {},
        };
    };
    const rPanel = rMakeNode("aside");
    const rToggleBtn = rMakeNode("button");
    const rFetched = [];
    const rContext = vm.createContext({
        $: id => (id === "activityInspector" ? rPanel : id === "toggleInspector" ? rToggleBtn : null),
        document: {
            createElement: rMakeNode,
            body: rMakeNode("body"),
            querySelectorAll: () => [],
        },
        requestAnimationFrame: fn => fn(),
        isAssistantReply: msg => msg && msg.role === "assistant" && !msg.childResult,
        replyBlockStarts: () => [0],
        subagentActive: () => false,
        openAgentOutputModal() {},
        appendProse(parent, text) { parent.append(text); },
        api: async path => {
            rFetched.push(path);
            return {
                reasoning: [
                    { number: 1, title: "Inspect layout", text: "Full untruncated reasoning text from server." },
                ],
            };
        },
    });
    vm.runInContext(swiftUnescape(webAppPart("webAppActivityScript")), rContext);
    const rSession = {
        id: "tab-r1",
        title: "Cantrip",
        isStreaming: true,
        isLocalPrivate: false,
        messages: [
            { id: "u1", role: "user", text: "Explain the fix", createdAt: 1765500000 },
            {
                id: "a1", role: "assistant", author: "Copilot", text: "Fixed.", createdAt: 1765500010, completedAt: 1765500025,
                reasoningBytes: 320,
                reasoning: [{ number: 1, title: "Inspect layout", text: "" }],
            },
            {
                id: "a2", role: "assistant", author: "Copilot", text: "Working…", createdAt: 1765500040,
                thinking: "Streaming live thought details.",
            },
        ],
    };
    rContext.__rSession = rSession;
    vm.runInContext("lastRenderedSession = __rSession;", rContext);
    same(rContext.webHasReasoning(rSession.messages[0]), false, "Web reasoning check ignores user turns");
    same(rContext.webHasReasoning(rSession.messages[1]), true, "Web reasoning check detects summarized reasoningBytes turns");
    same(rContext.webReasoningTurns(rSession).map(t => t.messageID), ["a1", "a2"], "Web reasoning turns list all turns with reasoning in open tab");
    same(rContext.webReasoningTurns({...rSession, messages: rSession.messages.slice(0, 2)})[0].isStreaming,
        false, "A start status before the next row never reopens a completed reply");
    const rChip = rContext.renderWebReasoningChip(rSession.messages[1], false);
    expect(collectText(rChip).includes("Reasoning") && collectText(rChip).includes("Inspect layout"), "Web inline reasoning chip shows summary");
    // Clicking the inline chip expands full untruncated reasoning right inside the turn (zero Inspector modal hop)
    // and updates WCAG aria-expanded / aria-controls attributes.
    const rChipBtn = rChip.children[0];
    same(rChipBtn.attributes["aria-expanded"], "false", "Collapsed Web inline reasoning chip sets aria-expanded=false");
    expect(Boolean(rChipBtn.attributes["aria-controls"]), "Web inline reasoning chip wires aria-controls");
    rChipBtn.onclick();
    same(rChipBtn.attributes["aria-expanded"], "true", "Expanded Web inline reasoning chip sets aria-expanded=true");
    await new Promise(resolve => setImmediate(resolve));
    expect(collectText(rChip).includes("Full untruncated reasoning text from server."),
        "Clicking Web inline reasoning chip expands full fetched reasoning inline");
    rContext.openReasoningInspector("a1");
    await new Promise(resolve => setImmediate(resolve));
    const rRendered = collectText(rPanel);
    const rTabButtons = rPanel.children[0]?.children?.[0]?.children || [];
    same(rTabButtons.map(b => collectText(b).trim()), ["Activity", "Live", "Terminal"],
        "Web Inspector renders the 3 unified tabs (Activity, Live, Terminal)");
    expect(rFetched.some(p => p.endsWith("/messages/a1/reasoning")), "Web Activity tab auto-fetches full untruncated reasoning text");
    expect(rRendered.includes("Full untruncated reasoning text from server."), "Web Activity tab displays full fetched reasoning text for focused turn");
    const tabpanel = rPanel.children.find(c => c.attributes?.role === "tabpanel");
    expect(tabpanel?.id === "insp-panel-body" && tabpanel?.attributes?.["aria-labelledby"] === "insp-tab-activity",
        "Web Activity panel connects tabpanel role and aria-labelledby to active tab");
    const rTabBtn = rTabButtons[1];
    expect(rTabBtn?.attributes?.["aria-controls"] === "insp-panel-body" && typeof rTabBtn?.onkeydown === "function",
        "Web Inspector tabs wire aria-controls and keyboard arrow navigation");
    rContext.openReasoningInspector("a2");
    await new Promise(resolve => setImmediate(resolve));
    expect(collectText(rPanel).includes("Streaming live thought details."),
        "Web Activity tab displays live streaming turn thinking when focused on the live turn");

    const progressID = "progress-1";
    const timeline = Array.from({length: 740}, (_, i) => ({
        id: `step:t${i}`, activityID: `t${i}`, kind: "step", title: "Earlier tool",
        state: i === 739 ? "running" : "succeeded", sequence: i + 2, timelineAt: baseSec + i + 2
    }));
    const liveMessage = {id: "reply", role: "assistant", text: "Waiting", createdAt: baseSec,
        reasoning: [{number: 1, title: "Initial plan", text: "", timestamp: baseSec + 1}],
        activityTimeline: [{id: "reasoning:1", kind: "reasoning", title: "Initial plan",
            sequence: 1, timelineAt: baseSec + 1, state: "completed"}, ...timeline],
        activities: timeline.map(t => ({id: t.activityID, title: t.title, state: t.state, toolName: "build"}))};
    const snapshot = {id: progressID, isStreaming: true, historyRevision: "r1", latestSeq: 800,
        historyStartID: "reply", messages: [liveMessage, {id: "child", role: "assistant", childResult: {}}]};
    const frames = [];
    let fetches = 0;
    Object.assign(rContext, {selected: progressID, historyCache: new Map([[progressID, snapshot]]),
        unreconciledSSEMessages: new Map(), forceFullResync: new Set(),
        refresh() { fetches++; }, render(s) { frames.push(s); },
        markUnreconciledSSE(id, mid) { rContext.unreconciledSSEMessages.set(id, new Set([mid])); },
        webTextLength: s => s.length});
    Object.assign(rContext, {performance, matchMedia: () => ({addEventListener() {}}),
        renderProgress() {}, appendReplyText(node, msg) { node.textContent = msg.text; }});
    vm.runInContext(swiftUnescape(webAppPart("webAppStreamingScript")), rContext);
    vm.runInContext(templateSlice("    function applyWebSSEEvent(", "    function syncWebSSE("), rContext);
    const push = (type, payload) => rContext.applyWebSSEEvent(progressID, type,
        {sessionID: progressID, messageID: "reply", ...payload});
    const view = () => rContext.buildWebTurnActivityModel(frames.at(-1).messages[0], [], snapshot, true);
    push("stepDelta", {seq: 801, id: "t739", state: "succeeded", title: "Build finished"});
    same(view().timeline.at(-1).state, "succeeded", "Live completion overrides a cached running timeline event");
    push("stepDelta", {seq: 802, id: "tail", state: "running", title: "Checking output"});
    same(view().timeline.at(-1).title, "Checking output", "An untimed live step sorts after the retained snapshot");
    expect(collectText(rContext.renderWebReasoningChip(frames.at(-1).messages[0], true)).includes("Checking output"),
        "Latest activity displaces a stale live title without changing the disclosure type");
    push("thinkingSummary", {seq: 803, stepNumber: 2, title: "Results ready", reasoningBytes: 5500});
    same(view().timeline.at(-1).title, "Results ready", "A new summary follows the latest tool");
    push("thinkingSummary", {seq: 804, stepNumber: 2, title: "Review result", reasoningBytes: 5510});
    same(view().timeline.at(-1).title, "Review result", "A changed title updates the same timeline entry");
    same(view().timeline.length, 743, "No duplicate steps or summaries");
    push("stepDelta", {seq: 802, id: "tail", state: "running", title: "Stale replay"});
    same(view().timeline.at(-1).title, "Review result", "A past frame cannot replace newer progress");
    same(fetches, 0, "Normal live progress does not require detail polling");
    push("status", {latestSeq: 1020, historyRevision: "r1", isStreaming: true, latestMessageID: "child", latestTextLength: 0});
    expect(fetches > 0, "Reconnect with missing progress reconciles even when the trailing card and text are unchanged");
    expect(rContext.unreconciledSSEMessages.get(progressID).has("reply"), "A trailing child is not the delta anchor");
    const beforeMissing = fetches;
    push("stepDelta", {seq: 1021, messageID: "new-reply", id: "new", state: "running", title: "New work"});
    expect(fetches > beforeMissing, "Progress before the assistant row requests reconciliation");
    same(rFetched.filter(p => p.includes("/reply/")).length, 0, "Collapsed progress never requests details");
    push("stepDelta", {seq: 1022, messageID: "new-reply", id: "new", state: "running", title: "New work"});
    same(fetches, beforeMissing + 1, "A burst before the reply arrives requests only one resync");
    rContext.selected = "other";
    push("stepDelta", {seq: 1023, id: "tail", state: "failed", title: "Wrong tab"});
    rContext.selected = progressID;
    Object.assign(rContext, {expandedHistory: new Set(), historyPaused: new Map()});
    vm.runInContext(templateSlice("    function cacheSession(", "    function scheduleRefresh("), rContext);
    const stitched = rContext.cacheSession({...snapshot, messages: [], isDelta: true, previousMessageID: "child"});
    same(stitched.messages[0].activityTimeline.at(-1).title, "Review result", "Switching tabs and empty deltas keep live progress");
    const stale = rContext.cacheSession(snapshot);
    same(stale.messages[0].activityTimeline.at(-1).title, "Review result", "A lagging poll cannot undo progress");
    same(stale.latestSeq, 800, "Progress frames do not acknowledge unseen transcript edits");
    const row = rMakeNode("article");
    rContext.appendReply(row, stale.messages[0], [], stale, view());
    const [textNode, chip, strip] = row.children;
    textNode.isConnected = true;
    const chipButton = chip.children[0];
    const beforePaints = frames.length;
    vm.runInContext('activityInspectorTab="terminal";activityInspectorMessageID="reply";', rContext);
    const inspectorBefore = rPanel.children[0];
    push("stepDelta", {seq: 1024, id: "tail", state: "succeeded", title: "Check complete"});
    same(frames.length, beforePaints, "Mounted progress does not replace the transcript or cancel a text frame");
    expect(collectText(chip).includes("Check complete") && collectText(strip).includes("Check complete"),
        "Both mounted disclosure headers advance without another text token");
    expect(rPanel.children[0] === inspectorBefore, "Progress never replaces a focused Terminal pane");
    same(chipButton.attributes["aria-expanded"], "false", "A live step does not open the chip");
    chipButton.onclick();
    push("thinkingSummary", {seq: 1025, stepNumber: 3, title: "Next check", reasoningBytes: 6000});
    await new Promise(resolve => setImmediate(resolve));
    expect(chip.children[0] === chipButton && chipButton.attributes["aria-expanded"] === "true",
        "The expanded chip stays mounted and open");
    expect(collectText(chip.children[1]).includes("Next check"), "An older detail request cannot restore a stale open body");
    same(textNode.textContent, "Waiting", "Progress never changes mounted reply text");

    // Automated wait/scheduled notice parsing & collapsible disclosure rendering (Web RemoteWebApp+Replies).
    const autoExpanded = new Set();
    const autoContext = vm.createContext({
        document: {
            createElement: tag => {
                const n = makeNode(tag);
                n.style = {};
                return n;
            },
            createElementNS: (_ns, tag) => ({ tagName: tag, attributes: {}, innerHTML: "", setAttribute(k, v) { this.attributes[k] = String(v); } }),
        },
        remember(el, key) { el.key = key; el.open = autoExpanded.has(key); return el; },
        plainMentions: s => s,
        navigator: { clipboard: { writeText: async () => {} } },
        setTimeout,
        expanded: autoExpanded,
    });
    vm.runInContext(swiftUnescape(webAppPart("webAppReplyScript")), autoContext);
    const waitRaw = '(Automated: your wait \u201cWaits for nightly build to finish\u201d ended: process 77469 exited with status 0 after 23 min.)\n\nIts last output (/Users/example/.cache/Cantrip/home/waits/EXAMPLE-WAIT.log):\n```\n1390.83 real\n```\n\nDo the step it was waiting for now, or say why not.';
    const parsedWait = autoContext.parseAutomatedNotice(waitRaw);
    same(parsedWait.kind, "wait", "Web parses wait wake-up kind");
    same(parsedWait.tone, "success", "Web marks exit 0 as success tone");
    same(parsedWait.statusChip, "exit 0", "Web extracts exit 0 chip");
    same(parsedWait.durationChip, "23 min", "Web extracts 23 min duration");
    same(parsedWait.summary, "Automated follow-up ran after wait: Waits for nightly build to finish", "Web builds wait summary");
    same(parsedWait.rawText, waitRaw, "Web preserves raw prompt verbatim");
    const el = autoContext.automatedNoticeElement(parsedWait, "m-wait", "8:45 AM");
    same(el.tagName, "details", "Web renders automated notice as native collapsible details");
    same(el.open, false, "Web automated notice is collapsed by default");
    const elText = collectText(el);
    expect(elText.includes("Automated follow-up ran after wait:") && elText.includes("exit 0") && elText.includes("23 min") && elText.includes("1390.83 real"),
        "Web automated notice includes summary, chips, and full raw log inside disclosure");
    const timeoutWait = autoContext.parseAutomatedNotice('(Automated: your wait \u201cCI (prod)\u201d ended: it was still waiting at its deadline (14:30), so Cantrip stopped it.)');
    same([timeoutWait.tone, timeoutWait.statusChip, timeoutWait.title], ["warning", "Timed out", "CI (prod)"],
        "Web handles nested parens and deadline timeout warning");
    const lateStep = autoContext.parseAutomatedNotice('(Automated: the step you scheduled for 19:00 is due: Check run 32.)\n\n(Delivered late: Cantrip wasn\'t running at 19:00.)');
    same([lateStep.kind, lateStep.tone, lateStep.statusChip], ["scheduledStep", "warning", "Late · 19:00"],
        "Web parses late scheduled step");
    same(autoContext.parseAutomatedNotice("Can we make (Automated: your wait) smaller?"), null,
        "Web does not hijack normal user messages mentioning Automated mid-sentence");
    same(autoContext.parseAutomatedNotice("(Automated: unclosed"), null,
        "Web ignores unclosed automated prefix");

    // Context checkpoints in a reply: the page's own splitter on the cases every client runs, and its row.
    const replyContext = vm.createContext({
        document: { createElement: tag => Object.assign(makeNode(tag), { style: {} }) },
        remember: (details, key) => Object.assign(details, { key, open: false }),
        statusIcon: state => Object.assign(makeNode("icon"), { state }),
        appendProse: (parent, text) => parent.append(Object.assign(makeNode("p"), { textContent: text })),
    });
    vm.runInContext(swiftUnescape(webAppPart("webAppReplyCheckpointScript")), replyContext);
    const replyCases = JSON.parse(readFileSync(`${root}Specs/turn-events/reply-checkpoints.v1.json`, "utf8")).cases;
    expect(replyCases.length > 0, "the shared checkpoint cases load");
    for (const { name, reply, streaming, after, pieces } of replyCases) {
        same(replyContext.replyCheckpointPieces(reply, streaming, after), pieces, `Web splits the shared checkpoint case ${name}`);
    }
    const replyHost = makeNode("div");
    replyContext.appendReplyProse(replyHost, "Before.\n\n```cantrip-checkpoint\nGoal: ship\n```\n\nAfter.", "m1");
    same(replyHost.children.map(child => child.className === "disclosure reply-checkpoint" ? [child.key, child.open, collectText(child).replace(/\s+/g, " ").trim()] : child.textContent),
        ["Before.", ["checkpoint:m1:1", false, "Checkpoint, part 1 Goal: ship"], "After."],
        "Web shows a checkpoint as one collapsed row between the reply's text");

    // Turn checkpoints diff pill, syntax highlighting, and inline review prompt batching (Web RemoteWebApp+Checkpoints).
    const ckptContext = vm.createContext({
        document: {
            createElement: makeNode,
            createTextNode: text => ({ textContent: text }),
            getElementById: () => null,
            body: makeNode("body"),
        },
        $: () => null,
        api: async () => ({}),
        setTimeout,
    });
    vm.runInContext(swiftUnescape(webAppPart("webAppCheckpointScript")), ckptContext);
    const pill = ckptContext.renderWebCheckpointPill(
        { id: "tab-1" },
        { checkpointID: "ckpt-1", fileCount: 3, additions: 42, deletions: 7, kind: "turn" }
    );
    const pillText = collectText(pill);
    expect(pillText.includes("3 files") && pillText.includes("+42") && pillText.includes("−7"),
        "Web checkpoint pill renders file count and +/- counts");
    const codeHost = makeNode("span");
    ckptContext.appendSyntaxHighlightedCode(codeHost, 'let x = "hi" // note', "Demo.swift");
    same(collectText(codeHost).replace(/\s+/g, " ").trim(), 'let x = "hi" // note',
        "Web syntax highlighter preserves exact text via safe DOM nodes");
    expect(codeHost.children.some(c => c.className === "syn-kw" && c.textContent === "let"),
        "Web syntax highlighter tags Swift keywords");
    expect(codeHost.children.some(c => c.className === "syn-str" && c.textContent === '"hi"'),
        "Web syntax highlighter tags quoted strings");
    expect(codeHost.children.some(c => c.className === "syn-com" && c.textContent === "// note"),
        "Web syntax highlighter tags comments");
    const batched = ckptContext.formatWebInlineDiffReviewPrompt([
        { filePath: "Sources/B.swift", lineNumber: 20, hunkHeader: "@@ -19,2 +19,3 @@", hunkSnippet: "+return x", note: "Guard nil" },
        { filePath: "Sources/A.swift", lineNumber: 5, hunkHeader: "@@ -4,1 +4,2 @@", hunkSnippet: "+let a = 1", note: "Use let" },
    ]);
    expect(batched.includes("1. `Sources/A.swift:5` — Use let") && batched.includes("2. `Sources/B.swift:20` — Guard nil") && batched.includes("```diff"),
        "Web inline review comment batcher sorts by file:line and embeds diff hunks");

    // Transparent Web thinking mascot indicator & Private Local isolation (runs deterministically on CI + local).
    const fullHTML = swiftUnescape(expandTemplateInterpolations(
        swift.slice(swift.indexOf('static let webAppTemplate = """') + 'static let webAppTemplate = """'.length,
                    swift.indexOf('\n    """', swift.indexOf('static let webAppTemplate = """')))
    ));
    expect(!fullHTML.includes("brain-indicator"), "Web Remote template has no legacy brain-indicator remnants");
    const vectorCalls = [];
    const clearCalls = [];
    const drawImageCalls = [];
    const makeCanvasNode = tag => {
        const n = makeNode(tag);
        n.width = 0;
        n.height = 0;
        n.getContext = kind => kind !== "2d" ? null : ({
            setTransform() {},
            clearRect(x, y, w, h) { clearCalls.push([x, y, w, h]); },
            save() {},
            restore() {},
            scale() {},
            translate() {},
            beginPath() {},
            moveTo() {},
            lineTo() {},
            closePath() {},
            fill() {},
            drawImage(img, x, y, w, h) { drawImageCalls.push({ img, x, y, w, h }); },
        });
        return n;
    };
    const mascotCtx = vm.createContext({
        devicePixelRatio: 2,
        mascotThinkingReady: true,
        personalEnabled: true,
        personalState: { pack: null },
        hostMascotProfile: { activeMascotID: "custom-crimson" },
        hostMascotActivePack: { id: "custom-crimson", builtIn: false, kind: "vector" },
        paintVectorMascot(_ctx, pack, pose, pixels, showsBackground) {
            vectorCalls.push({ pack, pose, pixels, showsBackground });
        },
        document: {
            createElement: makeCanvasNode,
            querySelectorAll: () => [],
        },
    });
    vm.runInContext(templateSlice("    function thinkingMascotIndicator(", "    function setText("), mascotCtx);
    vm.runInContext(templateSlice("    function paintThinkingMascot(", "    async function loadPersonalMascot("), mascotCtx);
    const normalCanvas = mascotCtx.thinkingMascotIndicator(false);
    same(normalCanvas.tagName, "canvas", "Web thinking indicator renders a canvas element");
    same(normalCanvas.className, "mascot-thinking-indicator", "Web thinking indicator uses mascot-thinking-indicator class");
    same(normalCanvas.attributes["aria-hidden"], "true", "Web thinking indicator is decorative aria-hidden=true");
    same(normalCanvas.dataset.localPrivate, "false", "Normal tab thinking mascot marks localPrivate=false");
    expect(clearCalls.length >= 1 && clearCalls[0][2] === 36 && clearCalls[0][3] === 36, "Web thinking mascot clears canvas transparently at HiDPI size");
    same(vectorCalls[0].showsBackground, false, "Web thinking mascot renders with showsBackground=false (transparent)");
    same(vectorCalls[0].pack?.id, "custom-crimson", "Normal tab uses active custom host mascot pack");

    const privCanvas = mascotCtx.thinkingMascotIndicator(true);
    same(privCanvas.dataset.localPrivate, "true", "Private Local thinking mascot marks localPrivate=true");
    same(vectorCalls[1].showsBackground, false, "Private Local thinking mascot also renders transparently");
    same(vectorCalls[1].pack, null, "Private Local thinking mascot never leaks custom host mascot pack");

    // Web cacheSession delta stitching: empty delta with deltaAnchorID, unstitchable delta recovery, and stale-seq rejection.
    const cacheCtx = vm.createContext({
        sidebarLayout: false,
        selected: "tab-1",
        historyCache: new Map(),
        expandedHistory: new Set(),
        historyPaused: new Map(),
        forceFullResync: new Set(),
        unreconciledSSEMessages: new Map(),
        initialHistoryGroups: 11,
        maximumShownMessages: 150,
        historySuffix: (msgs, _g) => msgs,
    });
    vm.runInContext(templateSlice("    function isHiddenProtocolFenceInfo(", "    function canAutomaticallyLoadHistory("), cacheCtx);
    vm.runInContext(templateSlice("    function cacheSession(", "    function scheduleRefresh("), cacheCtx);
    const baseSess = {
        id: "tab-1", historyStartID: "u1", hasOlderMessages: false, supportsPagedHistory: true,
        supportsSeqSync: true, latestSeq: 42, historyRevision: "r1",
        messages: [{ id: "u1", role: "user", text: "Hi" }, { id: "a1", role: "assistant", text: "Hello" }],
    };
    cacheCtx.cacheSession(baseSess);
    const afterEmptyWithAnchor = cacheCtx.cacheSession({
        ...baseSess, isDelta: true, afterSeq: 42, deltaAnchorID: "a1", previousMessageID: "a1",
        historyRevision: "r2", messages: [],
    });
    same(afterEmptyWithAnchor.messages.map(m => m.id), ["u1", "a1"],
        "Web cacheSession preserves latest response on empty delta even when deltaAnchorID is set");
    const afterStaleSeq = cacheCtx.cacheSession({
        ...baseSess, latestSeq: 30, historyRevision: "r0",
        messages: [{ id: "u1", role: "user", text: "Hi" }],
    });
    same(afterStaleSeq.messages.map(m => m.id), ["u1", "a1"],
        "Web cacheSession rejects stale lower-seq snapshot");
    const afterUnstitchable = cacheCtx.cacheSession({
        ...baseSess, isDelta: true, afterSeq: 42, latestSeq: 55,
        deltaAnchorID: "a2", previousMessageID: "u2", historyRevision: "r3",
        messages: [{ id: "a2", role: "assistant", text: "Orphan" }],
    });
    same(afterUnstitchable.messages.map(m => m.id), ["u1", "a1"],
        "Web cacheSession preserves prior transcript on unstitchable delta");
    same(afterUnstitchable.latestSeq, 42,
        "Web cacheSession preserves prior latestSeq on unstitchable delta");
    same(cacheCtx.forceFullResync.has("tab-1"), true,
        "Web cacheSession schedules full resync after unstitchable delta");

    // Web mid-stream protocol/card fence suppression + shorter post-strip card reconciliation across queued turns.
    same(
        cacheCtx.stripHiddenProtocolFences("Queuing Option A.\n\n```cantrip-delegate\n{\"tabID\":\"abc\"}", true),
        "Queuing Option A.",
        "Web hides unclosed streaming cantrip-delegate fence"
    );
    same(
        cacheCtx.stripHiddenProtocolFences("Forecast:\n\n```swift\nlet x = 1\n```\n\n```weather\n{\"place\":\"SF\"}\n```\n\n```card\n{\"title\":\"Card\"}\n```", false),
        "Forecast:\n\n```swift\nlet x = 1\n```",
        "Web strips weather/card fences while preserving user swift code fences"
    );
    same(
        cacheCtx.stripHiddenProtocolFences("Working\n\n```json cantrip", true),
        "Working",
        "Web trims partial opening protocol fence line while streaming"
    );
    // Simulate SSE streaming raw cantrip-delegate into a1, then queued a2 starting, then shorter finalized delta arriving.
    const streamedWithRaw = {
        ...baseSess, latestSeq: 50, isStreaming: true,
        messages: [
            { id: "u1", role: "user", text: "Option A" },
            { id: "a1", role: "assistant", text: "Queuing.\n\n```cantrip-delegate\n{\"tabID\":\"abc\"}\n```" },
            { id: "a2", role: "assistant", text: "Queued reply" },
        ],
    };
    cacheCtx.cacheSession(streamedWithRaw, false);
    cacheCtx.markUnreconciledSSE("tab-1", "a1");
    cacheCtx.markUnreconciledSSE("tab-1", "a2");
    const finalizedLowerSeq = cacheCtx.cacheSession({
        ...streamedWithRaw, isDelta: true, latestSeq: 48, deltaAnchorID: "a1", previousMessageID: "u1",
        historyRevision: "r4",
        messages: [
            { id: "a1", role: "assistant", text: "Queuing.", delegations: [{ id: "d1", tabTitle: "Cantrip", status: "queued" }] },
            { id: "a2", role: "assistant", text: "Queued reply" },
        ],
    });
    const reconciledWebA1 = finalizedLowerSeq.messages.find(m => m.id === "a1");
    same(reconciledWebA1?.text, "Queuing.", "Web cacheSession accepts shorter post-strip finalized text even with lower seq");
    same(reconciledWebA1?.delegations?.length, 1, "Web cacheSession attaches finalized delegations on reconciled message");
    same(cacheCtx.unreconciledSSEMessages.get("tab-1")?.has("a1"), false, "Web clears reconciled non-tail message a1");
    same(cacheCtx.unreconciledSSEMessages.get("tab-1")?.has("a2"), true, "Web keeps still-streaming tail a2 marked until turn completes");

    // Web settleConversationPosition must never overwrite followOutput back to true after a mid-render upward gesture.
    const rAFQueue = [];
    const scrollRoot = { scrollTop: 900, scrollHeight: 1500, clientHeight: 600 };
    const settleCtx = vm.createContext({
        document: {
            scrollingElement: scrollRoot,
            documentElement: scrollRoot,
            querySelector: () => null,
        },
        $: () => ({ querySelectorAll: () => [] }),
        innerHeight: 600,
        followOutput: true,
        suppressScroll: true,
        requestAnimationFrame: cb => rAFQueue.push(cb),
        addEventListener: () => {},
        loadOlderMessages: () => {},
    });
    vm.runInContext(templateSlice("    let historyScrollIntent=", "    const revalidatedReads="), settleCtx);
    const settlePromise = settleCtx.settleConversationPosition(null, 1500, true, 0);
    // Simulate user scrolling upward before rAF finishes settling!
    settleCtx.historyGesture(true);
    same(settleCtx.followOutput, false, "Upward gesture disengages followOutput immediately");
    while (rAFQueue.length) rAFQueue.shift()();
    same(settleCtx.followOutput, false, "settleConversationPosition must never re-enable followOutput after user scrolled up");
    same(scrollRoot.scrollTop, 900, "settleConversationPosition must not yank scrollTop down after user scrolled up");
    void settlePromise;
}

// Drive the real SSE handler with a mounted reply and a deterministic display clock.
{
    let now = 0, redraws = 0, scrolls = 0, refreshes = 0;
    const frames = new Map(), motion = { matches: false, addEventListener(_, cb) { this.change = cb; } };
    function body(text = "") {
        const node = {
            isConnected: true, childNodes: [], querySelector: () => null,
            get lastChild() { return this.childNodes.at(-1); },
            append(...items) {
                for (const item of items) {
                    item.parentElement = this;
                    item.remove = () => this.childNodes.splice(this.childNodes.indexOf(item), 1);
                    this.childNodes.push(item);
                }
            },
            closest: () => null,
        };
        if (text) node.append({ data: text, contains(t) { return t === this; }, isEqualNode(t) { return t.data === this.data; } });
        return node;
    }
    const historyCache = new Map([["s", { id: "s", messages: [] }]]);
    const context = vm.createContext({
        selected: "s", historyCache, performance: { now: () => now }, matchMedia: () => motion,
        document: { createElement: () => body(), documentElement: { scrollHeight: 100 } },
        requestAnimationFrame(cb) { frames.set(cb, cb); return cb; },
        cancelAnimationFrame: cb => frames.delete(cb), markUnreconciledSSE() {}, refresh() { refreshes++; },
        followOutput: false, touchScrolling: false, suppressScroll: false, positionConversation() { scrolls++; },
        render(session) { redraws++; context.mounted = body(session.messages.at(-1).text); }
    });
    vm.runInContext(swiftUnescape(webAppPart("webAppStreamingScript")), context);
    vm.runInContext(templateSlice("    let sseAbort=", "    function syncWebSSE("), context);
    const delta = (offset, value) => context.applyWebSSEEvent("s", "textDelta", { sessionID: "s", messageID: "a", offset, delta: value });
    const tick = t => {
        now = t;
        const callbacks = [...frames.values()];
        frames.clear();
        for (const cb of callbacks) cb();
    };
    const prefix = "Hi 🇨🇦", burst = " 👨‍👩‍👧‍👦 e\u0301 hello there and welcome", target = prefix + burst;
    delta(0, prefix);
    same(context.mounted.lastChild.data, prefix, "First text renders without a frame");
    vm.runInContext(`liveWebReply={body:mounted,id:"a",sessionID:"s",window:90,deadline:0,lastPaint:0,lastParse:0,
        draw(parent,message){parent.append({...mounted.lastChild,data:message.text})}}`, context);
    delta(4, burst);
    delta(4, burst);
    same(historyCache.get("s").messages[0].text, target, "Canonical Unicode offsets ignore reconnect duplicates before paint");
    same(frames.size, 1, "A replay cannot schedule a second display clock");
    tick(85);
    const intermediate = context.mounted.lastChild.data;
    expect(intermediate.length > prefix.length && intermediate.length < target.length && target.startsWith(intermediate),
        "A burst produces an intermediate prefix");
    same(new Intl.Segmenter().segment(target).containing(intermediate.length).index, intermediate.length,
        "Reveal stops at an extended grapheme boundary");
    tick(121); tick(155); tick(190);
    same(context.mounted.lastChild.data, target, "Paced tail drains when the stream stalls");
    same([redraws, scrolls, frames.size], [1, 0, 0], "No transcript rebuild, parked-reader scroll or idle clock");
    const count = Array.from(new Intl.Segmenter().segment(target)).length;
    delta(count + 1, "missing");
    same(refreshes, 1, "A gap requests canonical reconciliation");
    delta(count - 2, "me back again");
    motion.matches = true;
    motion.change();
    same(context.mounted.lastChild.data, target + " back again", "Reduce Motion flushes an overlapping append immediately");
    delta(count + 11, "!");
    context.stopWebSSE();
    same([context.mounted.lastChild.data, frames.size], [target + " back again!", 0], "Disconnect commits pending text and cancels its frame");
}

// A question opening on the tab that's on screen (or still pending after an SSE reconnect) arrives only as
// that tab's pendingInputCount in `sessionsStatus`: the tab must be fetched now so the prompt shows,
// not at the 45 s heartbeat or the next tab switch (CrazyGame tab, 2026-12-19).
{
    const historyCache = new Map([["open", { id: "open", pendingInputs: [], messages: [] }]]);
    let refreshes = 0, rendered = null;
    const context = vm.createContext({
        historyCache, selected: "open",
        sessionItems: [
            { id: "open", isStreaming: true, queuedCount: 0, pendingInputCount: 0, historyRevision: "r1", status: "Working" },
            { id: "other", isStreaming: false, queuedCount: 0, pendingInputCount: 0, historyRevision: "o1", status: null },
        ],
        refresh: () => { refreshes++; }, renderSessions: next => { rendered = next; },
    });
    vm.runInContext(templateSlice("    function applyWebSSEEvent(", "    function syncWebSSE("), context);
    const status = (open, other = 0) => context.applyWebSSEEvent("open", "sessionsStatus", { sessions: [
        { id: "open", isStreaming: true, queuedCount: 0, pendingInputCount: open, historyRevision: `r${open + 2}`, status: "Waiting for your input" },
        { id: "other", isStreaming: false, queuedCount: 0, pendingInputCount: other, historyRevision: "o1" },
    ] });
    status(1);
    same(refreshes, 1, "A prompt opening on the open tab fetches the tab right away");
    same(rendered?.find(s => s.id === "open")?.pendingInputCount, 1, "The tab list shows the open tab needs input");
    status(1);
    same(refreshes, 2, "Still missing after a reconnect's first sessionsStatus: fetch again");
    historyCache.set("open", { id: "open", pendingInputs: [{ id: "q", kind: "question" }], messages: [] });
    status(1);
    same(refreshes, 2, "Once the prompt is shown, status updates don't refetch");
    status(1, 1);
    same(refreshes, 2, "A prompt on another tab only updates the list");
    status(0, 1);
    same(refreshes, 3, "A prompt answered elsewhere is cleared from the open tab right away");
}

// Checks running (checksRunning/checksDetail): a child tab's merge gates and the parent it holds list under
// Active with their own state; Working and Needs input outrank it, it outranks a wait; older Macs stay idle.
{
    const checks = vm.createContext({ selected: null, console });
    vm.runInContext(templateSlice("    // Checks running (checksRunning)", "    function renderWaitingBanner("), checks);
    vm.runInContext(templateSlice("    function isActiveSession(", "\n"), checks);
    const parent = { id: "p", childMergeHold: true, checksRunning: true, checksDetail: "Child tab “Collapse” · Merging · running checks (iOS launch gate)" };
    const child = { id: "c", parentID: "p", checksRunning: true, checksDetail: "Merging · running checks (iOS launch gate)" };
    checks.items = [{ id: "idle" }, parent, child, { id: "legacy", childMergeHold: true },
        { id: "both", checksRunning: true, isWaiting: true, activeWaitCount: 1 }, { id: "work", isStreaming: true, checksRunning: true }];
    same(vm.runInContext("items.filter(isActiveSession).map(i=>i.id)", checks), ["p", "c", "both", "work"],
        "tabs running checks sort under Active; an older Mac's merging parent doesn't change");
    same(vm.runInContext("items.map(i=>isSessionChecking(i))", checks), [false, true, true, false, true, false],
        "Working outranks Checks running");
    same(vm.runInContext("isSessionWaiting(items[4])", checks), false, "Checks running outranks a wait");
    same(vm.runInContext("isSessionWaiting({id:'w',isWaiting:true,activeWaitCount:1})", checks), true, "a wait alone still shows as waiting");
    same(vm.runInContext("checksText(items[2])+' | '+checksText({checksRunning:true})", checks),
        "Merging · running checks (iOS launch gate) | Checks running", "the Mac's line, else the label");
}

// A cluster (webAppClusterScript): the page goes on with the device that takes over, against two devices that
// answer as told. Same rules as cluster-app.test.ts and CantripClusterFollowerTests.
{
    const make = vm.runInNewContext(`(${swiftUnescape(webAppPart("webAppClusterScript")).match(/function clusterFollower\(d\)\{[\s\S]*?\n    \}?.*get saved\(\)\{return saved\}\}\}/)[0]})`,
        { URL, TextEncoder, AbortSignal, setTimeout, btoa, atob, console, Date, Promise, Map, Set, TypeError, Error, Object, Uint8Array });
    const homeURL = "https://desk-a.example.ts.net", nextURL = "https://desk-b.example.ts.net";
    const deviceKeys = {};
    for (const id of ["desk-a", "desk-b", "desk-c"]) {
        const pair = await crypto.subtle.generateKey({ name: "Ed25519" }, true, ["sign", "verify"]);
        deviceKeys[id] = { pair, publicKey: Buffer.from(await crypto.subtle.exportKey("raw", pair.publicKey)).toString("base64") };
    }
    const grant = async (id, signer, epoch) => {
        const g = { deviceId: id, publicKey: deviceKeys[id].publicKey, roles: ["runner", "coordinator"], epoch, signerId: signer };
        const text = `cantrip-cluster/role-grant/v1\ncluster=c\ndevice=${id}\nkey=${g.publicKey}\nroles=coordinator,runner\nepoch=${epoch}\nsigner=${signer}`;
        return { grant: { ...g, signature: Buffer.from(await crypto.subtle.sign("Ed25519", deviceKeys[signer].pair.privateKey, Buffer.from(text))).toString("base64") } };
    };
    function world({ member = nextURL, clients = true, may = ["desk-a", "desk-b"], proof = [] } = {}) {
        const w = { cluster: "c", knows: null, token: "pairing-token", stored: null, moves: [], seen: [], lose: null, refuses: {},
            devices: { "desk-a": { url: homeURL, up: true, epoch: 1, leader: "desk-a", leads: true }, "desk-b": { url: member, up: true, epoch: 1, leader: "desk-a", leads: false } } };
        w.takeOver = () => { w.devices["desk-a"].up = false; Object.assign(w.devices["desk-b"], { epoch: 2, leader: "desk-b", leads: true }); };
        const reply = (status, body, headers = {}) => new Response(JSON.stringify(body), { status, headers });
        w.fetch = async (target, options = {}) => {
            const url = new URL(target, homeURL), id = Object.keys(w.devices).find(k => new URL(w.devices[k].url).origin === url.origin), d = w.devices[id];
            if (!d?.up) throw new TypeError("Failed to fetch");
            const bearer = (options.headers?.Authorization || "").replace("Bearer ", ""), body = options.body ? JSON.parse(options.body) : {}, method = options.method || "GET";
            w.seen.push({ id, method, path: url.pathname, bearer });
            if (w.lose === `${method} ${url.pathname}`) { w.lose = null; w.takeOver(); throw new TypeError("Failed to fetch"); }
            if (url.pathname.startsWith("/api/v1/clients") && !clients) return reply(404, { error: "none" });
            if (url.pathname.endsWith("/challenge")) return reply(200, { cluster: w.cluster, member: id, challenge: "1.a.b" });
            if (url.pathname === "/api/v1/clients") {
                const signed = `cantrip-cluster/client-enroll/v1\ncluster=${w.cluster}\nmember=${id}\nname=${body.name}\nkind=browser\nkey=${body.publicKey}\nchallenge=1.a.b`;
                w.key = await crypto.subtle.importKey("raw", Buffer.from(body.publicKey, "base64"), { name: "ECDSA", namedCurve: "P-256" }, false, ["verify"]);
                if (bearer !== w.token || !await verified(w.key, body.signature, signed)) return reply(401, { error: "no" });
                return reply(200, { client: "app:1", cluster: w.cluster, member: id, main: true });
            }
            if (url.pathname.endsWith("/session")) {
                if (w.refuses[id]) return reply(401, { error: "Refused.", code: w.refuses[id] });
                if (!await verified(w.key, body.signature, `cantrip-cluster/client-session/v1\ncluster=${w.cluster}\nmember=${id}\nclient=app:1\nchallenge=1.a.b`)) return reply(401, { error: "no", code: "bad-signature" });
                return reply(200, { pass: `pass-${id}`, seconds: 3600, epoch: d.epoch, leader: d.leader, leads: d.leads, digest: "d",
                    ...(d.leads ? { proof: d.proof ?? proof, knows: w.knows ?? { epoch: 5, revoked: [], keys: Object.fromEntries((d.may ?? may).map(x => [x, deviceKeys[x].publicKey])) } } : {}),
                    members: Object.entries(w.devices).map(([k, x]) => ({ id: k, name: k, url: x.url, direct: [] })) });
            }
            if (bearer !== `pass-${id}` && !(bearer === w.token && id === "desk-a")) return reply(401, { error: "Not paired." });
            return reply(200, { by: id }, bearer === w.token ? {} : { "X-Cantrip-Coordinator": `${d.epoch};${d.leader};d` });
        };
        w.open = () => make({ home: homeURL, fetch: w.fetch, crypto, token: () => w.token, name: "Safari\non Mac", settle: 20,
            load: async () => w.stored, save: async value => { w.stored = value && { ...value, members: [...value.members] }; }, moved: name => w.moves.push(name) });
        w.count = (id, method, path) => w.seen.filter(x => x.id === id && x.method === method && x.path === path).length;
        return w;
    }
    const verified = (key, signature, text) => crypto.subtle.verify({ name: "ECDSA", hash: "SHA-256" }, key, Buffer.from(signature, "base64"), new TextEncoder().encode(text));
    const auth = { headers: { Authorization: "Bearer pairing-token" } }, post = { method: "POST", ...auth, body: "{}" }, tabs = "/api/v1/sessions";
    const by = async (page, options = auth) => (await (await page.request(tabs, options)).json()).by;
    const fails = async work => { try { await work(); return false; } catch { return true; } };
    async function paired(w) { const page = w.open(); await by(page); page.offered(true); await page.settled(); return page; }

    let w = world(), page = w.open();
    await by(page); page.offered(false); await page.settled(); await by(page);
    same([w.seen.length, w.seen.every(x => x.path === tabs && x.bearer === w.token)], [2, true], "a single device gets no extra request");

    w = world(); page = await paired(w);
    same([w.stored?.main, w.stored?.key?.extractable, page.device()], [true, false, null], "the page keeps a key that can't be read out");
    w.devices["desk-a"].up = false;
    expect(await fails(() => by(page)), "nobody coordinates yet");
    w.takeOver();
    same([await by(page), page.device(), w.stored.epoch, w.moves], ["desk-b", "desk-b", 2, ["desk-b"]], "one read reaches the next device");
    w.devices["desk-a"].up = true; w.devices["desk-b"].up = false;
    expect(await fails(() => by(page)), "it doesn't go back to a device with an older epoch");
    same(w.stored.at, "desk-b", "and stays with the newer one");
    w.devices["desk-b"].up = true;
    same([await by(page), await by(w.open())], ["desk-b", "desk-b"], "also when the page is opened again");
    expect(!w.seen.some(x => x.id === "desk-b" && x.bearer === w.token), "the pairing token never reaches another device");

    w = world(); page = await paired(w); w.lose = `POST ${tabs}`;
    expect(await fails(() => page.request(tabs, post)), "a change whose answer was lost fails");
    same([w.count("desk-b", "POST", tabs), await by(page), w.count("desk-b", "POST", tabs)], [0, "desk-b", 0], "and isn't made again on the next device");

    w = world(); page = await paired(w);
    Object.assign(w.devices["desk-a"], { epoch: 2, leader: "desk-b", leads: false }); Object.assign(w.devices["desk-b"], { epoch: 2, leader: "desk-b", leads: true });
    await by(page); await page.settled();
    same(page.device(), "desk-b", "it moves when the device in use names another coordinator");

    w = world({ member: "http://desk-b.example" }); page = await paired(w); w.takeOver();
    expect(await fails(() => by(page)), "no address without encryption is used");
    expect(!w.seen.some(x => x.id === "desk-b"), "not even asked");

    for (const [why, proof, follows] of [["nothing shown", [], false], ["a grant from before", [await grant("desk-b", "desk-a", 4)], false], ["its own word", [await grant("desk-b", "desk-b", 5)], false],
        ["a grant for another device", [await grant("desk-c", "desk-a", 5)], false], ["the coordinator's grant", [await grant("desk-b", "desk-a", 5)], true],
        ["a grant by the one before it", [await grant("desk-c", "desk-a", 5), await grant("desk-b", "desk-c", 6)], true]]) {
        w = world({ may: ["desk-a"] }); page = await paired(w); w.takeOver(); Object.assign(w.devices["desk-b"], { may: ["desk-b"], proof, epoch: Number.MAX_SAFE_INTEGER });
        const answer = await by(page).catch(() => "nobody");
        same([answer, w.stored.at], follows ? ["desk-b", "desk-b"] : ["nobody", "desk-a"], `a device the page wasn't told of: ${why}`);
    }

    // The cases that the hosts and the other apps judge too.
    const shared = JSON.parse(readFileSync(new URL("../Fixtures/cluster/grants.json", import.meta.url), "utf8"));
    for (const c of shared.cases) {
        w = world(); w.cluster = shared.clusterId; w.knows = { epoch: c.since, revoked: c.revoked.map(publicKey => ({ deviceId: "x", publicKey })), keys: c.trusted }; page = await paired(w);
        w.knows = null; w.takeOver(); w.devices["desk-b"].proof = c.proof;
        same([await by(page).catch(() => "nobody"), c.why], [c.may ? "desk-b" : "nobody", c.why], `the shared grants: ${c.why}`);
    }
    // Named by the coordinator, and removed since.
    w = world(); w.knows = { epoch: 5, revoked: [{ deviceId: "desk-b", publicKey: deviceKeys["desk-b"].publicKey }], keys: Object.fromEntries(["desk-a", "desk-b"].map(id => [id, deviceKeys[id].publicKey])) };
    page = await paired(w); w.takeOver();
    expect(await fails(() => by(page)), "a removed device isn't believed though the page knew its key");

    w = world(); page = await paired(w); w.refuses["desk-a"] = "revoked";
    const again = w.open();
    same([await by(again), w.stored, w.seen.at(-1).bearer], ["desk-a", null, w.token], "a removed page is back to its token on the device it paired with");
    again.offered(true); await again.settled();
    same([w.stored, w.count("desk-a", "POST", "/api/v1/clients")], [null, 1], "and doesn't enrol again by itself");
}

// Stacked child tabs in the browser Remote: banner, card pill, sidebar badge, and lost-base actions.
{
    const make = tag => ({ tag, children: [], dataset: {}, attributes: {}, className: "", textContent: "", title: "", open: false,
        setAttribute(name, value) { this.attributes[name] = value; },
        addEventListener() {},
        append(...nodes) { for (const n of nodes) { if (n && typeof n === "object") n.parentElement = this; this.children.push(n); } },
        querySelector(sel) { return this.all().find(n => sel.startsWith(".") && n.className.split(" ").includes(sel.slice(1))) || null; },
        all() { return this.children.flatMap(c => typeof c === "string" || !c ? [] : [c, ...c.all()]); } });
    const ctx = vm.createContext({
        document: { createElement: make, createElementNS: (_, tag) => make(tag) },
        sessionItems: [{ id: "child-b" }],
        remember: node => node,
        fillChildConversationBody() {},
        loadChildConversation() {},
        appendInline(el, text) { el.textContent = text; },
        childChip: c => Object.assign(make("span"), { textContent: c.statusLine || "" }),
        childQuestion: () => make("div"),
        childAction() {},
        openHandoffTab() {},
        openRepositoryApproval() {},
        setText(el, text) { el.textContent = text; },
    });
    vm.runInContext(
        templateSlice("    function branchGlyph()", "    // Home's Muse request:")
        + "\n" + templateSlice("    function childBanner(session)", "    async function queueAction(")
        + "\n" + templateSlice("    function childResultCard(sessionID,child,session)", "    const agentStatusText="),
        ctx
    );
    const stackedSession = {
        id: "child-b", parentID: "parent-1",
        child: { parentTitle: "Cantrip", title: "Beta consumer", stackedOnTitle: "Alpha parser", branch: "cantrip/child/beta", baseBranch: "origin/main", statusLine: "Working" }
    };
    const banner = vm.runInContext(`childBanner(${JSON.stringify(stackedSession)})`, ctx);
    const bannerText = banner.all().map(n => n.textContent).join(" ");
    expect(bannerText.includes("stacked on Alpha parser"), `web banner shows stacked on: ${bannerText}`);
    const card = vm.runInContext(`childResultCard("parent-1", ${JSON.stringify({
        id: "child-b", title: "Beta consumer", prompt: "Add beta", state: "finished", statusLine: "Held",
        summary: "WIP", branch: "cantrip/child/beta", baseBranch: "origin/main",
        stackedOnTitle: "Alpha parser", stackedBaseLost: true, actions: ["moveToBase", "discard", "open"]
    })}, { supportsChildConversation: true })`, ctx);
    const cardTexts = card.all().map(n => n.textContent);
    expect(cardTexts.includes("stacked on Alpha parser"), `web card pill shows stacked on: ${JSON.stringify(cardTexts)}`);
    expect(cardTexts.includes("Move onto origin/main"), `web lost-base offers Move onto origin/main: ${JSON.stringify(cardTexts)}`);
    expect(cardTexts.includes("Discard"), `web lost-base offers Discard: ${JSON.stringify(cardTexts)}`);
    console.log(`WEB_CLIENT_STACKED: banner="${bannerText.trim()}" cardPill="stacked on Alpha parser"`);
}

console.log(failures === 0 ? `Web slash command tests passed (${passes})` : `${failures} web slash command tests failed`);
process.exit(failures === 0 ? 0 : 1);
