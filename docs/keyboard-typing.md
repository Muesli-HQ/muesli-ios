# Keyboard typing models

The iOS keyboard works offline. Both extension targets ship the following resources. No first-launch download or model account is required.

| Resource | Role | Source |
| --- | --- | --- |
| KeyboardWords.bin | English word counts and next-word candidates | Tatoeba English sentences |
| KeyboardContext.bin | Small feed-forward context scorer | Tatoeba English sentences |
| KeyboardCorrectionConfidence.swift | Decision on additional spelling repairs | Aalto ITE English |
| Chime/cifg_int8.bin | Asynchronous next-word scores | Luke Steuber, Chime 2 |

The extension maps the word table and uses touch locations to rank spelling candidates. Chime runs locally when preceding text is available. The keyboard verifies the SHA-256 digest before unpacking the INT8 weights. It discards stale predictions and can keep using the smaller models when memory is constrained. Suggestions and automatic corrections can be disabled in Keyboard settings.

With Full Access, the keyboard also uses custom vocabulary and up to 300 recent dictations from the local App Group. The repository models use public data. Touch calibration and typing context stay in memory. This feature does not record a typing history.

## Sources and attribution

### Spelling fallback

When the existing decoder declines to change a locally tapped, unfamiliar English word, a second search over the mapped dictionary considers up to two edits. It explores at most 2,500 prefix states and ranks candidates by context likelihood minus edit cost. Contacts, known spellings, declined corrections and custom vocabulary bypass this fallback. A distant edit on a three-letter token can be suggested only.

A regularized logistic model scores the best alternative using length, edit cost, log context probability, log frequency, the runner-up margin, log candidate count, boundary letter agreement, length changes and edit indicators. Weights are fixed at build time. This does not train Chime or learn from the phone.

A final logistic ranker evaluates adjacent-key substitutions on centered taps. It uses context probability relative to the literal, Chime and neural context evidence, word frequencies, edit position, length and suggestion order. It can demote a weak correction to a manual suggestion or promote an unrecognized spelling with a clear winner and room for the literal. It preserves names, declined corrections, shortcuts, valid spellings and the current hit targets. A separate display rule can center an alternative when Chime assigns at least 5% to it and its contextual score exceeds the current completion by more than 100×. All original completion choices stay available. Neither stage saves typing.

Derived from [ITE Typing dataset, Katri Leino, Aalto University](https://doi.org/10.5281/zenodo.12528163), [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/). See also Leino, Laine, Kurimo and Oulasvirta, [Mobile Typing with Intelligent Text Entry](https://doi.org/10.21203/rs.3.rs-4654512/v1). We aligned English autocorrection events to prompts, simulated centered taps and fit coefficients against the intended word plus clean controls. This sample overrepresents typos. Scores are a decision aid, not a calibrated estimate of live user intent.

Use a booted arm64 iOS simulator, Xcode, Python 3.14 and the published ite_typing_dataset.zip. From the repo root, substitute the simulator ID and local archive path below. The work directory contains derived examples and should stay outside Git.

```bash
root="$PWD"
recipe="$root/scripts/keyboard-confidence"
work=$(mktemp -d)
(
  set -e
  cd "$work"
  python3 "$recipe/split.py" /path/to/ite_typing_dataset.zip
  bash "$recipe/extract.sh" SIMULATOR_UDID
  bash "$recipe/extract.sh" SIMULATOR_UDID --rank
  uv run --no-project --with numpy==2.6.0 python "$recipe/train.py" . "$work/KeyboardCorrectionConfidence.swift"
)
diff "$root/MuesliKeyboard/KeyboardCorrectionConfidence.swift" "$work/KeyboardCorrectionConfidence.swift"
```

The extractor compiles a temporary simulator executable with a feature observation point. The product targets contain no feature logging. The same participant and prompt cannot cross partitions. The first fit uses proposals reaching the spelling fallback. The validation cutoff maximizes additional correct decisions at ≥90% precision with at most three additional changes to 3,000 clean controls. Selection applies before the short-token guard.

The second extraction uses the checked-in fallback coefficients and captures candidate features before final ranking. If changing the first model, regenerate and install its coefficients before extracting the new ranking data. The second fit selects separate validation cutoffs for keeping and promoting corrections. It requires at least twice as many wrong as right decisions among withheld corrections, and zero wrong promotions in validation. These constraints apply to the sample only. The system spell checker can vary with locale and OS version.

### English word and context tables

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
