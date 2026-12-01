#!/usr/bin/env bash
# Regenerates the gapless fixtures. Needs macOS (afconvert), ffmpeg and lame.
#
# Every file encodes the same 1 s stereo chirp (left 200 Hz rising by 900 Hz/s,
# right 300 Hz rising by 700 Hz/s, amplitude 0.5), which the tests rebuild in
# code (`GaplessFixture.reference`) to check length and alignment.
# The `join-a`/`join-b` pairs split that chirp at 0.6 s so that playing them
# back to back must give the uninterrupted chirp.
set -euo pipefail
cd "$(dirname "$0")"

chirp() { # rate, start, duration
    ffmpeg -v error -y -f lavfi \
        -i "aevalsrc=0.5*sin(2*PI*(200+900*(t+$2))*(t+$2))|0.5*sin(2*PI*(300+700*(t+$2))*(t+$2)):s=$1:d=$3" \
        -c:a pcm_s16le "$4"
}

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

chirp 44100 0 1 "$work/ref.wav"
chirp 48000 0 1 "$work/ref48.wav"
chirp 44100 0 0.6 "$work/a.wav"
chirp 44100 0.6 0.4 "$work/b.wav"

# AAC-LC in MP4 by Apple's encoder: packet table 2112 / valid / remainder
afconvert -f m4af -d aac -b 128000 "$work/ref.wav" aac.m4a
# AAC-LC in MP4 by ffmpeg: packet table from the edit list, 1024 priming
ffmpeg -v error -y -i "$work/ref.wav" -c:a aac -b:a 128k -movflags +faststart aac-ffmpeg.m4a
# HE-AAC: packet table counted at the core (half) rate
afconvert -f m4af -d aach -b 64000 "$work/ref.wav" he-aac.m4a
# 48 kHz AAC, resampled to the 44.1 kHz output
afconvert -f m4af -d aac -b 128000 "$work/ref48.wav" aac-48k.m4a
# ALAC: packet table with a remainder the decoder drops itself
afconvert -f m4af -d alac "$work/ref.wav" alac.m4a
# MP3 with and without the LAME Info tag (gapless info)
lame --silent -b 128 "$work/ref.wav" mp3-tagged.mp3
lame --silent -t -b 128 "$work/ref.wav" mp3-untagged.mp3
# AAC-LC in ADTS by ffmpeg: no gapless info at all
ffmpeg -v error -y -i "$work/ref.wav" -c:a aac -b:a 128k -f adts aac-adts.aac
# FLAC: no encoder delay
ffmpeg -v error -y -i "$work/ref.wav" -c:a flac flac.flac

# split chirp for the join test
afconvert -f m4af -d aac -b 128000 "$work/a.wav" join-a.m4a
afconvert -f m4af -d aac -b 128000 "$work/b.wav" join-b.m4a
lame --silent -b 128 "$work/a.wav" join-a.mp3
lame --silent -b 128 "$work/b.wav" join-b.mp3
