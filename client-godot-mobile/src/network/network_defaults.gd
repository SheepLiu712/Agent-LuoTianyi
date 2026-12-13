extends RefCounted
## Mobile network policy in one place: timeouts, page sizes and reconnect pace.
## Values mirror the shipped desktop client where the server contract requires
## the same behaviour, but this project never imports its code.

const HTTP_TIMEOUT_SECONDS := 15.0
const MAX_HTTP_BODY_BYTES := 8 * 1024 * 1024

const CONNECT_TIMEOUT_MS := 8000
const AUTH_TIMEOUT_MS := 15000
const HEARTBEAT_INTERVAL_MS := 10000
const HEARTBEAT_RESPONSE_TIMEOUT_MS := 15000
const IDLE_TIMEOUT_MS := 35000
const RECONNECT_BASE_MS := 2000
const RECONNECT_MAX_MS := 30000

const CLIENT_MSG_ID_BYTES := 16
const PENDING_ACK_TIMEOUT_MS := 20000
const MAX_TEXT_LENGTH := 2000

const HISTORY_PAGE_SIZE := 30
const HISTORY_MAX_PAGE_SIZE := 200
const HISTORY_FIRST_SCREEN_SIZE := 30
