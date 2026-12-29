"""Aalto ITE English v12528163. Usage: python3 split.py path/to/ite_typing_dataset.zip"""

import collections
import csv
import hashlib
import io
import random
import re
import sys
import zipfile

z = zipfile.ZipFile(sys.argv[1])


def rows(path):
    return csv.DictReader(io.TextIOWrapper(z.open(path), encoding="utf-8", newline=""))


def partition(key):
    bucket = int(hashlib.sha256(key.encode()).hexdigest()[:8], 16) % 10
    return "train" if bucket < 6 else "validation" if bucket < 8 else "test"


sent = {
    r["SENTENCE_ID"]: r["SENTENCE"].lower()
    for r in rows("processed2020/english/sentences.csv")
}
users = {
    r["TEST_SECTION_ID"]: r["PARTICIPANT_ID"]
    for r in rows("processed2020/english/test_sections_labeled.csv")
}


def emit(f, uid, w, p, t):
    print(
        uid,
        w,
        p or "_",
        *[f"{c},0,0,{i * 160}" for i, c in enumerate(t)],
        sep="\t",
        file=f,
    )


rng = random.Random(4217)
for source in ["ac", "pred"]:
    pools = collections.defaultdict(lambda: collections.defaultdict(list))
    for row in rows("ITE_words/" + source + "_words_en.csv"):
        u = users.get(row["TEST_SECTION_ID"])
        s = sent.get(row["SENTENCE_ID"])
        if not u or not s or partition("user" + u) != partition("prompt" + s):
            continue
        w, t, cur = [
            row[k].lower().strip()
            for k in ("ORIGINAL_WORD", "TYPED_WORD", "CURRENT_INPUT")
        ]
        if (
            not all(re.fullmatch("[a-z]{1,24}", x) for x in (w, t))
            or t == w
            or not cur.endswith(t)
        ):
            continue
        p = cur[: -len(t)]
        if p and not p.endswith(" "):
            continue
        if not re.match(re.escape(p + w) + r"(?![a-z'])", s):
            continue
        if source == "pred" and not w.startswith(t):
            continue
        pools[partition("user" + u)][u].append((w, p, t))
    for split, n in [("train", 14000), ("validation", 3000), ("test", 5000)]:
        pool = pools[split]
        if source == "pred":
            if split != "test":
                continue
            n = 3000
        name = split if source == "ac" else "prefix"
        with open(name + ".tsv", "w") as f, open(name + "-clean.tsv", "w") as g:
            for u in rng.sample(sorted(pool), min(len(pool), n)):
                w, p, t = rng.choice(pool[u])
                emit(f, u, w, p, t)
                emit(g, u, w, p, w)
        print(name, len(pool), min(len(pool), n))
