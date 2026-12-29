#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
src=$(cd "$here/../../MuesliKeyboard" && pwd)
device=$1
shift
tag=""
if [[ ${1:-} == --rank ]]; then tag="-rank"; fi
work=$(mktemp -d /private/tmp/keyboard-features.XXXXXXXX)
echo "Temporary simulator executable in $work" >&2
cp "$src"/Keyboard{Words,Context}.bin "$src/../KeyboardResources/Chime/cifg_int8.bin" "$work/"
# Observe proposals in the offline binary only. No capture hooks in either app target.
sed '/let score = KeyboardCandidateRanker.score(features)/i\
            options.append([word, features, original == nil && literal == nil && !isKnown(partial)])
/if let proposal, proposal.shouldCommit {/i\
        currentProposal = proposal
' "$src/KeyboardSuggestionEngine.swift" > "$work/KeyboardSuggestionEngine.swift"
grep -q 'options.append' "$work/KeyboardSuggestionEngine.swift"
grep -q 'currentProposal = proposal' "$work/KeyboardSuggestionEngine.swift"
xcrun --sdk iphonesimulator swiftc -sdk "$(xcrun --sdk iphonesimulator --show-sdk-path)" \
    -target arm64-apple-ios18.0-simulator -O -whole-module-optimization -swift-version 6 \
    "$src"/Keyboard{ContextModel,Spelling,SpellingDecoder,CorrectionConfidence,Touch,WordModel}.swift \
    "$src/Chime.swift" "$work/KeyboardSuggestionEngine.swift" "$here/Extract.swift" -o "$work/extract"
for name in train train-clean validation validation-clean; do
    xcrun simctl spawn "$device" "$work/extract" "$@" < "$name.tsv" > "$name$tag.jsonl"
done
