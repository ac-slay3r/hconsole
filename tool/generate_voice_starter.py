#!/usr/bin/env python3
"""Reproduce the Field Notes reference; never run by the app or its build."""

import argparse
import struct
import subprocess
import tempfile
import wave
from pathlib import Path

SCRIPT = (
    "Morning light fell across the workbench. "
    "I checked the map, packed a blue pencil, and walked toward the river."
)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--espeak", default="espeak")
    parser.add_argument("--espeak-data-parent")
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    command = [args.espeak]
    if args.espeak_data_parent:
        command.append(f"--path={args.espeak_data_parent}")
    with tempfile.TemporaryDirectory(prefix="voice-starter-") as temp:
        source = Path(temp) / "source.wav"
        subprocess.run(
            command + ["-v", "en-us", "-s", "170", "-p", "45", "-a", "75",
                       "-w", str(source), SCRIPT],
            check=True,
        )
        with wave.open(str(source), "rb") as wav:
            if (wav.getnchannels(), wav.getsampwidth(), wav.getframerate()) != (1, 2, 22050):
                raise ValueError("Expected eSpeak 22,050 Hz mono PCM16 output")
            frames = wav.getnframes()
            original = struct.unpack(f"<{frames}h", wav.readframes(frames))
    # Exact 2x rate conversion by integer linear interpolation; no encoder,
    # tags or floating-point platform differences in the bundled PCM WAV.
    upsampled = []
    for sample, following in zip(original, (*original[1:], original[-1])):
        upsampled.extend((sample, (sample + following) // 2))
    args.output.parent.mkdir(parents=True, exist_ok=True)
    with wave.open(str(args.output), "wb") as wav:
        wav.setparams((1, 2, 44100, 0, "NONE", "not compressed"))
        wav.writeframes(struct.pack(f"<{len(upsampled)}h", *upsampled))


if __name__ == "__main__":
    main()
