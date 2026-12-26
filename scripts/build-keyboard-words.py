#!/usr/bin/env python3
"""Builds MuesliKeyboard/KeyboardWords.bin: the keyboard's word and next-word statistics.

Source: Tatoeba's English sentences (CC BY 2.0 FR, https://tatoeba.org), downloaded from
https://downloads.tatoeba.org/exports/per_language/eng/eng_sentences.tsv.bz2

    python3 scripts/build-keyboard-words.py eng_sentences.tsv.bz2 MuesliKeyboard/KeyboardWords.bin

Only counts are kept, no sentences. Little-endian layout, read by KeyboardWordModel.swift:
    magic "MKW1", u32 wordCount, u32 pairCount, u32 contextCount, u32 tripleCount, u32 textBytes
    u32 textOffset[wordCount + 1]      words sorted by lowercase UTF-8; word 0 is "" (sentence start)
    u32 count[wordCount]
    u32 pairStart[wordCount + 1]       next words of each word, most frequent first
    u32 pairWord[pairCount], u32 pairTimes[pairCount]
    u32 contextFirst[contextCount], u32 contextSecond[contextCount]   sorted
    u32 tripleStart[contextCount + 1], u32 tripleWord[tripleCount], u32 tripleTimes[tripleCount]
    text bytes
"""
import bz2, re, struct, sys
from array import array
from collections import Counter, defaultdict

MIN_WORD, MIN_PAIR, MIN_TRIPLE = 6, 3, 4
MAX_NEXT, MAX_NEXT_TRIPLE = 96, 8

# Stock characters and places Tatoeba's contributors reuse in tens of thousands of sentences.
# They would otherwise be suggested everywhere, so they break the context and count once:
# known words (never autocorrected), but the last to be offered.
STOCK = set("""tom tom's tom'll tom'd mary mary's mary'll sami sami's layla layla's ziri ziri's
yanni yanni's skura skura's mennad mennad's rima rima's fadil fadil's dania dania's linda linda's
boldi boldi's walid walid's gunter gunter's gabor gabor's flavio flavio's rodrigo rodrigo's edmundo
karl karl's ivan ivan's martino martino's miroslav stefan antonio ziri'd donald claudio alberto
benedito gustavo igor leonid lorenzo ricardo salas michael jonas amelia matthew adriano dmitri
william isabella melissa oleg vladimir pietro robert's jamal nuja baya kabyle kabylie kabyles
kabylia tatoeba algeria algerian algerians algiers bejaia berber berbers esperanto esperantist
boston john john's farid salima salima's""".split())

# Stored with a count of 0: known words (never autocorrected) that are never offered.
BLOCKED = re.compile(
    r"^(fuck|motherfuck|shit|bullshit|cunt|nigg|fag|bitch|whore|slut|rape|raping|rapist|porn|dick|cock$|"
    r"cocks|penis|vagina|pussy|asshole|bastard|retard|jerk(ing)? off|masturbat|orgasm|sex|naked|nude|"
    r"kike|chink|spic$|tranny|suicid|incest|pedophil|paedophil|arse|tits|boob|horny|anal$|damn|piss|crap)", re.I)

TOKEN = re.compile(r"[A-Za-z]+(?:'[A-Za-z]+)*|[.!?]+|[^\sA-Za-z]")


def main(source, destination):
    words, forms = Counter(), defaultdict(Counter)
    sentences = []
    ids, names = {}, []
    with bz2.open(source, "rt", encoding="utf-8") as lines:
        for line in lines:
            text = line.rstrip("\n").split("\t")[-1].replace("\u2019", "'")
            row, start = [-1], True   # -1: sentence start, -2: break
            for token in TOKEN.findall(text):
                if token[0].isalpha():
                    key = token.lower()
                    if key in STOCK:
                        row.append(-2); start = False
                        continue
                    index = ids.get(key)
                    if index is None:
                        index = ids[key] = len(names); names.append(key)
                    words[index] += 1
                    if not start:
                        forms[index][token] += 1
                    row.append(index); start = False
                elif token[0] in ".!?":
                    row.append(-1); start = True
                elif token not in "\"'":
                    row.append(-2)
            sentences.append(row)

    vocabulary = {}
    for index, count in words.items():
        key = names[index]
        if count < MIN_WORD or (len(key) == 1 and key not in "ai"):
            continue
        if BLOCKED.match(key):
            vocabulary[index] = key; words[index] = 0
            continue
        seen = forms[index]
        form = seen.most_common(1)[0][0] if seen else key
        # A capital only counts when it dominates: titles and emphasis are noise.
        if form != key and seen[form] < 0.6 * sum(seen.values()):
            form = key
        vocabulary[index] = form
    for key in STOCK:
        if key not in ids:
            ids[key] = len(names); names.append(key)
        vocabulary[ids[key]] = key.capitalize(); words[ids[key]] = 1
    ordered = sorted(vocabulary, key=lambda i: names[i].encode())
    final = {index: position + 1 for position, index in enumerate(ordered)}
    final[-1] = 0

    counts = array("I", [len(sentences)] + [words[index] for index in ordered])
    pairs, triples = defaultdict(Counter), defaultdict(Counter)
    for row in sentences:
        mapped = [final.get(token) for token in row]
        for i in range(1, len(mapped)):
            word, previous = mapped[i], mapped[i - 1]
            if not word or previous is None or not counts[word]:
                continue
            pairs[previous][word] += 1
            if i > 1 and mapped[i - 2] is not None and previous:
                triples[(mapped[i - 2], previous)][word] += 1

    def top(counter, minimum, limit):
        return [(w, c) for w, c in sorted(counter.items(), key=lambda e: (-e[1], e[0]))[:limit] if c >= minimum]

    total = len(ordered) + 1
    text, offsets = bytearray(), array("I", [0, 0])
    for index in ordered:
        text += vocabulary[index].encode(); offsets.append(len(text))
    pair_start, pair_word, pair_times = array("I", [0]), array("I"), array("I")
    for word in range(total):
        for follower, count in top(pairs[word], MIN_PAIR, MAX_NEXT):
            pair_word.append(follower); pair_times.append(count)
        pair_start.append(len(pair_word))
    first, second, triple_start, triple_word, triple_times = (array("I") for _ in range(5))
    triple_start.append(0)
    for (a, b) in sorted(triples):
        kept = top(triples[(a, b)], MIN_TRIPLE, MAX_NEXT_TRIPLE)
        if not kept:
            continue
        first.append(a); second.append(b)
        for follower, count in kept:
            triple_word.append(follower); triple_times.append(count)
        triple_start.append(len(triple_word))

    assert array("I").itemsize == 4 and sys.byteorder == "little"
    with open(destination, "wb") as out:
        out.write(b"MKW1" + struct.pack("<5I", total, len(pair_word), len(first), len(triple_word), len(text)))
        for part in (offsets, counts, pair_start, pair_word, pair_times,
                     first, second, triple_start, triple_word, triple_times):
            out.write(part.tobytes())
        out.write(text)
    print(f"{total} words, {len(pair_word)} pairs, {len(first)} contexts, {len(triple_word)} triples")
    if "--names" in sys.argv:
        capital = [(counts[i + 1], vocabulary[x]) for i, x in enumerate(ordered) if vocabulary[x][0].isupper()]
        print(" ".join(f"{w}:{c}" for c, w in sorted(capital, reverse=True)[:260]))


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2])
