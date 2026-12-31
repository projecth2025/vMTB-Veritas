"""Post-meeting batch transcription job.

Cloud Run job entry point (``python -m app.batch``) for issue #107. The relay
on the Jitsi VM records each speaker into 16 kHz mono PCM16 WAV pieces in GCS;
this job merges those pieces into continuous runs, transcribes them with
faster-whisper, replaces the meeting's transcript segments and publishes
``meeting.completed`` so ``transcript-worker`` can generate the minutes.

All timestamp values stored in Supabase are Unix seconds (matching the live
pipeline), not offsets relative to the meeting start.
"""

from __future__ import annotations

import io
import json
import logging
import os
import re
import sys
import time
import wave
from dataclasses import dataclass
from typing import Any

import numpy as np

logger = logging.getLogger("stt-batch")

MEETING_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,128}$")
TAG_RE = re.compile(r"^[A-Za-z0-9_-]{1,128}$")
PIECE_RE = re.compile(r"^(?P<tag>[A-Za-z0-9_-]{1,128})/(?P<start_ms>\d+)\.wav$")
MAX_MERGE_GAP_MS = 500
INSERT_BATCH_SIZE = 500


@dataclass(frozen=True)
class AudioPiece:
    object_name: str
    tag: str
    start_ms: int
    duration_ms: int
    pcm16: np.ndarray
    sample_rate: int

    @property
    def end_ms(self) -> int:
        return self.start_ms + self.duration_ms


@dataclass(frozen=True)
class AudioRun:
    tag: str
    start_ms: int
    pieces: tuple[AudioPiece, ...]

    @property
    def pcm16(self) -> np.ndarray:
        if len(self.pieces) == 1:
            return self.pieces[0].pcm16
        return np.concatenate([p.pcm16 for p in self.pieces])


def validate_meeting_id(meeting_id: str) -> str:
    if not MEETING_ID_RE.fullmatch(meeting_id or ""):
        raise ValueError(f"invalid MEETING_ID: {meeting_id!r}")
    return meeting_id


def parse_piece_object(object_name: str, meeting_id: str) -> tuple[str, int] | None:
    """Return (tag, start_ms) for a valid meeting audio piece, else None."""
    prefix = f"meetings/{meeting_id}/"
    if not object_name.startswith(prefix):
        return None
    relative = object_name[len(prefix):]
    m = PIECE_RE.fullmatch(relative)
    if not m:
        return None
    tag = m.group("tag")
    if not TAG_RE.fullmatch(tag):
        return None
    return tag, int(m.group("start_ms"))


def decode_wav(data: bytes) -> tuple[np.ndarray, int]:
    """Decode a PCM16 mono WAV piece to int16 samples and its sample rate."""
    with wave.open(io.BytesIO(data), "rb") as wav:
        if wav.getnchannels() != 1:
            raise ValueError("expected mono WAV")
        if wav.getsampwidth() != 2:
            raise ValueError("expected PCM16 WAV")
        sample_rate = wav.getframerate()
        frames = wav.readframes(wav.getnframes())
    pcm = np.frombuffer(frames, dtype="<i2").astype(np.int16, copy=True)
    return pcm, sample_rate


def make_piece(object_name: str, tag: str, start_ms: int, data: bytes) -> AudioPiece:
    pcm, sample_rate = decode_wav(data)
    duration_ms = int(round(len(pcm) * 1000 / sample_rate)) if sample_rate else 0
    return AudioPiece(
        object_name=object_name,
        tag=tag,
        start_ms=start_ms,
        duration_ms=duration_ms,
        pcm16=pcm,
        sample_rate=sample_rate,
    )


def group_pieces(pieces: list[AudioPiece], max_gap_ms: int = MAX_MERGE_GAP_MS) -> list[AudioRun]:
    """Group pieces by tag and merge consecutive ones separated by <= max_gap_ms."""
    by_tag: dict[str, list[AudioPiece]] = {}
    for piece in pieces:
        by_tag.setdefault(piece.tag, []).append(piece)

    runs: list[AudioRun] = []
    for tag in sorted(by_tag):
        ordered = sorted(by_tag[tag], key=lambda p: p.start_ms)
        current: list[AudioPiece] = []
        current_end_ms = 0
        for piece in ordered:
            if current and piece.start_ms <= current_end_ms + max_gap_ms:
                current.append(piece)
                current_end_ms = max(current_end_ms, piece.end_ms)
            else:
                if current:
                    runs.append(AudioRun(tag=tag, start_ms=current[0].start_ms, pieces=tuple(current)))
                current = [piece]
                current_end_ms = piece.end_ms
        if current:
            runs.append(AudioRun(tag=tag, start_ms=current[0].start_ms, pieces=tuple(current)))
    return runs


def build_segment_rows(
    meeting_id: str,
    tag: str,
    run_start_ms: int,
    segments: list[Any],
    model: str,
) -> list[dict[str, Any]]:
    """Convert faster-whisper segments into Supabase segment rows."""
    rows: list[dict[str, Any]] = []
    run_start_seconds = run_start_ms / 1000.0
    for segment in segments:
        text = str(getattr(segment, "text", "") or "").strip()
        if not text:
            continue
        rows.append(
            {
                "meeting_id": meeting_id,
                "mtb_id": None,
                "participant_id": tag,
                "start_time": run_start_seconds + float(segment.start),
                "end_time": run_start_seconds + float(segment.end),
                "text": text,
                "is_final": True,
                "provider": f"batch-{model}",
            }
        )
    return rows


def load_pipeline(model_name: str, device: str = "cuda", compute_type: str = "float16") -> Any:
    from faster_whisper import BatchedInferencePipeline, WhisperModel

    model = WhisperModel(model_name, device=device, compute_type=compute_type)
    return BatchedInferencePipeline(model=model)


def transcribe_audio(
    pipeline: Any,
    pcm16: np.ndarray,
    *,
    language: str | None,
    beam_size: int = 5,
    batch_size: int = 8,
) -> list[Any]:
    """Transcribe one continuous PCM run with the same settings as the job."""
    audio = pcm16.astype(np.float32) / 32768.0
    segments, _info = pipeline.transcribe(
        audio,
        language=language or None,
        beam_size=beam_size,
        batch_size=batch_size,
        vad_filter=True,
    )
    return list(segments)


class SupabaseBatchStore:
    """Small REST client for the three batch-job Supabase operations."""

    def __init__(self, url: str, service_role_key: str, client: Any | None = None) -> None:
        if not url or not service_role_key:
            raise ValueError("SUPABASE_URL and SUPABASE_SERVICE_ROLE_KEY are required")
        import httpx

        self._base = url.rstrip("/") + "/rest/v1"
        self._headers = {
            "apikey": service_role_key,
            "Authorization": f"Bearer {service_role_key}",
            "Content-Type": "application/json",
        }
        self._client = client or httpx.Client(timeout=60.0)

    def _request(self, method: str, path: str, **kwargs: Any) -> Any:
        headers = {**self._headers, **(kwargs.pop("headers", None) or {})}
        resp = self._client.request(method, f"{self._base}{path}", headers=headers, **kwargs)
        if resp.status_code >= 400:
            raise RuntimeError(f"Supabase {method} {path} failed ({resp.status_code}): {resp.text[:500]}")
        if not resp.content:
            return None
        return resp.json()

    def rpc(self, name: str, payload: dict[str, Any]) -> Any:
        return self._request("POST", f"/rpc/{name}", json=payload)

    def delete_segments(self, meeting_id: str) -> None:
        self._request(
            "DELETE",
            "/meeting_transcript_segments",
            params={"meeting_id": f"eq.{meeting_id}"},
            headers={**self._headers, "Prefer": "return=minimal"},
        )

    def insert_segments(self, rows: list[dict[str, Any]]) -> None:
        for i in range(0, len(rows), INSERT_BATCH_SIZE):
            batch = rows[i:i + INSERT_BATCH_SIZE]
            self._request(
                "POST",
                "/meeting_transcript_segments",
                json=batch,
                headers={**self._headers, "Prefer": "return=minimal"},
            )


def _first_row(data: Any) -> dict[str, Any] | None:
    if isinstance(data, list):
        return data[0] if data and isinstance(data[0], dict) else None
    if isinstance(data, dict) and data.get("meeting_id") is not None:
        return data
    return None


def list_meeting_pieces(bucket: Any, meeting_id: str) -> list[AudioPiece]:
    prefix = f"meetings/{meeting_id}/"
    pieces: list[AudioPiece] = []
    for blob in bucket.list_blobs(prefix=prefix):
        name = blob.name
        parsed = parse_piece_object(name, meeting_id)
        if parsed is None:
            logger.warning("ignoring unexpected object in meeting prefix: %s", name)
            continue
        tag, start_ms = parsed
        data = blob.download_as_bytes()
        pieces.append(make_piece(name, tag, start_ms, data))
    return pieces


def publish_meeting_completed(project_id: str, topic: str, meeting_id: str) -> None:
    from google.cloud import pubsub_v1

    publisher = pubsub_v1.PublisherClient()
    topic_path = publisher.topic_path(project_id, topic)
    payload = json.dumps(
        {"event": "meeting.completed", "meeting_id": meeting_id, "mtb_id": None}
    ).encode("utf-8")
    future = publisher.publish(topic_path, payload)
    future.result(timeout=30)


def run_batch(meeting_id: str, *, settings: Any | None = None) -> None:
    """Run the complete batch pipeline for one meeting."""
    if settings is None:
        from .config import settings as settings_obj

        settings = settings_obj

    meeting_id = validate_meeting_id(meeting_id)
    store = SupabaseBatchStore(settings.supabase_url, settings.supabase_service_role_key)
    store.rpc("ensure_meeting_transcript", {"p_meeting_id": meeting_id})

    from google.cloud import storage

    bucket = storage.Client(project=settings.gcp_project_id or None).bucket(settings.audio_bucket)
    pieces = list_meeting_pieces(bucket, meeting_id)
    logger.info("meeting %s: %d audio piece(s)", meeting_id, len(pieces))

    if pieces:
        runs = group_pieces(pieces)
        pipeline = load_pipeline(settings.model, device="cuda", compute_type="float16")
        rows: list[dict[str, Any]] = []
        language = getattr(settings, "language", None)
        beam_size = getattr(settings, "batch_beam_size", 5)
        batch_size = getattr(settings, "batch_size", 8)
        for run in runs:
            segments = transcribe_audio(
                pipeline,
                run.pcm16,
                language=language,
                beam_size=beam_size,
                batch_size=batch_size,
            )
            rows.extend(build_segment_rows(meeting_id, run.tag, run.start_ms, segments, settings.model))

        store.delete_segments(meeting_id)
        store.insert_segments(rows)
        logger.info("meeting %s: wrote %d segment(s)", meeting_id, len(rows))

    publish_meeting_completed(settings.gcp_project_id, settings.pubsub_topic, meeting_id)


def _record_failure(store: SupabaseBatchStore, meeting_id: str, error: Exception) -> None:
    try:
        claimed = _first_row(store.rpc("claim_meeting_transcript", {"p_meeting_id": meeting_id}))
        claimed_at = claimed.get("claimed_at") if claimed else None
        store.rpc(
            "fail_meeting_transcript",
            {
                "p_meeting_id": meeting_id,
                "p_error_message": f"transcription job failed: {error}",
                "p_claimed_at": claimed_at,
            },
        )
    except Exception:  # noqa: BLE001 - never mask the original failure
        logger.exception("failed to mark meeting %s as FAILED", meeting_id)


def main() -> None:
    logging.basicConfig(
        level=os.environ.get("STT_LOG_LEVEL", "INFO").upper(),
        format="%(asctime)s %(levelname)s %(name)s %(message)s",
    )
    meeting_id = os.environ.get("MEETING_ID", "")
    try:
        validate_meeting_id(meeting_id)
        from .config import settings

        run_batch(meeting_id, settings=settings)
    except Exception as exc:  # noqa: BLE001 - job must exit non-zero with failure recorded
        logger.exception("batch transcription failed for meeting %s", meeting_id)
        attempt = os.environ.get("CLOUD_RUN_TASK_ATTEMPT", "0")
        if attempt == "1" and MEETING_ID_RE.fullmatch(meeting_id or ""):
            try:
                from .config import settings

                store = SupabaseBatchStore(settings.supabase_url, settings.supabase_service_role_key)
                _record_failure(store, meeting_id, exc)
            except Exception:  # noqa: BLE001
                logger.exception("could not record transcription failure")
        sys.exit(1)


if __name__ == "__main__":  # pragma: no cover
    main()
