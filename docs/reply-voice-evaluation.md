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
