$version: "2"

namespace tv.kenley.helios.device

use tv.kenley.helios.control#InterfaceName
use tv.kenley.helios.control#MetricsOutputState
use tv.kenley.helios.control#MetricsTransport
use tv.kenley.helios.control#StreamId
use tv.kenley.helios.control#StreamSessionId
use tv.kenley.helios.contract#DateTime

/// The events a device publishes to the cloud (LLD 15; HLD section 7.1). Not an HTTP API: each
/// operation is one event type, published with QoS 1 to `helios/<thing>/evt/<module>` in
/// Helios's envelope `{"v", "id", "correlation_id", "ts", "thing", "module", "type", "payload"}`,
/// with the input below as `payload`. `correlation_id` is a command's ID on a response; on an
/// event it is null (Helios always sends the member). Events have no answer.
///
/// Field names are snake_case, as Helios's shadows and commands use. Receivers ignore members
/// they don't know, so new optional members can be added within `v` 1.
service HeliosDeviceEvents {
    version: "2026-12-28"
    operations: [
        StreamMetrics
    ]
}

// --- stream --------------------------------------------------------------------------------

/// `stream.metrics` on `helios/<thing>/evt/stream` (LLD 15, section 4.3): one window of a live
/// stream's figures. Helios samples every second and sends a window every `metrics_interval_s`
/// (default 10 s) while the stream is live, and a last one (`final`) when it stops. A window
/// sent twice (QoS 1) has the same `session_id` and `seq`. Links are named by interface, never
/// by address. The payload stays under 5 KB.
operation StreamMetrics {
    input: StreamMetricsEvent
}

structure StreamMetricsEvent {
    @required
    stream_id: StreamId

    /// The live session: from the stream going live to it stopping. An encoder restart inside
    /// a live stream keeps it.
    @required
    session_id: StreamSessionId

    /// The window's number in the session, from 0. A missing number is a window that was lost.
    @required
    seq: WindowSeq

    @required
    window: MetricsWindow

    /// The session's last window: the stream stopped.
    final: Boolean = false

    /// The encoder's figures; absent while it reports none (belacoder and ceracoder don't).
    encoder: EncoderMetrics

    /// The RTMP source's bitrate, kbps (an RTMP-ingest stream).
    source_kbps: MetricRange

    @required
    output: OutputMetrics
}

@range(min: 0)
long WindowSeq

structure MetricsWindow {
    /// When the window's first sample was taken (the device's clock).
    @required
    start: DateTime

    @required
    @range(min: 1000, max: 60000)
    duration_ms: Integer

    /// How many samples went into it (one a second); 0 when there were none.
    @required
    @range(min: 0, max: 60)
    samples: Integer
}

/// A figure's minimum, average and maximum over the window's samples.
structure MetricRange {
    @required
    min: Double

    @required
    avg: Double

    @required
    max: Double
}

structure EncoderMetrics {
    /// ffmpeg, belacoder or ceracoder. New kinds may be added.
    @required
    kind: String

    fps: MetricRange

    bitrate_kbps: MetricRange

    /// Frames dropped during the window.
    @range(min: 0)
    drop_frames: Long

    /// Frames duplicated during the window.
    @range(min: 0)
    dup_frames: Long

    /// Encoding speed, as a multiple of real time.
    speed: MetricRange
}

structure OutputMetrics {
    /// The output's name in the device's `helios.toml`.
    @required
    id: StreamId

    @required
    transport: MetricsTransport

    /// The output's state at the end of the window.
    @required
    state: MetricsOutputState

    /// The latency SRT negotiated with the receiver, ms (SRTLA).
    @range(min: 0)
    negotiated_latency_ms: Integer

    /// Links connected (SRTLA), lowest and highest during the window.
    active_links: LinkCountRange

    /// Links the output has (SRTLA), connected or not.
    @range(min: 0)
    total_links: Integer

    /// One entry per link (SRTLA), at most 6: the device leaves out the rest to keep the
    /// payload under 5 KB. Empty for an SRT output.
    @required
    links: LinkMetricsList
}

structure LinkCountRange {
    @required
    @range(min: 0)
    min: Integer

    @required
    @range(min: 0)
    max: Integer
}

@length(max: 6)
list LinkMetricsList {
    member: LinkMetrics
}

structure LinkMetrics {
    @required
    interface: InterfaceName

    /// What the device thinks the interface is: ethernet, wifi, cellular, virtual or other.
    @required
    kind: String

    /// Seconds of the window the link was connected.
    @required
    @range(min: 0, max: 60)
    connected_s: Integer

    /// Seconds of the window srtla_send marked it weak.
    @range(min: 0, max: 60)
    weak_s: Integer

    /// Times it timed out during the window.
    @range(min: 0)
    timed_out: Integer

    rtt_ms: MetricRange

    /// srtla_send's lowest RTT seen on the link, ms: its baseline.
    @range(min: 0)
    rtt_min_ms: Integer

    bitrate_kbps: MetricRange

    /// srtla_send's congestion window, packets.
    window: MetricRange

    /// Packets in flight.
    in_flight: MetricRange

    /// NAKs received during the window.
    @range(min: 0)
    naks: Long

    /// Congestion-control loss, per mille.
    cc_loss_permille: MetricRange

    /// Bytes the interface sent during the window (all traffic, from the kernel's counters).
    @range(min: 0)
    tx_bytes: Long

    /// Packets the interface dropped on send during the window.
    @range(min: 0)
    tx_dropped: Long

    /// A counter went backwards during the window (srtla_send or the interface restarted):
    /// the counts above cover only the time since.
    reset: Boolean = false

    /// The Wi-Fi signal at the end of the window, dBm (a Wi-Fi link).
    wifi_signal_dbm: Integer

    /// The interface's shaping rate at the end of the window, kbps, when it's shaped.
    @range(min: 0)
    shaping_rate_kbps: Integer
}
