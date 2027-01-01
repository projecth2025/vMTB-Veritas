# Meeting Transcription Pipeline — Architecture

Bridge-based transcription for Jitsi meetings in the vMTB Veritas platform.
Audio stays inside GCP; nothing audio-related leaves the project.

This is entirely separate from the document-AI pipeline
(`docs/DOCUMENT_AI_PIPELINE.md`), which anonymizes/summarizes *uploaded case
documents* and shares nothing with this pipeline. See also
`docs/JITSI_VM_OPERATIONS.md` (VM lifecycle, custom domain, cost model),
`docs/JITSI_TRANSCRIPTION_CONFIG.md` (Prosody/Jicofo wiring on the VM), and
`docs/GPU_ACCESS_MUMBAI.md` (standing GPU-region runbook — not yet executed;
these services currently run in `asia-southeast1`/Singapore).

```
                              ┌────────────────────────────────────────────┐
                              │                    GCP                      │
                              │                                            │
 Jitsi Video Bridge (JVB)     │                                            │
 (external, live on the VM)   │                                            │
 ───────────WS────────────────▶  opus-transcriber-proxy   (Cloud Run)      │
    JVB protocol:             │        │ decode Opus → PCM16 16k mono      │
    ping / start / media      │        │ per-participant STT connection    │
    (base64 Opus frames)      │        ▼                                   │
                              │  stt-service             (Cloud Run GPU)   │
                              │  faster-whisper (multilingual, medium)     │
                              │        │ partial / final segments          │
                              │        ▼                                   │
                              │  Supabase                                   │
                              │  meeting_transcript_segments (FINAL only)   │
                              │        │  meeting ends (WS close)           │
                              │        ▼                                   │
                              │  Pub/Sub  meeting.completed                 │
                              │        │  push                             │
                              │        ▼                                   │
                              │  transcript-worker       (Cloud Run)       │
                              │  claim → GCS artifacts → LLM MoM → COMPLETED│
                              └────────────────────────────────────────────┘
```

## Record mode and post-meeting batch transcription (issue #107)

The live streaming pipeline below is kept as the rollback path. After the
provisioning and switch-over steps in this document, the pipeline records
audio during the meeting and transcribes after it ends:

```
During the meeting — Jitsi VM (asia-south1)
  JVB ──ws://127.0.0.1:8095──▶ relay (opus-transcriber-proxy, PROVIDER=record, systemd)
                                decode Opus → 16 kHz PCM → WAV pieces per speaker (≤ 60 s)
                                └─ upload ▶ gs://vmtb-meeting-audio/meetings/<meeting_id>/<tag>/<start_ms>.wav

At meeting end — relay
  wait until this meeting's pieces are uploaded ▶ start Cloud Run job meeting-transcribe-job (MEETING_ID=<id>)

After the meeting — Cloud Run job, 1× L4 (asia-southeast1)
  create the PENDING row ▶ read the pieces ▶ faster-whisper with silence filter ▶ replace the segments ▶ publish meeting.completed

transcript-worker (only change: paged read)
  transcript files ▶ minutes ▶ COMPLETED ▶ stop VM          (same as today)
```

- No database migration is needed.
- Live captions are removed; the Jitsi prejoin screen shows a notice that the
  meeting is transcribed and that audio is kept for 7 days.
- `stt-service` and the Cloud Run relay stay deployed but unused (scaled to
  zero, no cost) as the rollback path.
- The audio bucket is private, in Mumbai, and its lifecycle rule deletes every
  object after 7 days. Audio is only stored in that bucket (no raw audio is
  kept locally after upload and the spool deletes each file once uploaded).
- After a session closes, the relay waits for that meeting's uploads, then
  waits 60 seconds before triggering the job. If a session with the same
  meeting id reconnects during that window, the trigger is skipped so a
  mid-meeting JVB reconnect does not transcribe a partial meeting.
- If the relay restarts with WAV pieces still in its spool, it uploads them on
  startup and triggers the job for each recovered meeting after the same
  settle check, so a VM stop between the meeting ending and the job trigger
  does not lose the meeting.

### Audio bucket (provision after merge)

| Setting | Value |
|---|---|
| Name | `vmtb-meeting-audio` |
| Project | `vmtb-new` |
| Location | `asia-south1` (Mumbai), Standard class |
| Uniform bucket-level access | on |
| Public access prevention | enforced |
| Object versioning | off |
| Soft delete | off (`--soft-delete-duration=0`) |
| Lifecycle | delete objects at age 7 days |
| Access | relay service account `roles/storage.objectCreator`; batch job service account `roles/storage.objectViewer`; no one else except project owners |

```bash
cat > lifecycle.json <<'EOF'
{"rule":[{"action":{"type":"Delete"},"condition":{"age":7}}]}
EOF
gcloud storage buckets create gs://vmtb-meeting-audio --project vmtb-new \
  --location asia-south1 --default-storage-class STANDARD \
  --uniform-bucket-level-access --public-access-prevention \
  --soft-delete-duration=0 --lifecycle-file=lifecycle.json
gcloud storage buckets add-iam-policy-binding gs://vmtb-meeting-audio \
  --member=serviceAccount:vmtb-meeting-relay@vmtb-new.iam.gserviceaccount.com \
  --role=roles/storage.objectCreator
gcloud storage buckets add-iam-policy-binding gs://vmtb-meeting-audio \
  --member=serviceAccount:vmtb-services@vmtb-new.iam.gserviceaccount.com \
  --role=roles/storage.objectViewer
```

### Batch job: `meeting-transcribe-job`

Entry point: `stt-service/app/batch.py` (`python -m app.batch`). The image is
the existing `stt-service/Dockerfile`, with `STT_MODEL` baked in at build time
through the `stt_model` workflow input. Deployment is done by
`.github/workflows/deploy-meeting-transcribe-job.yml`.

The job:

1. validates `MEETING_ID` (`^[A-Za-z0-9_-]{1,128}$`);
2. calls `ensure_meeting_transcript(p_meeting_id)`;
3. lists and reads `meetings/<MEETING_ID>/` pieces, groups by tag, merges
   consecutive pieces with a gap of at most 500 ms;
4. transcribes with `BatchedInferencePipeline` (1× L4, `STT_LANGUAGE` auto or
   forced, `beam_size=5`, `batch_size=8`, `vad_filter=True`);
5. deletes existing segments for the meeting and inserts new rows in batches
   of 500, using Unix-second start/end times so `transcript-worker` can match
   speakers to participant join/leave windows;
6. publishes `{"event":"meeting.completed","meeting_id":"<id>","mtb_id":null}`
   to `meeting-transcripts` (or publishes without transcribing when there is
   no audio);
7. on the final Cloud Run attempt (`CLOUD_RUN_TASK_ATTEMPT=1`), a failure calls
   `claim_meeting_transcript` and `fail_meeting_transcript`, marking the
   meeting `FAILED` instead of leaving it `PENDING`.

### Speed test and model choice

Before deploying the job, run the benchmark on a 30-minute mock discussion
(16 kHz mono PCM16 WAV, English/Hindi mix, no patient data) uploaded under
`gs://vmtb-meeting-audio/bench/`, with a hand-corrected 10-minute reference:

```bash
# Run as a one-off Cloud Run job execution with the same shape as the real job.
python scripts/bench.py --bucket vmtb-meeting-audio --prefix bench/ \
  --model medium --reference /path/to/reference.txt
python scripts/bench.py --bucket vmtb-meeting-audio --prefix bench/ \
  --model large-v3-turbo --reference /path/to/reference.txt
```

Compare word error rate (lower wins); if the lower-WER model's processing time
is more than twice the other's, choose the faster one. Pass the chosen model as
`stt_model` when running `Deploy meeting-transcribe-job`. To run the script as
a one-off Cloud Run job execution with the same shape (1× L4, 4 vCPU, 16 GiB,
`asia-southeast1`), deploy a temporary job from the same image with
`--command python --args=scripts/bench.py,--bucket,...,--model,...` and grant
it the same bucket-read access. Budget under ₹50 of GPU time for both models.

### Provisioning and rollout (after this PR is merged)

1. **Grant the job service account read access** to `vmtb-meeting-audio`
   (command above). The job runs as `vmtb-services@vmtb-new.iam.gserviceaccount.com`,
   which already reads the Supabase secrets and publishes to Pub/Sub.
2. **Check GPU quota and deploy the job:** make sure the Cloud Run L4 quota in
   `asia-southeast1` is at least 3 (one OCR job plus two meeting jobs at once;
   `stt-service` already used up to 3). Actions → **Deploy
   meeting-transcribe-job** → Run, with `stt_model` set to the benchmark
   choice. Nothing calls it yet.
3. **Deploy `transcript-worker`** with paging. It works in both modes.
4. **Create the relay service account** with only these roles:
   - `roles/storage.objectCreator` on `vmtb-meeting-audio`;
   - `roles/run.jobsExecutorWithOverrides` on `meeting-transcribe-job`;
   - `roles/logging.logWriter` and `roles/monitoring.metricWriter`.

   ```bash
   gcloud iam service-accounts create vmtb-meeting-relay --project vmtb-new \
     --display-name="vMTB meeting relay (record mode)"
   gcloud run jobs add-iam-policy-binding meeting-transcribe-job \
     --project vmtb-new --region asia-southeast1 \
     --member=serviceAccount:vmtb-meeting-relay@vmtb-new.iam.gserviceaccount.com \
     --role=roles/run.jobsExecutorWithOverrides
   gcloud projects add-iam-policy-binding vmtb-new \
     --member=serviceAccount:vmtb-meeting-relay@vmtb-new.iam.gserviceaccount.com \
     --role=roles/logging.logWriter
   gcloud projects add-iam-policy-binding vmtb-new \
     --member=serviceAccount:vmtb-meeting-relay@vmtb-new.iam.gserviceaccount.com \
     --role=roles/monitoring.metricWriter
   ```

   Check the VM's current account before switching and give the new account
   any other role the VM still needs. With the VM stopped:

   ```bash
   gcloud compute instances describe jitsi-vm --zone asia-south1-c --project vmtb-new \
     --format='value(serviceAccounts[].email)'
   gcloud compute instances set-service-account jitsi-vm --zone asia-south1-c \
     --project vmtb-new \
     --service-account vmtb-meeting-relay@vmtb-new.iam.gserviceaccount.com \
     --scopes cloud-platform
   ```

5. **Install the relay on the VM** as described in
   `docs/JITSI_VM_OPERATIONS.md` Part 4 (Node 20, `/opt/vmtb-relay`, user
   `vmtb-relay`, `/var/lib/vmtb-relay/spool`, `/etc/vmtb-relay.env`, systemd
   unit `vmtb-relay.service`). It listens on `127.0.0.1:8095` but is not used
   until Jicofo is switched.
6. **Switch:**
   - back up Jicofo config first:
     `sudo cp /etc/jitsi/jicofo/jicofo.conf /etc/jitsi/jicofo/jicofo.conf.pre-107`
   - point Jicofo's `url-template` at
     `ws://127.0.0.1:8095/transcribe?sessionId={{MEETING_ID}}&sendBack=false`
     and restart Jicofo;
   - set `WAKE_TRANSCRIPTION_SERVICES=false` on `jitsi-activation-backend` and
     deploy it;
   - deploy `jitsi-frontend` with the prejoin notice.
7. **Acceptance test** (4 speakers, 75 minutes, mock case, speech before 10
   min, around 30 min, and after 65 min with a planted fact): verify the
   meeting stays past 60 minutes, all 4 speakers and post-60-minute lines are
   present, the planted fact is in the minutes, no `stt-service` instance
   starts, CPU stays below 80%, and audio pieces exist for all speakers.
8. **Re-run a meeting within 7 days** (audio remains until the lifecycle
   rule deletes it):

   ```bash
   # First set its meeting_transcripts row back to PENDING.
   gcloud run jobs execute meeting-transcribe-job --region asia-southeast1 \
     --project vmtb-new --update-env-vars MEETING_ID=<id>
   ```

**Rollback:**

1. Restore the Jicofo config from the backup created during switch-over and
   restart Jicofo:

   ```bash
   sudo cp /etc/jitsi/jicofo/jicofo.conf.pre-107 /etc/jitsi/jicofo/jicofo.conf
   sudo systemctl restart jicofo
   ```

   If the backup is missing, set `url-template` back to the Cloud Run relay
   with the shared token:
   `wss://<PROXY_URL>/transcribe?sessionId={{MEETING_ID}}&sendBack=true&token=<JVB_AUTH_SECRET>`
   and restart Jicofo.
2. Set `WAKE_TRANSCRIPTION_SERVICES=true` on the activation backend.

## Components

| Component | Language | Where it lives | Job |
|---|---|---|---|
| JVB (external) | — | not in this repo | Owns the meeting; speaks the bridge-based transcription protocol |
| `opus-transcriber-proxy` | TypeScript | `opus-transcriber-proxy/` | Accepts one WebSocket per meeting, decodes participant-tagged Opus → PCM16, streams to STT, persists final segments, publishes the completion event |
| `stt-service` | Python/FastAPI | `stt-service/` | WhisperLive-compatible streaming endpoint backed by faster-whisper (multilingual `medium`), committed-prefix streaming policy |
| Supabase | SQL | `main/supabase/migrations/20260820_meeting_transcripts.sql` | `meeting_transcripts` (status, GCS key, MoM) + `meeting_transcript_segments` (final segments) + RPCs |
| `transcript-worker` | TypeScript | `transcript-worker/` | Claims meetings idempotently, uploads artifacts to GCS, generates MoM via an OpenAI-compatible LLM, marks COMPLETED |
| Google Cloud | — | infra | Cloud Run (+GPU), Pub/Sub, GCS, Artifact Registry, Secret Manager |

## Identity model

`meeting_id` is the JVB transcription session id: the value Jicofo substitutes
into `jicofo.transcription.url-template` for `{{MEETING_ID}}`. It is an opaque
TEXT (the Jitsi conference meeting id) and is **not** `meeting_sessions.id` and
**not** `mtb_id`. The proxy writes `mtb_id` as NULL (it never learns the MTB).
Reconciliation is now implemented as a lazy join-on-time-window, in the
`get_mtb_transcripts` RPC below — not yet live, see that entry.

## Data flow, in detail

1. **Start.** A user clicks *Start meeting* in `main/` → `jitsi-frontend`
   MeetingPage polls `POST /start-jitsi` (existing `jitsi-activation-backend`)
   and joins `meet.vmtb.in/<room>`. JVB begins transcription (see
   `docs/JITSI_TRANSCRIPTION_CONFIG.md` for the JVB-side wiring) and opens
   `ws://<proxy>/transcribe?sessionId={{MEETING_ID}}&sendBack=true&token=<JVB_AUTH_SECRET>`.

2. **Real time.** JVB sends `start`/`media` events. The proxy creates one
   OutgoingConnection per participant tag (own Opus decoder + own STT
   connection), decodes to mono PCM16 @ 16 kHz, and forwards in 60 ms chunks.
   `stt-service` transcribes with a committed-prefix policy: it emits
   `partial` for the unstable tail and `final` for committed, non-overlapping
   segments. The proxy persists **only `final` segments** to Supabase and, when
   `sendBack=true`, echoes results to JVB for captions.

3. **Failure isolation.** STT / Supabase / Pub/Sub failures are logged and
   swallowed by the proxy — transcription degrades but never breaks the
   meeting. In record mode the audio is written only to the private
   `vmtb-meeting-audio` bucket (Mumbai) and deleted automatically after 7 days;
   the old live mode exists only in memory. The relay deletes each local spool
   file after a successful upload.

4. **End of meeting.** JVB closes the WebSocket. The proxy ensures the
   `meeting_transcripts` row exists (PENDING), then publishes
   `meeting.completed {meeting_id, mtb_id:null}` to Pub/Sub.

5. **Post-processing.** `transcript-worker` (triggered by the Pub/Sub push
   subscription) atomically claims the meeting (`PENDING → PROCESSING`, or
   reclaims a `PROCESSING` row whose lease expired — see *Status machine*),
   reads the ordered segments, uploads `transcript-v1.json`/`.txt` to
   `gs://<bucket>/meetings/<meeting_id>/transcript/`, optionally generates MoM
   via LLM, then marks `COMPLETED` with the object key and MoM. Failures are
   recorded as `FAILED` and acked; only infra failures nack for redelivery.

## Status machine

```
                proxy (ensure)         worker (claim)        worker
   (none) ──▶ PENDING ────────────▶ PROCESSING ──────────▶ COMPLETED
                                        │  ▲
                                        │  └── lease expired: reclaim (attempts+1)
                                        └─(error / attempts exhausted)──▶ FAILED
```

- `ensure_meeting_transcript` — idempotent insert (proxy)
- `claim_meeting_transcript` — atomic PENDING→PROCESSING lock, **or**
  PROCESSING with an **expired lease** (worker)
- `complete_meeting_transcript` — PROCESSING→COMPLETED (worker)
- `fail_meeting_transcript` — PROCESSING→FAILED (worker)

All transitions are single-source-of-truth RPCs, so the proxy and worker can
never disagree about a meeting's state.

**Lease and attempts** (`main/supabase/migrations/20261125_meeting_transcript_lease.sql`):

A worker can die between claim and complete/fail — Cloud Run instance
replacement, a request timeout, OOM, or a deploy landing mid-request. Before
the lease, `claim` only accepted `PENDING`, so that row stayed `PROCESSING`
forever: every Pub/Sub redelivery got "no row" back, was **acked** as
"already processed", and the minutes were never produced.

- `claim_meeting_transcript` now also accepts a `PROCESSING` row whose
  `claimed_at` is older than the lease (600 s — above the worker's 600 s
  Cloud Run request timeout). Each claim stamps a fresh `claimed_at`, bumps
  `attempts`, and returns the row as a **claim token**.
- `complete_meeting_transcript` / `fail_meeting_transcript` take that token
  (`p_claimed_at`) and only act when it still matches, so a worker presumed
  dead cannot overwrite a newer attempt's result.
- After `meeting_transcript_max_attempts()` (3) claims, `claim` marks the row
  `FAILED` with a clear message instead of retrying forever.

Reclaiming needs a delivery that arrives **after** the lease expires, so a
refused claim is split by the row's status:

- `COMPLETED` / `FAILED` / no row → ack (200).
- still `PROCESSING` (another delivery's live lease) → **503, not acked**. If
  that worker died, this message is the only thing left that can reclaim the
  job. The subscription's retry backoff (60–600 s, 10 attempts, about 1 h —
  `.github/workflows/deploy-transcript-worker.yml`) outlasts the lease, so a
  later retry reclaims it. Without that backoff the retries all land inside the
  lease and the message is dead-lettered instead.

So the row ends `COMPLETED` or `FAILED` instead of staying in `PROCESSING`, as
long as the subscription carries that retry policy.

Rollout: apply the migration first (`p_claimed_at` defaults to NULL, so the
worker already deployed keeps completing jobs), then deploy the worker via its
workflow, which also updates the subscription. Follow-up once that is live:
make `p_claimed_at` required.

Scenario tests: `main/supabase/tests/meeting_transcript_lease_test.sql`. Run
them against a throwaway local Postgres (steps in its header), never the
linked production project.

**`get_mtb_transcripts(p_mtb_id UUID)`** (`SECURITY DEFINER`, read side,
`main/supabase/migrations/20260924_get_mtb_transcripts_session_link.sql`) —
the read RPC behind `main/`'s Meeting History UI (`useMeetingHistory`,
`MeetingDetail.tsx`). Gates on owner-or-member of `p_mtb_id` (MTB owners
aren't in `mtb_members`, so both are checked); this replaces an earlier
version of the function that had no access gate at all and returned any
MTB's transcripts to any authenticated caller who guessed the UUID. On each
call it first auto-links any still-NULL `mtb_id` transcript to this MTB by
matching `meeting_transcripts.started_at` against that MTB's
`meeting_sessions` window (session start − 5 min through session end + 60
min, nearest match), then returns every row now linked to `p_mtb_id`
including `session_id` (the matched `meeting_sessions.id`, since
`meeting_id` is the opaque JVB id and never equals it) so the frontend can
join without guessing. **Not yet applied to the live database** (last
checked 2026-09-25 against project `gwvqxetjheveelqrkjhg` — the file exists
in this repo but `list_migrations` doesn't show it; until it's applied, the
Meeting History UI still gets zero rows back and the old, ungated version of
this RPC — if it's the one actually live — remains in effect.

## Meeting session liveness (issue #67)

`meeting_sessions.status` only stores `active` or `ended`. The third real
state — **stale**, every tab gone without a clean leave — used to be stored
nowhere, so each reader rebuilt it with its own rule (2-minute cut-offs in
`main/`, 3-minute in the worker and the reaper, none at all on the meeting
detail page). Three consequences, all real: a ghost row showing "Meeting in
progress" forever, screens that disagreed, and — because the whole room shares
one row — **any** participant's leave setting `status='ended'` for everyone,
after which a late joiner inserted a *second* session row for the same room
and the history split in two.

Defined once, in `main/supabase/migrations/20261128_issue67_meeting_session_liveness.sql`:

- **`public.meeting_session_status`** — `meeting_sessions` plus
  `effective_status` = `live` / `stale` / `ended`, from one 3-minute
  cut-off (6 missed heartbeats at a 30 s interval). Every reader that can
  reach PostgREST reads it: `useActiveMeeting`, `MeetingDetail`,
  `useMeetingHistory`, and — since issue #92 — the `session_sync` action of
  the `meeting_participant_identity` Edge Function, which is what
  jitsi-frontend's join-or-create calls (the widget no longer queries the
  view itself; with RLS on `meeting_sessions` it could not). The two money
  paths — transcript-worker's `hasActiveSession` and the backend's
  `has_active_meeting` — keep their own visible predicate (a browser
  heartbeat is a hint, not proof, wherever it drives a billable VM) but with
  the *same* constant: `VM_ACTIVE_GRACE_MINUTES` / `VM_HEARTBEAT_GRACE_MINUTES`,
  both 3, both documented as pointing here.

- **The session is only ever ended by the server.** On leave the browser
  asks the `meeting_participant_identity` Edge Function to close its own
  `meeting_participants` row (`participant_leave` action) and stops its
  heartbeats — nothing else, and it still cannot write the row directly
  since issue #92 turned RLS on. It cannot prove the room is empty (participant
  rows only exist for people who bound a ticket), so letting it end the
  session is exactly what made one person's leave kill the meeting for
  everyone. `_expire_stale_meeting_sessions()` closes it once the heartbeats
  stop, within the same 3-minute grace the VM guards already wait out.
  `meeting_participants.last_heartbeat` (new column, refreshed every 30 s by
  the same Edge Function's `session_heartbeat` action on behalf of the
  browser that owns the row) is what lets the reaper tell a live tab
  from a dead one.

- **`public._expire_stale_meeting_sessions()`** — the server-side reaper. It
  ends sessions whose freshest heartbeat is older than the cut-off, stamps
  `ended_at` at the last heartbeat, recomputes `total_duration_seconds` and
  closes the participant rows left open (`left_reason = 'stale'`). It is run
  once by the migration (which repairs the known ghost) and then piggy-backed
  on calls that already happen — every browser heartbeat (trigger) and every
  `get_mtb_transcripts` read (the RPC behind the history and detail pages) —
  instead of adding `pg_cron` or a Cloud Scheduler job. Same trick as
  `_expire_stale_runs` for case runs.

Rollout order: apply the migration **before** deploying jitsi-frontend and
`main/`. Both now read `meeting_session_status`; until the view exists those
queries fail and join-or-create falls through to inserting a new session row.

Lifecycle:

```
 [*] ── first participant joins (row inserted) ──▶ active
        active ── heartbeat every 30 s (session + own participant row) ──▶ active
        active ── a participant leaves ──▶ that row gets left_at; session unchanged
        active ── every tab gone > 3 min ──▶ stale ──▶ reaper ──▶ ended
```

## Storage

- **Supabase** holds the live segment table (used by realtime/UI) and the
  meeting-level row with the GCS pointer + MoM.
- **GCS** holds the canonical, versioned artifacts:
  `meetings/<meeting_id>/transcript/transcript-v{version}.{json,txt}`.

## Environment variables (pipeline services)

### `opus-transcriber-proxy`

| Var | Default | Purpose |
|---|---|---|
| `HOST` / `PORT` | `0.0.0.0` / `8080` | Bind |
| `LOG_LEVEL` | `info` | pino log level |
| `PROVIDER` | `self-hosted` | `self-hosted`, `dummy` (offline/local-dev), or `record` (VM relay) |
| `STT_WS_URL` | — | WS URL of `stt-service` (required for `self-hosted`) |
| `STT_SAMPLE_RATE` | `16000` | PCM sample rate sent to STT |
| `STT_CHUNK_MS` | `60` | ms of PCM buffered before forwarding |
| `STT_USE_ID_TOKEN` | `false` | Attach a Google ID token to the STT WS connection (for a non-public STT deploy) |
| `STT_DRAIN_TIMEOUT_MS` | `10000` | Max wait for the STT end-of-stream flush on meeting close |
| `STT_WARM_INTERVAL_MS` | `120000` | Authenticated `GET /ready` pings while a session is open (keeps the scale-to-zero STT instance warm). `0` disables (also forced to `0` in record mode) |
| `AUDIO_BUCKET` | — | Record mode: GCS bucket for WAV pieces (`vmtb-meeting-audio`) |
| `AUDIO_SPOOL_DIR` | `/var/lib/vmtb-relay/spool` | Record mode: local spool directory on the VM |
| `TRANSCRIBE_JOB` | — | Record mode: Cloud Run job resource, e.g. `projects/vmtb-new/locations/asia-southeast1/jobs/meeting-transcribe-job` |
| `PERSISTENCE` | `supabase` | `supabase` or `none` |
| `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY` | — | Required when `PERSISTENCE=supabase` |
| `GCP_PROJECT_ID`, `PUBSUB_TOPIC` | — | For publishing `meeting.completed` |
| `PUBSUB_EMULATOR_HOST` | — | Local Pub/Sub emulator override |
| `MAX_SESSION_ID_LENGTH` | `128` | Session id length guard |

### `stt-service`

| Var | Default | Purpose |
|---|---|---|
| `STT_HOST` / `STT_PORT` | `0.0.0.0` / `9090` | Bind |
| `STT_LOG_LEVEL` | `info` | uvicorn log level |
| `STT_MODEL` | `medium` | Whisper model size — multilingual, required for Indian-language support; do not swap in `small.en` |
| `STT_LANGUAGE` | *(auto)* | Force a language code |
| `STT_BEAM_SIZE` | `1` | Beam size |
| `STT_SAMPLE_RATE` | `16000` | Expected PCM sample rate |
| `STT_CHUNK_SECONDS` | `0.3` | Min audio between transcription runs |
| `STT_MIN_COMMIT_WORDS` | `2` | Min words before committing a prefix |
| `STT_MAX_BUFFER_SECONDS` | `600` | Hard cap on in-memory audio buffer |
| `STT_MAX_RUN_GAP_SECONDS` | `5.0` | Max wall-clock gap forcing a transcription run |
| `STT_IDLE_TIMEOUT_SECONDS` | `300` | Close the WS after this many seconds of silence (`0` disables) — prevents an orphaned connection holding a billable GPU |
| `STT_DEVICE` | `auto` | `auto`/`cpu`/`cuda` |
| `STT_COMPUTE_TYPE` | `auto` | `auto` (→ float16 GPU / int8 CPU) / `float16` / `int8` / `float32` |
| `AUDIO_BUCKET` | — | Batch job: bucket containing `meetings/<meeting_id>/` pieces |
| `GCP_PROJECT_ID`, `PUBSUB_TOPIC` | — / `meeting-transcripts` | Batch job: project and topic for the completion event |
| `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY` | — | Batch job: Supabase REST credentials |
| `STT_BATCH_BEAM_SIZE` / `STT_BATCH_SIZE` | `5` / `8` | Batch transcription decoding/batch settings |

### `transcript-worker`

| Var | Default | Purpose |
|---|---|---|
| `HOST` / `PORT` | `0.0.0.0` / `8080` | Bind |
| `LOG_LEVEL` | `info` | pino level |
| `SUPABASE_URL`, `SUPABASE_SERVICE_ROLE_KEY` | — | Required |
| `GCS_BUCKET` | — | Required; transcript artifact bucket |
| `GCP_PROJECT_ID` | `""` | ADC project hint |
| `PUBSUB_PUSH_TOKEN` | `""` (disables auth) | Must match the push subscription's token |
| `LLM_PROVIDER` | `none` | `none`, `vertex` (production; Vertex AI Chat Completions + ADC, no API key), or an OpenAI-compatible provider name |
| `LLM_BASE_URL` | *(from provider)* | Vertex: `https://aiplatform.googleapis.com/v1/projects/{id}/locations/global/endpoints/openapi` when `GCP_PROJECT_ID` set; else AI Studio OpenAI-compatible URL |
| `LLM_API_KEY` | — | Only for non-vertex providers (Vertex uses ADC / `roles/aiplatform.user`) |
| `LLM_MODEL` | *(from provider)* | Vertex: `google/gemini-3.1-flash-lite` (cheapest stable Flash-Lite; `google/` prefix required on Vertex) |
| `VERTEX_LOCATION` | `global` | Vertex location in the base URL (global endpoint = same list price as regional) |
| `JITSI_ACTIVATOR_URL` | `""` (disabled) | After completing a meeting, POSTs `{url}/stop-jitsi` so the VM isn't left billing — see `docs/JITSI_VM_OPERATIONS.md`. The backend applies its own idle guards unless `force=true` is passed, so the worker's stop goes through the same decision as the reaper |
| `VM_STOP_MAX_WAIT_MS` | `240000` | Within one push delivery, how long the worker re-checks live-session heartbeats and retries `/stop-jitsi` (must stay under the Cloud Run request timeout, **600s**) |
| `VM_STOP_POLL_INTERVAL_MS` | `15000` | Delay between live-session rechecks / stop retries |

## Trade-offs and notes

- **One guarded stop decision.** The worker's `stopVmIfQuiet` and the scheduled
  `/reap-idle` both end at `POST /stop-jitsi`, which runs the same five guards
  (`evaluate_stop_guards` in `jitsi-activation-backend/main.py`) the reaper
  does. Every automatic stop therefore sees the same signals — waiting-room
  polls, heartbeats and VM traffic — instead of each stopper keeping its own
  view. A caller that genuinely means it passes `force=true`. The cost: right
  after a meeting the traffic guard still counts that meeting (and short
  meetings also trip the boot-grace / waiting-room guards), so the worker's
  stop is usually skipped and the reaper stops the VM instead — about
  `VM_IDLE_MINUTES` (10) plus up to one 30-min scheduler tick after the
  meeting, versus ~3–4 min before. On the `e2-medium` VM that is a few cents
  per meeting. It relies on the `vmtb-reap-idle` Cloud Scheduler job existing.
- **Only FINAL segments are stored** in Supabase — clean, non-duplicated
  utterance records; interim results live only in proxy memory.
- **Artifacts are generated post-meeting**, not during it, keeping the
  real-time path minimal.
- **MoM is best-effort** — LLM config is optional; meetings complete with a
  null MoM when no LLM is configured.
- **MVP scope**: `mtb_id` is written NULL by the proxy and only gets
  backfilled lazily per-MTB, on the first `get_mtb_transcripts` call for
  that MTB (not yet live — see that RPC above); JVB not run inside this
  repo; no realtime UI wiring yet (the segments table is already in the
  `supabase_realtime` publication for a future live-transcript feature).