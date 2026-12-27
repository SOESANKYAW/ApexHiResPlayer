#!/usr/bin/env python3
"""Makes the tiny DTS-in-WAV test fixtures in Tests/HiResPlayerTests/Fixtures (needs ffmpeg with its dca encoder).

Each 5.1 channel carries its own tone (L 300, R 500, C 700, LFE 80, Ls 1100, Rs 1300 Hz), so a test can check the
decoder keeps channels apart and in WAV order. Two packings, as found on DTS CDs: 14-bit and 16-bit little-endian.
"""
import os, struct, subprocess, sys, tempfile

out_dir = sys.argv[1] if len(sys.argv) > 1 else "Tests/HiResPlayerTests/Fixtures"
expr = "|".join(f"0.3*sin(2*PI*{f}*t)" for f in (300, 500, 700, 80, 1100, 1300))
with tempfile.TemporaryDirectory() as tmp:
    raw = os.path.join(tmp, "tone.dts")
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-y", "-f", "lavfi",
                    "-i", f"aevalsrc={expr}:s=44100:d=1.0:c=5.1(side)", "-c:a", "dca", "-strict", "-2",
                    "-b:a", "768k", "-f", "dts", raw], check=True)
    be = open(raw, "rb").read()          # 16-bit big-endian words, sync 7F FE 80 01

def wav(data: bytes) -> bytes:
    fmt = struct.pack("<HHIIHH", 1, 2, 44100, 44100 * 4, 4, 16)
    body = b"WAVE" + b"fmt " + struct.pack("<I", len(fmt)) + fmt + b"data" + struct.pack("<I", len(data)) + data
    return b"RIFF" + struct.pack("<I", len(body)) + body

# 16-bit little-endian: swap each word's bytes.
le16 = b"".join(be[i + 1:i + 2] + be[i:i + 1] for i in range(0, len(be) - 1, 2))

# 14-bit little-endian: 14 data bits per 16-bit word, top two bits sign-extended from bit 13. Each DTS frame is
# packed on its own (as DTS CD authoring does), so every frame starts on a word boundary with its sync word.
def pack14(frame: bytes) -> list:
    bits = int.from_bytes(frame, "big")
    nbits = len(frame) * 8
    pad = (-nbits) % 14
    bits <<= pad
    nbits += pad
    words = []
    for pos in range(0, nbits, 14):
        w = (bits >> (nbits - pos - 14)) & 0x3FFF
        if w & 0x2000:
            w |= 0xC000
        words.append(w)
    if len(words) % 2:
        words.append(0)
    return words

sync = b"\x7f\xfe\x80\x01"
starts = [i for i in range(0, len(be) - 3, 2) if be[i:i + 4] == sync]
words = []
for a, b in zip(starts, starts[1:] + [len(be)]):
    words += pack14(be[a:b])
le14 = struct.pack(f"<{len(words)}H", *words)

os.makedirs(out_dir, exist_ok=True)
for name, data in (("dts_51_16bit_le.wav", le16), ("dts_51_14bit_le.wav", le14)):
    path = os.path.join(out_dir, name)
    open(path, "wb").write(wav(data))
    print(path, os.path.getsize(path))
