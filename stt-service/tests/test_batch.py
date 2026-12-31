import io
import wave
from types import SimpleNamespace

import numpy as np
import pytest

from app.batch import (
    MAX_MERGE_GAP_MS,
    AudioPiece,
    build_segment_rows,
    decode_wav,
    group_pieces,
    make_piece,
    parse_piece_object,
    validate_meeting_id,
)

SR = 16000


def wav_bytes(samples: int, value: int = 0) -> bytes:
    buf = io.BytesIO()
    with wave.open(buf, "wb") as w:
        w.setnchannels(1)
        w.setsampwidth(2)
        w.setframerate(SR)
        w.writeframes(np.full(samples, value, dtype="<i2").tobytes())
    return buf.getvalue()


def piece(tag: str, start_ms: int, duration_ms: int) -> AudioPiece:
    samples = SR * duration_ms // 1000
    name = f"meetings/m1/{tag}/{start_ms}.wav"
    return make_piece(name, tag, start_ms, wav_bytes(samples))


def test_validate_meeting_id():
    assert validate_meeting_id("abc-123_X") == "abc-123_X"
    for bad in ("", "a/b", "a b", "x" * 129, "../x"):
        with pytest.raises(ValueError):
            validate_meeting_id(bad)


def test_parse_piece_object():
    assert parse_piece_object("meetings/m1/tag-a/1700000000000.wav", "m1") == (
        "tag-a",
        1700000000000,
    )
    assert parse_piece_object("meetings/m1/tag-a/not.wav", "m1") is None
    assert parse_piece_object("meetings/other/tag-a/1.wav", "m1") is None


def test_decode_wav_pcm16_mono():
    pcm, rate = decode_wav(wav_bytes(4, 123))
    assert rate == SR
    assert pcm.tolist() == [123, 123, 123, 123]


def test_group_pieces_merges_only_within_gap():
    a = piece("t1", 0, 1000)
    b = piece("t1", 1500, 1000)  # starts 500 ms after a ends: merged
    c = piece("t1", 3001, 1000)  # 501 ms gap: separate run
    d = piece("t2", 0, 1000)
    runs = group_pieces([b, a, d, c])

    t1 = [r for r in runs if r.tag == "t1"]
    assert len(t1) == 2
    assert t1[0].pieces == (a, b)
    assert t1[0].start_ms == 0
    assert t1[1].pieces == (c,)


def test_group_pieces_boundary_exact_max_gap():
    a = piece("t1", 0, 1000)
    b = piece("t1", 1000 + MAX_MERGE_GAP_MS, 1000)
    runs = group_pieces([a, b])
    assert len(runs) == 1
    assert len(runs[0].pieces) == 2


def test_60s_pieces_join_and_keep_start_time():
    p1 = piece("t1", 1_000_000, 60_000)
    p2 = piece("t1", 1_060_000, 60_000)
    runs = group_pieces([p1, p2])
    assert len(runs) == 1
    assert runs[0].start_ms == 1_000_000
    assert len(runs[0].pcm16) == 2 * 60 * SR


def test_build_segment_rows_uses_unix_seconds_and_skips_blank():
    segs = [
        SimpleNamespace(start=0.5, end=1.5, text=" hello "),
        SimpleNamespace(start=1.5, end=2.0, text="  "),
        SimpleNamespace(start=2.0, end=3.0, text="world"),
    ]
    rows = build_segment_rows("m1", "tag-a", 1_700_000_000_000, segs, "medium")
    assert len(rows) == 2
    assert rows[0] == {
        "meeting_id": "m1",
        "mtb_id": None,
        "participant_id": "tag-a",
        "start_time": 1_700_000_000.5,
        "end_time": 1_700_000_001.5,
        "text": "hello",
        "is_final": True,
        "provider": "batch-medium",
    }
    assert rows[1]["start_time"] == 1_700_000_002.0
    assert rows[1]["end_time"] == 1_700_000_003.0
