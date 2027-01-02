$version: "2"

namespace tv.kenley.helios.control

use tv.kenley.helios.contract#DateTime
use tv.kenley.helios.contract#DeviceId
use tv.kenley.helios.contract#DeviceNotFound

// Stream metrics (LLD 15): what the cloud keeps from the devices' `stream.metrics` events
// (HeliosDeviceEvents, events.smithy). A session is one live run of a stream; a window is one
// event, normally 10 s. Session summaries are kept 28 days and windows 14 days. These reads
// come from the cloud's store, not the device, so they work while it's offline, and a stream
// the device no longer has still has its sessions until they expire.

/// Lists a stream's metrics sessions, newest first. Empty when the stream has none (it hasn't
/// been live in the last 28 days, or its device's Helios predates the metrics).
@readonly
@paginated(inputToken: "nextToken", outputToken: "nextToken", pageSize: "maxResults", items: "sessions")
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/streams/{streamId}/sessions", code: 200)
@operationGroup(group: "stream.view")
operation ListStreamSessions {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        @httpLabel
        streamId: StreamId

        @httpQuery("nextToken")
        nextToken: String

        @httpQuery("maxResults")
        @range(min: 1, max: 100)
        maxResults: Integer
    }

    output := {
        @required
        sessions: StreamSessionList

        nextToken: String
    }

    errors: [
        DeviceNotFound
    ]
}

/// Gets one metrics session of a stream (the latest by default) and, with `windows`, its
/// windows in order. `afterSeq` gives only the windows after that one, for a client that
/// follows a live session; `step` merges windows into buckets for a long one. A page holds at
/// most 500 windows or buckets.
@readonly
@paginated(inputToken: "nextToken", outputToken: "nextToken", pageSize: "maxResults", items: "windows")
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/streams/{streamId}/metrics", code: 200)
@operationGroup(group: "stream.view")
operation GetStreamMetrics {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        @httpLabel
        streamId: StreamId

        /// The session; the stream's latest when absent.
        @httpQuery("sessionId")
        sessionId: StreamSessionId

        /// Whether to include the session's windows.
        @httpQuery("windows")
        windows: Boolean

        /// Only windows with a higher `seq`.
        @httpQuery("afterSeq")
        @range(min: 0)
        afterSeq: Long

        /// Merges windows into buckets of this length. Absent: each window as sent.
        @httpQuery("step")
        step: MetricsStep

        @httpQuery("nextToken")
        nextToken: String

        @httpQuery("maxResults")
        @range(min: 1, max: 500)
        maxResults: Integer
    }

    output := {
        @required
        session: StreamSession

        /// Present when `windows` was asked for. Empty when the session's windows have expired
        /// (14 days) or none came after `afterSeq`.
        windows: MetricsWindowList

        nextToken: String
    }

    errors: [
        DeviceNotFound
        StreamSessionNotFound
    ]
}

// --- Shapes --------------------------------------------------------------------------------

/// A live session's ID: a ULID the device makes when the stream goes live.
@pattern("^[0-9A-HJKMNP-TV-Z]{26}$")
string StreamSessionId

enum MetricsStep {
    TEN_SECONDS = "10s"
    ONE_MINUTE = "1m"
    FIVE_MINUTES = "5m"
}

/// How an output sends: SRT, or SRTLA (bonded, through srtla_send).
enum MetricsTransport {
    SRT = "srt"
    SRTLA = "srtla"
}

/// An output's state (LLD 4, section 5.3). New states may be added.
enum MetricsOutputState {
    STARTING = "starting"
    UP = "up"
    DEGRADED = "degraded"
    DOWN = "down"
    NO_UPLINKS = "no_uplinks"
}

list StreamSessionList {
    member: StreamSession
}

/// A session's summary, kept up to date as its windows arrive.
structure StreamSession {
    @required
    sessionId: StreamSessionId

    @required
    streamId: StreamId

    /// The output's name in the device's `helios.toml`.
    outputId: String

    transport: MetricsTransport

    /// When its first window started.
    @required
    startedAt: DateTime

    /// When its latest window ended.
    @required
    lastWindowAt: DateTime

    /// When it ended: its final window's end. Absent while it's live, or if the final window
    /// never came (the device lost power or connection): `lastWindowAt` then is the last known.
    endedAt: DateTime

    /// Windows received, and windows missing (gaps in `seq` up to the latest).
    @required
    windowsReceived: Long

    @required
    windowsMissing: Long

    /// Whether its windows are still kept (14 days); the summary is kept 28.
    @required
    windowsAvailable: Boolean

    /// Seconds the windows received cover.
    @required
    liveSeconds: Long

    /// The encoder's bitrate: average over the session and highest window maximum, kbps.
    encoderBitrateKbps: MetricSummary

    droppedFrames: Long

    /// The highest RTT any link had, ms.
    maxLinkRttMs: Double

    totalNaks: Long

    /// Seconds with fewer links connected than the output has.
    degradedLinkSeconds: Long

    /// Seconds in each output state, by state.
    stateSeconds: StateSecondsMap

    /// Each link seen during the session.
    @required
    links: SessionLinkList
}

structure MetricSummary {
    @required
    avg: Double

    @required
    max: Double
}

map StateSecondsMap {
    key: String
    value: Long
}

list SessionLinkList {
    member: SessionLink
}

structure SessionLink {
    @required
    interface: InterfaceName

    @required
    kind: String

    @required
    connectedSeconds: Long

    weakSeconds: Long

    /// Average and highest RTT, ms.
    rttMs: MetricSummary

    /// Average and highest bitrate, kbps.
    bitrateKbps: MetricSummary

    naks: Long

    txBytes: Long
}

list MetricsWindowList {
    member: MetricsWindowEntry
}

/// One window as the device sent it, or with `step` a bucket of them: ranges merged (the
/// lowest minimum, the highest maximum, averages weighted by samples) and counts added.
structure MetricsWindowEntry {
    /// The window's `seq`, or a bucket's first.
    @required
    seq: Long

    /// Windows in it: 1 without `step`.
    @required
    windows: Integer

    @required
    start: DateTime

    @required
    durationMs: Long

    @required
    samples: Integer

    final: Boolean

    encoder: WindowEncoder

    sourceKbps: WindowRange

    /// The output's state at the end of the window (a bucket's last).
    @required
    state: MetricsOutputState

    negotiatedLatencyMs: Integer

    activeLinks: WindowLinkCount

    totalLinks: Integer

    @required
    links: WindowLinkList
}

structure WindowRange {
    @required
    min: Double

    @required
    avg: Double

    @required
    max: Double
}

structure WindowLinkCount {
    @required
    min: Integer

    @required
    max: Integer
}

structure WindowEncoder {
    @required
    kind: String

    fps: WindowRange

    bitrateKbps: WindowRange

    dropFrames: Long

    dupFrames: Long

    speed: WindowRange
}

list WindowLinkList {
    member: WindowLink
}

structure WindowLink {
    @required
    interface: InterfaceName

    @required
    kind: String

    @required
    connectedSeconds: Integer

    weakSeconds: Integer

    timedOut: Integer

    rttMs: WindowRange

    rttMinMs: Integer

    bitrateKbps: WindowRange

    window: WindowRange

    inFlight: WindowRange

    naks: Long

    ccLossPermille: WindowRange

    txBytes: Long

    txDropped: Long

    /// A counter went backwards in the window: the counts cover only the time since.
    reset: Boolean

    wifiSignalDbm: Integer

    shapingRateKbps: Integer
}

/// No metrics session matches: the stream has none in the last 28 days, or `sessionId` isn't
/// one of its sessions.
@error("client")
@httpError(404)
structure StreamSessionNotFound {
    message: String
}
