"""Train the keyboard's small context scorer on Tatoeba English (CC BY 2.0 FR).
Run with the same eng_sentences.tsv.bz2 and KeyboardWords.bin as build-keyboard-words.py.
uv run --with numpy --with torch python scripts/train-keyboard-context.py corpus.tsv.bz2 MuesliKeyboard/KeyboardWords.bin MuesliKeyboard/KeyboardContext.bin
"""
import bz2
import re
import struct
import sys
from array import array
from pathlib import Path

import numpy as np
import torch
from torch import nn

torch.manual_seed(42)
torch.set_num_threads(3)
raw = Path(sys.argv[2]).read_bytes()
_, n, pairs, contexts, triples, size = struct.unpack_from('<6I', raw)
offsets = np.frombuffer(raw, '<u4', n + 1, 24)
counts = np.frombuffer(raw, '<u4', n, 24 + 4 * (n + 1))
ids = np.argsort(-counts.astype('int64'), kind='stable')[:4096]
words = raw[-size:]
vocab = {words[offsets[i]:offsets[i+1]].decode().lower(): j + 1 for j, i in enumerate(ids)}
bos = vocab['']
examples = array('H')
with bz2.open(sys.argv[1], 'rt') as lines:
    for line in lines:
        sentence = line.rstrip().split('\t')[-1].lower().replace('’', "'")
        history = [bos] * 3
        for word in re.findall("[a-z]+(?:'[a-z]+)*|[.!?]", sentence):
            if word in '.!?':
                history = [bos] * 3
                continue
            token = vocab.get(word, 0)
            if token:
                examples.extend(history)
                examples.append(token)
            history = history[1:] + [token]
data = torch.from_numpy(np.frombuffer(examples, np.uint16).reshape(-1, 4)).long()
del examples
# Contrast each real continuation with random words from the batch. The
# logit estimates a contextual boost over a word's background frequency.
embed = nn.Embedding(4097, 16)
hidden = nn.Linear(48, 32)
output = nn.Embedding(4097, 32)
nn.init.normal_(output.weight, std=0.05)
opt = torch.optim.Adam([*embed.parameters(), *hidden.parameters(), *output.parameters()], lr=0.009)
for epoch in range(3):
    for batch in data[torch.randperm(len(data))].split(4096):
        if len(batch) < 4096:
            continue
        h = torch.tanh(hidden(embed(batch[:, :3]).flatten(1)))
        logits = h.view(-1, 64, 32) @ output(batch[:, 3]).view(-1, 64, 32).transpose(1, 2)
        loss = nn.functional.cross_entropy(logits.flatten(0, 1), torch.arange(64).repeat(64))
        opt.zero_grad()
        loss.backward()
        opt.step()
    print(epoch, loss.item(), flush=True)
with open(sys.argv[3], 'wb') as f:
    f.write(b'MKC1')
    f.write(ids.astype('<u4').tobytes())
    for tensor in [embed.weight, hidden.weight, hidden.bias, output.weight]:
        f.write(tensor.detach().numpy().astype('<f4').tobytes())
