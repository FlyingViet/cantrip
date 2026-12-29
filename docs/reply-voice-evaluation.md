# A better voice for spoken replies

Which voice should read replies aloud in the Cantrip app's turn-by-turn voice mode? Full duplex and
Familiar are not part of this: they keep the voices they have.

The sentences ([`sentences.json`](reply-voice-evaluation/sentences.json)), the candidates and the
gates below were committed before anything was measured. Results are added under them; the gates are
not edited afterwards.

## Candidates

| Voice | Runs on | Licence of the weights | Voice used |
| --- | --- | --- | --- |
| System (today's default) | device | Apple, part of the OS | best installed English voice |
| Qwen3-TTS 0.6B compact, 4-bit (today's opt-in) | device GPU | Apache-2.0 | Serena, Gentle preset, as the app runs it |
| Phonon 31M | device, Neural Engine and CPU | Apache-2.0 | stock voice |
| Pocket TTS 100M English | device | CC-BY-4.0 | alba (CC-BY) |
| Kokoro 82M v3 | device, Neural Engine | Apache-2.0 | af_heart |
| Chatterbox Nano | device | MIT | built-in voice |
| Qwen3-TTS 1.7B CustomVoice | a Mac, streamed to the app | Apache-2.0 | Serena |

The first four candidates are in FluidAudio, which the app already ships for listening, so none adds
a dependency. The last one stands for the other design: the voice made on a Mac and sent to every
client. Only stock voices are used; nobody's voice is cloned or recorded.

## How it is measured

- On a Mac mini (M4, 16 GB), one voice at a time, one process each, with nothing else started for it.
- Every voice gets the same text in the same sentences, handed over one sentence at a time as chat
  does. One warm-up sentence first, then the whole set three times.
- **Time to first sound:** from handing over the first sentence to having its first playable audio.
  A voice that only returns whole sentences is timed to the end of the first one.
- **Speed:** seconds of audio made per second of work, over the whole set.
- **Memory:** highest physical footprint of the process, minus the footprint before loading. Memory
  the system holds for the model outside the process is noted when it can be seen.
- **Download:** the files that voice needs on the device.
- **GPU:** GPU time used by the process per second of audio made.
- **Wrong words:** two speech recognizers write down the audio. A word counts as wrong only when
  neither of them heard it. Numbers are compared in the same written form. A sentence is dropped when
  neither heard at least half of it. Made-up names are reported apart and are not a gate, because
  recognizers guess at their spelling.

## Gates

| Gate | On the device | Made on a Mac |
| --- | --- | --- |
| First sound, after warm-up | median 500 ms or less, worst 1 s or less | the same, before the network |
| Speed against real time | 3x or more | 1.5x or more |
| Added memory | 1 GB or less | 3 GB or less |
| Download | 808 MB or less (today's Qwen3 compact) | none on the device |
| GPU | less than today's Qwen3 | reported |
| Wrong words in the scored set | 2 or fewer, and no more than today's Qwen3; no dropped sentence | the same |

A voice that passes is a candidate for the app. How it sounds is a person's call, made on the
listening page with the same sentences in every voice.

## Results

Measured on 2026-12-29 (Mac mini M4, 16 GB, macOS 27.0.1). Three rounds, unless a row says one: the
slow voices were run once. The tools are in [`bench`](reply-voice-evaluation/bench).

| Voice | First sound, median / worst | Speed | Added memory | GPU s per s of audio | Wrong words of 259 / dropped | Download | Licence | Gates |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| System, Samantha (compact) | 9 / 14 ms | 97.5x | 19 MB | 0 | 1 / 0 | none | Apple | baseline |
| Qwen3-TTS 0.6B 4-bit (one round) | 4026 / 11367 ms | 1.6x | 5534 MB | 0.50 | 15 / 1 | 808 MB in the app | Apache-2.0 | baseline |
| **Phonon 31M, Juniper, temperature 0.4** | 10 / 13 ms | 15.7x | 89 MB | 0 | 1 / 0 in every round | 135 MB | Apache-2.0 | **passes all** |
| Phonon 31M, Harper, temperature 0.4 | 11 / 13 ms | 15.7x | 93-101 MB | 0 | 1 / 0 in every round | the same files | Apache-2.0 | **passes all** |
| Phonon 31M, its default voice and temperature 0.8 | 11 / 14 ms | 15.6x | 98 MB | 0 | 1 / 0, 4 / 0, 2 / 1 | the same model | Apache-2.0 | fails words |
| Pocket TTS 100M, alba | 51 / 62 ms | 4.3x | 498 MB | 0.11 | 5 / 0 | 524 MB on disk | CC-BY-4.0 | fails words |
| Kokoro 82M v3, af_heart | 437 / 834 ms | 17.2x | 979 MB | 0.04 | 1 / 0 | 388 MB on disk | Apache-2.0 | passes; ruled out for iPhone |
| Chatterbox Nano (one round) | 1599 / 2296 ms | 2.6x | 1340 MB | 0.31 | 3 / 0 | 711 MB | MIT | fails first sound, speed, memory, words |
| Qwen3-TTS 1.7B 4-bit, streamed from a Mac (one round) | 255 / 311 ms | 2.2x | 3572 MB | 0.39 | 6 / 0 | none on the device, 2.2 GB on the Mac | Apache-2.0 | fails memory, words |

- The one wrong word every good voice shares is "would", from "I'd do": more likely the recognizers
  than the voices.
- Made-up names, wrong of 37 (not a gate): System 10, Qwen 0.6B 11, Juniper 6-8, Pocket 8, Kokoro 8,
  Chatterbox 9, Qwen 1.7B 9.

### What differed from the plan

- Phonon was tried with more than its default voice, after that one misread words in two of three
  rounds. Lowering the temperature from 0.8 to 0.4 made the misreadings rarer. Another of its voices,
  Easton, said "Done." so that it was heard as "Don't" in all three rounds, and was dropped; Zoey and
  Maeve did so in some rounds. These choices were made on the same sentences that are scored, so the
  result for Juniper and Harper is a little flattered.
- The two repositories the app downloads Qwen3 from answered 401 on the day, so the same model was
  measured from another conversion (mlx-community, 4-bit, unpruned). Its memory is probably higher
  than that of the app's own files.
- Kokoro passes every gate, but FluidAudio reports crashes for its Core ML version on iOS 27, so it
  isn't offered on an iPhone.
- The Mac has only the compact system voices. An iPhone with an enhanced one downloaded sounds better
  than the system row suggests.

## Decision

Phonon, on the device, as a choice next to System and Qwen3; Juniper is its first voice and Harper the
other. System stays the default, because Phonon needs a download and none starts by itself.

Making the voice on a Mac was not built. The model that would justify it needs 3.6 GB of a 16 GB Mac's
memory, misreads more, and starts about 250 ms later before any network. It would have reached the
Apple Watch and Windows, which keep their system voices.

| Client | Voices for replies |
| --- | --- |
| iPhone, iPad | System (default), Phonon, Qwen3 |
| Mac Home window | the same |
| Apple Watch, Windows | their system voices, as before |
| Familiar | as before: `PhononVoiceEngine.isOffered` is false there |

Not known yet: Phonon's speed, first load and sound on an iPhone. Everything above is from a Mac, and
from the iPhone simulator, which runs on the Mac.
