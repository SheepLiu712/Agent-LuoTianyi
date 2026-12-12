extends RefCounted
## Shared buffering, stream and playback limits for audio playback nodes.

const PLAYBACK_SPEEDS: Array[float] = [0.8, 1.0, 1.25, 1.5]
const GENERATOR_BUFFER_SECONDS := 0.25
const USER_GENERATOR_BUFFER_SECONDS := 0.4
const START_BUFFER_SECONDS := 0.08
const RECEIVE_TIMEOUT_MS := 60000
const IDLE_WAIT_TIMEOUT_MS := 2000
const MAX_ACTIVE_STREAMS := 16
const MAX_QUEUED_PCM_BYTES := 16 * 1024 * 1024
const READ_CHUNK_BYTES := 65536
const APPEND_CHUNK_BYTES := 4096
const PUSH_CHUNK_FRAMES := 16384
const DRAIN_MARGIN_MS := 10
const MAX_BASE64_AUDIO_CHARS := 12 * 1024 * 1024
const MAX_VOLUME_GAIN := 100.0 / 70.0
const MOUTH_CLOSED := -1.0
const MOUTH_GAIN := 3.0
const USER_PLAYBACK_TAIL_MS := 150
