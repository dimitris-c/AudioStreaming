#!/usr/bin/env bash
# Regenerates the split MP3s in Gapless/ for testing gapless playback of a queue.
# Needs python3, ffmpeg and lame.
#
# Each set is one continuous piece cut into parts. Played back to back, a gapless
# player makes them sound like the uncut piece; any gap is heard at the cuts.
#   jazz-*         36 s of hipjazz.wav cut into 3 parts, LAME tag (gapless info)
#   beat-*         a 15 s synthesized groove (Am F C G at 100 BPM) cut into 3 parts at
#                  5 s and 10 s, LAME tag. Both cuts fall mid-beat with bass, arpeggio and
#                  pad sounding, so a gap is heard as a stumble
#   beat-notag-*   the same groove without the LAME tag: no gapless info, so it has a
#                  gap at each cut unless AudioPlayerConfiguration.assumeEncoderDelay is on
#
# The sample app also streams copies from gapless/ in github.com/dimitris-c/sample-audio:
# upload the new files there after regenerating.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p Gapless
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

for i in 1 2 3; do
    ffmpeg -v error -y -ss $(( (i - 1) * 12 )) -t 12 -i hipjazz.wav -c:a pcm_s16le "$work/jazz-$i.wav"
    lame --silent -b 192 "$work/jazz-$i.wav" "Gapless/jazz-$i.mp3"
done

python3 - "$work" <<'PY'
import math, random, struct, sys, wave

RATE, SECONDS, PARTS = 44100, 15, 3
N = RATE * SECONDS
left, right = [0.0] * N, [0.0] * N
rng = random.Random(7)

BEAT = 0.6                      # 100 BPM
EIGHTH, SIXTEENTH, BAR = BEAT / 2, BEAT / 4, BEAT * 4
BARS = math.ceil(SECONDS / BAR)

def note(name):
    names = {"C": -9, "D": -7, "E": -5, "F": -4, "G": -2, "A": 0, "B": 2}
    return 440 * 2 ** ((names[name[0]] + 12 * (int(name[1:]) - 4)) / 12)

CHORDS = [["A3", "C4", "E4"], ["F3", "A3", "C4"], ["C4", "E4", "G4"], ["G3", "B3", "D4"]]
ROOTS = ["A2", "F2", "C3", "G2"]

def add(start, duration, sample, pan=0.5):
    """Adds an event: sample(t) for t in [0, duration), with short fades so nothing clicks."""
    first = int(start * RATE)
    for i in range(max(0, first), min(N, first + int(duration * RATE))):
        t = i / RATE - start
        fade = min(1.0, t / 0.003, (duration - t) / 0.01)
        value = sample(t) * fade
        left[i] += value * (1 - pan) * 2 ** 0.5
        right[i] += value * pan * 2 ** 0.5

def kick(t):
    return 0.9 * math.sin(2 * math.pi * (50 * t + 70 * (1 - math.exp(-25 * t)) / 25)) * math.exp(-7 * t)

def noise_burst(decay, level):
    last = [0.0]
    def sample(t):
        n = rng.uniform(-1, 1)
        bright, last[0] = n - last[0], n
        return level * bright * math.exp(-decay * t)
    return sample

def snare(t, body=noise_burst(18, 0.22)):
    return body(t) + 0.25 * math.sin(2 * math.pi * 185 * t) * math.exp(-25 * t)

def tone(freq, decay, level, harmonics=((1, 1.0),), vibrato=0.0):
    def sample(t):
        f = freq * (1 + vibrato * math.sin(2 * math.pi * 5.5 * t) * min(1, t * 4))
        return level * math.exp(-decay * t) * sum(a * math.sin(2 * math.pi * f * h * t) for h, a in harmonics)
    return sample

for bar in range(BARS):
    start = bar * BAR
    chord = [note(n) for n in CHORDS[bar % 4]]
    root = note(ROOTS[bar % 4])

    # drums: kick on 1, the and of 2 and 3; snare on 2 and 4; hats on eighths, open on the last
    for e in (0, 3, 4):
        add(start + e * EIGHTH, 0.5, kick)
    for e in (2, 6):
        add(start + e * EIGHTH, 0.3, snare)
    if bar % 2 == 1:  # a ghost snare before the next bar
        add(start + 7.5 * EIGHTH, 0.15, lambda t, s=noise_burst(30, 0.1): s(t))
    for e in range(8):
        if e == 7:
            add(start + e * EIGHTH, 0.25, noise_burst(12, 0.10), pan=0.3)
        else:
            add(start + e * EIGHTH, 0.08, noise_burst(60, 0.16 if e % 2 else 0.10), pan=0.3)

    # bass: eighths on the root, jumping an octave
    for e, octave in enumerate((1, 1, 2, 1, 1, 2, 1, 2)):
        add(start + e * EIGHTH, EIGHTH * 0.95, tone(root * octave, 4, 0.32, ((1, 1.0), (2, 0.3))))

    # arpeggio from bar 2: sixteenths through the chord
    if bar >= 1:
        steps = chord + [chord[0] * 2, chord[2], chord[1]]
        for s in range(16):
            add(start + s * SIXTEENTH, 0.22, tone(steps[s % len(steps)] * 2, 12, 0.09, ((1, 1.0), (3, 0.2))), pan=0.7)

    # pad from bar 3: the chord, fading in and out across the bar
    if bar >= 2:
        def pad(t, chord=chord):
            swell = min(1.0, t / 0.4, (BAR + 0.3 - t) / 0.5)
            return 0.045 * swell * sum(math.sin(2 * math.pi * f * t) + 0.5 * math.sin(2 * math.pi * f * 1.004 * t) for f in chord)
        add(start, BAR + 0.3, pad, pan=0.45)

# lead from bar 5 (beats, note)
melody = [(0, "E5", 1), (1, "D5", 0.5), (1.5, "C5", 0.5), (2, "A4", 1), (3, "C5", 0.5), (3.5, "D5", 0.5),
          (4, "C5", 1), (5, "A4", 1), (6, "F4", 0.5), (6.5, "A4", 0.5), (7, "C5", 1),
          (8, "E5", 1.5), (9.5, "G5", 0.5), (10, "E5", 2)]
for beat, name, beats in melody:
    add(4 * BAR + beat * BEAT, beats * BEAT * 0.95, tone(note(name), 1.5, 0.13, ((1, 1.0), (2, 0.15)), vibrato=0.004), pan=0.55)

# fade out the last half second
for i in range(N - RATE // 2, N):
    g = (N - i) / (RATE // 2)
    left[i] *= g
    right[i] *= g

peak = max(max(abs(v) for v in left), max(abs(v) for v in right))
gain = 0.9 / peak
size = N // PARTS
for p in range(PARTS):
    with wave.open(f"{sys.argv[1]}/beat-{p + 1}.wav", "wb") as out:
        out.setnchannels(2)
        out.setsampwidth(2)
        out.setframerate(RATE)
        frames = bytearray()
        for i in range(p * size, (p + 1) * size):
            frames += struct.pack("<hh", int(left[i] * gain * 32767), int(right[i] * gain * 32767))
        out.writeframes(bytes(frames))
PY

for i in 1 2 3; do
    lame --silent -b 192 "$work/beat-$i.wav" "Gapless/beat-$i.mp3"
    lame --silent -t -b 192 "$work/beat-$i.wav" "Gapless/beat-notag-$i.mp3"
done
