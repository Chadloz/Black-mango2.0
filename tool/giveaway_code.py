#!/usr/bin/env python3
"""Makes the line for a giveaway drop in drops/drops.json.

The code itself never goes in the repo (it's public); only its hash does. Black Mango hashes
what people paste the same way (capitals, spaces removed) and compares.

Usage:  python3 tool/giveaway_code.py random thanksgiving-2026 2026-11-20 2026-11-22
        (code, pack id, first day, last day)

"random" makes a code like MANGO 7KQ4 X9PT RW2M (recommended). You can pick your own code
instead, but it needs at least 12 letters or numbers: the hash is public, so a short or common
code can be found by trying many.
"""
import hashlib, json, re, secrets, sys

# No 0/O or 1/I, so codes read out loud or copied by hand come out right.
ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'
MIN_LEN = 12

if len(sys.argv) != 5:
    sys.exit(__doc__)
code, pack, start, end = sys.argv[1:]
for d in (start, end):
    if not re.fullmatch(r'\d{4}-\d{2}-\d{2}', d):
        sys.exit('Dates look like 2026-11-20.')
if code.lower() == 'random':
    # 12 random characters (60 bits): out of reach for guessing, even with the hash in hand.
    groups = [''.join(secrets.choice(ALPHABET) for _ in range(4)) for _ in range(3)]
    shown = 'MANGO ' + ' '.join(groups)
else:
    shown = code
norm = re.sub(r'\s+', '', shown).upper()
if code.lower() != 'random' and len(norm) < MIN_LEN:
    sys.exit('That code is too short to keep secret (%d characters; at least %d). '
             'Use "random", or a longer code.' % (len(norm), MIN_LEN))
h = hashlib.sha256(('black-mango-giveaway:' + norm).encode()).hexdigest()
entry = {'id': f'giveaway-{pack}-{start}', 'pack': pack, 'start': start, 'end': end, 'code': h}
print('Code people paste:', shown, '(spaces and capitals don\'t matter)')
print('Add this to the "drops" list in drops/drops.json:')
print('    ' + json.dumps(entry) + ',')
