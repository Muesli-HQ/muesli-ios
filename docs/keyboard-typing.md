# Keyboard typing models

The iOS keyboard works offline. Both extension targets ship the following resources. No first-launch download or model account is required.

| Resource | Role | Source |
| --- | --- | --- |
| KeyboardWords.bin | English word counts and next-word candidates | Tatoeba English sentences |
| KeyboardContext.bin | Small feed-forward context scorer | Tatoeba English sentences |
| Chime/cifg_int8.bin | Asynchronous next-word scores | Luke Steuber, Chime 2 |

The extension maps the word table and uses touch locations to rank spelling candidates. Chime runs locally when preceding text is available. The keyboard verifies the SHA-256 digest before unpacking the INT8 weights. It discards stale predictions and can keep using the smaller models when memory is constrained. Suggestions and automatic corrections can be disabled in Keyboard settings.

With Full Access, the keyboard also uses custom vocabulary and up to 300 recent dictations from the local App Group. The repository models use public data. Touch calibration and typing context stay in memory. This feature does not record a typing history.

## Sources and attribution

The two Muesli resources derive from the [English export](https://downloads.tatoeba.org/exports/per_language/eng/eng_sentences.tsv.bz2) by [Tatoeba contributors](https://tatoeba.org), [CC BY 2.0 FR](https://creativecommons.org/licenses/by/2.0/fr/). They contain derived counts and trained parameters. To regenerate them from a local export, use the same corpus for both commands. Updated exports may give different results.

```sh
python3 scripts/build-keyboard-words.py eng_sentences.tsv.bz2 MuesliKeyboard/KeyboardWords.bin
uv run --with numpy --with torch python scripts/train-keyboard-context.py eng_sentences.tsv.bz2 MuesliKeyboard/KeyboardWords.bin MuesliKeyboard/KeyboardContext.bin
```

[Chime 2](https://huggingface.co/lukeslp/chime/tree/6748042e4a817cedca6b6e87674d6cb84068e6f2) © 2026 Luke Steuber. The original weights and vocabulary are provided under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/). Keep [the license](../KeyboardResources/Chime/LICENSE.md), [source notices](../KeyboardResources/Chime/NOTICE.txt) and [contributor credits](../KeyboardResources/Chime/TATOEBA-CONTRIBUTORS.txt) with the unmodified model. Its digest is pinned in [Chime.swift](../MuesliKeyboard/Chime.swift).

```sh
shasum -a 256 KeyboardResources/Chime/cifg_int8.bin
# 55795f14a9cb11ee419e8b33bec749199811fc6fbefa1efbb89bdd6e22c39b53
```
