#!/usr/bin/env python3
"""Benchmark faster-whisper models for the meeting batch job.

Upload a 30-minute 16 kHz mono PCM16 WAV to gs://<bucket>/bench/ and run this
script with the same Cloud Run job shape as meeting-transcribe-job. It reports
model load time, audio length, processing time, speed, and (when --reference is
supplied) word error rate using jiwer.
"""

from __future__ import annotations

import argparse
import json
import sys
import time
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from app.batch import decode_wav, load_pipeline, transcribe_audio  # noqa: E402


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    parser.add_argument("--bucket", required=True)
    parser.add_argument("--prefix", default="bench/")
    parser.add_argument("--model", required=True)
    parser.add_argument("--language", default="")
    parser.add_argument("--reference", default="", help="hand-corrected reference text file")
    parser.add_argument("--device", default="cuda")
    parser.add_argument("--compute-type", default="float16")
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    from google.cloud import storage

    bucket = storage.Client().bucket(args.bucket)
    blobs = sorted(
        (b for b in bucket.list_blobs(prefix=args.prefix) if b.name.lower().endswith(".wav")),
        key=lambda b: b.name,
    )
    if not blobs:
        raise SystemExit(f"no .wav files under gs://{args.bucket}/{args.prefix}")

    pcm_parts: list[np.ndarray] = []
    sample_rate = 16000
    for blob in blobs:
        pcm, sample_rate = decode_wav(blob.download_as_bytes())
        pcm_parts.append(pcm)
    audio = np.concatenate(pcm_parts)
    audio_seconds = len(audio) / sample_rate

    load_start = time.perf_counter()
    pipeline = load_pipeline(args.model, device=args.device, compute_type=args.compute_type)
    load_seconds = time.perf_counter() - load_start

    process_start = time.perf_counter()
    segments = transcribe_audio(
        pipeline,
        audio,
        language=args.language or None,
        beam_size=5,
        batch_size=8,
    )
    process_seconds = time.perf_counter() - process_start
    hypothesis = " ".join(str(s.text).strip() for s in segments).strip()

    result = {
        "model": args.model,
        "files": [b.name for b in blobs],
        "audio_seconds": round(audio_seconds, 2),
        "model_load_seconds": round(load_seconds, 2),
        "processing_seconds": round(process_seconds, 2),
        "speed": round(audio_seconds / process_seconds, 2) if process_seconds > 0 else None,
    }
    if args.reference:
        from jiwer import wer

        reference = Path(args.reference).read_text(encoding="utf-8")
        result["wer"] = round(wer(reference, hypothesis), 4)
    print(json.dumps(result, indent=2))


if __name__ == "__main__":
    main()
