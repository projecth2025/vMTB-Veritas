"""Environment-driven configuration for the stt-service.

All knobs are environment variables so the same image works for GPU and CPU
Cloud Run instances. Secrets/keys are never configured here.
"""

import os


class Settings:
    def __init__(self) -> None:
        self.host = os.environ.get("STT_HOST", "0.0.0.0")
        self.port = int(os.environ.get("STT_PORT", "9090"))
        self.log_level = os.environ.get("STT_LOG_LEVEL", "info")

        # Whisper model
        self.model = os.environ.get("STT_MODEL", "medium")
        # Language auto-detect by default; set e.g. STT_LANGUAGE=hi to force Hindi.
        self.language = os.environ.get("STT_LANGUAGE", "") or None
        self.beam_size = int(os.environ.get("STT_BEAM_SIZE", "1"))

        # Streaming policy
        self.sample_rate = int(os.environ.get("STT_SAMPLE_RATE", "16000"))
        self.chunk_threshold_seconds = float(os.environ.get("STT_CHUNK_SECONDS", "0.3"))
        self.min_commit_words = int(os.environ.get("STT_MIN_COMMIT_WORDS", "2"))
        # Hard cap on the in-memory audio buffer (seconds). Prevents unbounded
        # growth on long meetings when partials never stabilise.
        self.max_buffer_seconds = float(os.environ.get("STT_MAX_BUFFER_SECONDS", "600"))
        # Maximum wall-clock time between transcription runs (seconds).
        self.max_between_runs_seconds = float(os.environ.get("STT_MAX_RUN_GAP_SECONDS", "5.0"))

        # Close a WebSocket session after this many seconds of silence (no
        # audio frames, no messages). Orphaned connections would otherwise
        # hold a billable GPU instance until the platform timeout. 0 disables.
        self.idle_timeout_seconds = float(os.environ.get("STT_IDLE_TIMEOUT_SECONDS", "300"))

        # Compute
        self.device = os.environ.get("STT_DEVICE", "auto")  # auto | cpu | cuda
        self.compute_type = os.environ.get("STT_COMPUTE_TYPE", "auto")  # auto | float16 | int8 | float32

        # Batch transcription job (python -m app.batch)
        self.audio_bucket = os.environ.get("AUDIO_BUCKET", "")
        self.gcp_project_id = os.environ.get("GCP_PROJECT_ID", "")
        self.pubsub_topic = os.environ.get("PUBSUB_TOPIC", "meeting-transcripts")
        self.supabase_url = os.environ.get("SUPABASE_URL", "")
        self.supabase_service_role_key = os.environ.get("SUPABASE_SERVICE_ROLE_KEY", "")
        self.batch_beam_size = int(os.environ.get("STT_BATCH_BEAM_SIZE", "5"))
        self.batch_size = int(os.environ.get("STT_BATCH_SIZE", "8"))


settings = Settings()