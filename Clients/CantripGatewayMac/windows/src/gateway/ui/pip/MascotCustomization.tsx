// The body of the "Customize Mascot" sheet: CantripMascotCustomizationView. A live preview, a mood
// row to try Pip's expressions, the name and the outfit ("Looks") grid. Saved on this device.
import { h, type JSX, type TargetedInputEvent } from "preact";
import { useEffect, useId, useRef, useState } from "preact/hooks";
import {
  AudioWaveform, Cog, Ear, FaceSlightlySmiling, MessageCircleQuestionMark, MessageCircleWarning, MoonStar, PenLine, Search,
  Sparkles,
} from "lucide";
import {
  DEFAULT_MASCOT_NAME, MASCOT_NAME_MAX_LENGTH, MOODS, OUTFITS, graphemes, moodTitle, outfitFor, type MascotMood,
} from "./mascot";
import { Pip } from "./Pip";
import { mascotDisplayName, mascotName, mascotOutfit, personalMascotEnabled, resetMascotName, setMascotName, setMascotOutfit, setPersonalMascotEnabled } from "./prefs";
import { personalMascot } from "../../state/privateMascot";
import {
  activeHostMascotSummary,
  deleteHostMascot,
  generateHostMascot,
  hostMascotCatalog,
  hostMascotError,
  hostMascotGenerating,
  hostMascotImporting,
  hostMascotProfile,
  importHostMascot,
  selectHostMascot,
  syncHostMascotName,
} from "../../state/hostMascot";
import "./pip.css";

type IconNode = [string, Record<string, string | number | undefined>][];

/** Lucide stand-ins for the Swift mood's `systemImage`. */
const MOOD_ICONS: Record<MascotMood, IconNode> = {
  idle: FaceSlightlySmiling, // face.smiling
  thinking: Sparkles, // sparkles
  searching: Search, // magnifyingglass
  working: Cog, // gearshape.2
  writing: PenLine, // pencil.line
  listening: Ear, // ear
  speaking: AudioWaveform, // waveform
  curious: MessageCircleQuestionMark, // questionmark.bubble
  concerned: MessageCircleWarning, // exclamationmark.bubble
  sleeping: MoonStar, // moon.zzz
};

function MoodIcon(props: { node: IconNode }): JSX.Element {
  return (
    <svg class="pip-icon" viewBox="0 0 24 24" aria-hidden="true" focusable="false">
      {props.node.map(([tag, attrs], index) => h(tag, { key: index, ...attrs }))}
    </svg>
  );
}

/** `checkmark.circle.fill` in the accent color. */
function SelectedBadge(): JSX.Element {
  return (
    <svg class="pip-check" viewBox="0 0 24 24" aria-hidden="true" focusable="false">
      <circle cx="12" cy="12" r="11" fill="currentColor" />
      <path d="m7 12.5 3.2 3.2L17 8.8" fill="none" stroke="#fff" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round" />
    </svg>
  );
}

/** Arrow keys, Home and End move the choice within a radio group, focusing the newly chosen item. */
function onRadioKeys(event: KeyboardEvent, count: number, current: number, choose: (index: number) => void): void {
  let next: number;
  switch (event.key) {
    case "ArrowRight":
    case "ArrowDown":
      next = (current + 1) % count;
      break;
    case "ArrowLeft":
    case "ArrowUp":
      next = (current - 1 + count) % count;
      break;
    case "Home":
      next = 0;
      break;
    case "End":
      next = count - 1;
      break;
    default:
      return;
  }
  event.preventDefault();
  choose(next);
  const group = event.currentTarget as HTMLElement;
  group.querySelectorAll<HTMLElement>('[role="radio"]')[next]?.focus();
}

export function MascotCustomization(props: { onDone: () => void }): JSX.Element {
  const outfit = outfitFor(mascotOutfit.value);
  const name = mascotDisplayName.value;
  const personal = personalMascot.value;
  const hostProfile = hostMascotProfile.value;
  const hostCatalog = hostMascotCatalog.value;
  const activeHostPack = activeHostMascotSummary();
  const dynamicPacks = hostCatalog.filter((p) => (!p.builtIn && p.id !== "personal") || p.id === "luma");
  const lookTitle = activeHostPack ? activeHostPack.title : (personal.pack ? "Personal mascot" : outfit.title);
  const [previewMood, setPreviewMood] = useState<MascotMood>("idle");
  const [draft, setDraftState] = useState(() => (mascotName.peek() === "" ? DEFAULT_MASCOT_NAME : mascotDisplayName.peek()));
  const [genPrompt, setGenPrompt] = useState("");
  const [genStyle, setGenStyle] = useState("auto");
  const importInputRef = useRef<HTMLInputElement>(null);
  const draftRef = useRef(draft);
  const inputRef = useRef<HTMLInputElement>(null);
  const moodsRef = useRef<HTMLDivElement>(null);
  const ids = useId();
  const nameHeading = `${ids}-name`;
  const nameNote = `${ids}-name-note`;
  const looksHeading = `${ids}-looks`;

  const setDraft = (value: string) => {
    draftRef.current = value;
    setDraftState(value);
  };

  const commitName = () => {
    const next = setMascotName(draftRef.current);
    setDraft(next);
    void syncHostMascotName(next);
  };

  // `.onDisappear(perform: commitName)`
  useEffect(() => () => {
    const next = setMascotName(draftRef.current);
    void syncHostMascotName(next);
  }, []);

  // A mouse wheel scrolls the horizontal mood row (the Mac gets this from the trackpad).
  useEffect(() => {
    const row = moodsRef.current;
    if (!row) return;
    const onWheel = (event: WheelEvent) => {
      if (event.deltaX !== 0 || event.deltaY === 0 || row.scrollWidth <= row.clientWidth) return;
      const max = row.scrollWidth - row.clientWidth;
      if ((event.deltaY < 0 && row.scrollLeft <= 0) || (event.deltaY > 0 && row.scrollLeft >= max - 1)) return;
      event.preventDefault();
      row.scrollLeft += event.deltaY;
    };
    row.addEventListener("wheel", onWheel, { passive: false });
    return () => row.removeEventListener("wheel", onWheel);
  }, []);

  const onNameInput = (event: TargetedInputEvent<HTMLInputElement>) => {
    const input = event.currentTarget;
    const characters = graphemes(input.value);
    if (characters.length > MASCOT_NAME_MAX_LENGTH) input.value = characters.slice(0, MASCOT_NAME_MAX_LENGTH).join("");
    setDraft(input.value);
  };

  const resetName = () => {
    resetMascotName();
    setDraft(DEFAULT_MASCOT_NAME);
    void syncHostMascotName(DEFAULT_MASCOT_NAME);
    inputRef.current?.focus();
  };

  const done = () => {
    commitName();
    props.onDone();
  };

  const moodIndex = MOODS.indexOf(previewMood);
  const outfitIndex = OUTFITS.indexOf(outfit);

  return (
    <div class="pip-custom">
      <div class="pip-scroll">
        <div
          class="pip-preview"
          role="img"
          aria-label={`${name} in ${lookTitle}, ${moodTitle(previewMood).toLowerCase()}`}
        >
          <Pip mood={previewMood} outfit={outfit.id} size={168} />
          <div class="pip-preview-name">{name}</div>
          <div class="pip-preview-outfit">{lookTitle}</div>
        </div>

        <div
          ref={moodsRef}
          class="pip-moods"
          role="radiogroup"
          aria-label="Preview mood"
          onKeyDown={(event) => onRadioKeys(event, MOODS.length, moodIndex, (index) => setPreviewMood(MOODS[index]))}
        >
          {MOODS.map((mood) => {
            const selected = mood === previewMood;
            return (
              <button
                key={mood}
                type="button"
                role="radio"
                aria-checked={selected}
                tabIndex={selected ? 0 : -1}
                class={`pip-mood${selected ? " is-selected" : ""}`}
                aria-label={`Preview ${moodTitle(mood).toLowerCase()}`}
                onClick={() => setPreviewMood(mood)}
              >
                <MoodIcon node={MOOD_ICONS[mood]} />
                <span>{moodTitle(mood)}</span>
              </button>
            );
          })}
        </div>

        <section class="pip-section" aria-labelledby={nameHeading}>
          <h3 class="pip-heading" id={nameHeading}>Name</h3>
          <div class="pip-name-row">
            <input
              ref={inputRef}
              class="pip-name-input"
              type="text"
              value={draft}
              placeholder={DEFAULT_MASCOT_NAME}
              aria-label="Mascot name"
              aria-describedby={nameNote}
              autocomplete="off"
              autocapitalize="words"
              spellcheck={false}
              onInput={onNameInput}
              onBlur={commitName}
              onKeyDown={(event) => {
                if (event.key === "Enter" && !event.isComposing) {
                  event.preventDefault();
                  commitName();
                }
              }}
            />
            {name !== DEFAULT_MASCOT_NAME ? (
              <button type="button" class="pip-reset" aria-label={`Reset name to ${DEFAULT_MASCOT_NAME}`} onClick={resetName}>
                Reset
              </button>
            ) : null}
          </div>
          <p class="pip-footnote" id={nameNote}>Synced across Cantrip Home, Gateway, Familiar, Web, and Apple Watch.</p>
        </section>

        <section class="pip-section">
          <h3 class="pip-heading">Create Custom Mascot</h3>
          <div class="pip-name-row">
            <input
              class="pip-name-input"
              type="text"
              value={genPrompt}
              placeholder="Describe any creature, character, object, or vibe…"
              aria-label="Describe a new mascot"
              onInput={(e) => setGenPrompt(e.currentTarget.value)}
            />
            <select
              aria-label="Mascot art style"
              value={genStyle}
              onChange={(e) => setGenStyle(e.currentTarget.value)}
            >
              <option value="auto">Any Style</option>
              <option value="editorial">Editorial</option>
              <option value="comic">Comic</option>
              <option value="anime">Anime</option>
              <option value="pixel">Pixel Art</option>
              <option value="cyberpunk">Cyberpunk</option>
              <option value="retro">Retro</option>
              <option value="geometric">Geometric</option>
              <option value="chibi">Chibi</option>
              <option value="plush">Plush</option>
              <option value="minimal">Minimal</option>
            </select>
            <button
              type="button"
              class="pip-reset"
              disabled={!genPrompt.trim() || hostMascotGenerating.value || hostMascotImporting.value}
              onClick={async () => {
                if (await generateHostMascot(genPrompt, undefined, genStyle)) setGenPrompt("");
              }}
            >
              {hostMascotGenerating.value ? "Designing…" : "Generate"}
            </button>
          </div>
          <div class="pip-name-row" style="margin-top:8px">
            <input
              ref={importInputRef}
              type="file"
              accept="image/*"
              style="display:none"
              onChange={async (e) => {
                const file = e.currentTarget.files?.[0];
                e.currentTarget.value = "";
                if (!file) return;
                const bytes = new Uint8Array(await file.arrayBuffer());
                const title = file.name.replace(/\.[^.]+$/, "") || "Custom Mascot";
                await importHostMascot(bytes, title, true);
              }}
            />
            <button
              type="button"
              class="pip-reset"
              disabled={hostMascotGenerating.value || hostMascotImporting.value}
              onClick={() => importInputRef.current?.click()}
            >
              {hostMascotImporting.value ? "Importing…" : "Import Custom Image"}
            </button>
          </div>
          {hostMascotError.value ? <p class="pip-footnote" role="status">{hostMascotError.value}</p> : null}
          <p class="pip-footnote">AI designs an original 6-expression character (or imports your own image with automatic background cutout) and hot-loads it across Cantrip, Gateway, and Apple Watch without reinstalling.</p>
        </section>

        {dynamicPacks.length > 0 ? (
          <section class="pip-section">
            <h3 class="pip-heading">Luma &amp; Host Mascots</h3>
            <div class="pip-outfits">
              {dynamicPacks.map((pack) => {
                const selected = hostProfile?.activeMascotID === pack.id;
                return (
                  <button
                    key={pack.id}
                    type="button"
                    class={`pip-outfit${selected ? " is-selected" : ""}`}
                    onClick={() => void selectHostMascot(pack.id)}
                  >
                    <Pip mood="idle" outfit="starryPlush" size={92} frameTime={1} personal={false} dynamicPack={pack} />
                    <span class="pip-outfit-title">{pack.title}</span>
                    <span class="pip-outfit-summary">{pack.summary}</span>
                    {selected ? <SelectedBadge /> : null}
                    {!pack.builtIn ? (
                      <span
                        role="button"
                        tabIndex={0}
                        class="pip-footnote"
                        onClick={(ev) => { ev.stopPropagation(); void deleteHostMascot(pack.id); }}
                      >
                        Delete
                      </span>
                    ) : null}
                  </button>
                );
              })}
            </div>
          </section>
        ) : null}

        <section class="pip-section" aria-labelledby={looksHeading}>
          <h3 class="pip-heading" id={looksHeading}>Looks</h3>
          <label class="pip-personal">
            <input type="checkbox" checked={personalMascotEnabled.value}
              onChange={(event) => {
                const on = event.currentTarget.checked;
                setPersonalMascotEnabled(on);
                void selectHostMascot(on ? "personal" : outfit.id);
              }} />
            Use this Mac's personal mascot
          </label>
          <p class="pip-footnote">Private artwork stays in memory on this paired device. Choosing a built-in look turns personal mode off.</p>
          <p class="pip-footnote" role="status">{personal.error || (personal.loading ? "Loading personal mascot…" : !personal.revision ? "No personal mascot configured on this Mac." : "")}</p>
          <div
            class="pip-outfits"
            role="radiogroup"
            aria-labelledby={looksHeading}
            onKeyDown={(event) => onRadioKeys(event, OUTFITS.length, outfitIndex, (index) => {
              setMascotOutfit(OUTFITS[index].id);
              void selectHostMascot(OUTFITS[index].id);
            })}
          >
            {OUTFITS.map((option) => {
              const selected = option.id === outfit.id && !activeHostPack;
              return (
                <button
                  key={option.id}
                  type="button"
                  role="radio"
                  aria-checked={selected}
                  tabIndex={selected ? 0 : -1}
                  class={`pip-outfit${selected ? " is-selected" : ""}`}
                  aria-labelledby={`${ids}-${option.id}-title`}
                  aria-describedby={`${ids}-${option.id}-summary`}
                  onClick={() => {
                    setMascotOutfit(option.id);
                    void selectHostMascot(option.id);
                  }}
                >
                  <Pip mood="idle" outfit={option.id} size={92} frameTime={1} personal={false} />
                  <span class="pip-outfit-title" id={`${ids}-${option.id}-title`}>{option.title}</span>
                  <span class="pip-outfit-summary" id={`${ids}-${option.id}-summary`}>{option.summary}</span>
                  {selected ? <SelectedBadge /> : null}
                </button>
              );
            })}
          </div>
          <p class="pip-footnote">Your choice is saved on this device and shows in Cantrip Home.</p>
        </section>
      </div>

      <div class="pip-footer">
        <button type="button" class="pip-done" onClick={done}>Done</button>
      </div>
    </div>
  );
}
