$version: "2"

// Every Control operation names the group a token's caller needs for it (Helios LLD 16,
// section 13), so helios-cloud can read its access rules from this model.
metadata validators = [
    {
        name: "EmitEachSelector"
        id: "MissingOperationGroup"
        severity: "DANGER"
        message: "Every Control API operation needs @operationGroup"
        configuration: {
            selector: "service[id=tv.kenley.helios.control#HeliosControl] ~> operation :not([trait|tv.kenley.helios.control#operationGroup])"
        }
    }
]

namespace tv.kenley.helios.control

use aws.auth#sigv4
use aws.protocols#restJson1
use smithy.framework#ValidationException
use smithy.test#httpRequestTests
use tv.kenley.helios.contract#DateTime
use tv.kenley.helios.contract#DeviceId
use tv.kenley.helios.contract#DeviceName
use tv.kenley.helios.contract#DeviceNotFound
use tv.kenley.helios.contract#DeviceRole
use tv.kenley.helios.contract#DeviceStatus
use tv.kenley.helios.contract#InternalError
use tv.kenley.helios.contract#OperationGroup
use tv.kenley.helios.contract#RateLimited
use tv.kenley.helios.contract#ThingName

/// Control API for operators and agents: see devices and their streams, and start, stop and
/// adjust the streams (HLD section 7.3). Served by the bootstrap service's REST API under
/// /v1/control. Authenticated with AWS IAM (SigV4, API Gateway): callers assume helios-operator.
///
/// Browsers call the same operations with access tokens from the identity provider instead
/// (Helios LLD 16). A token's caller may use a device when one of their teams has the group the
/// operation needs on it (its @operationGroup; SetDeviceGroups in the admin API), or the level
/// (SetDeviceAccess): `read` stands for every view group, `write` for every group. A device
/// they can't see is DeviceNotFound, so its existence isn't confirmed; one they can see but not
/// use this way is AccessDenied. ListDevices lists only the devices they can see, so a page
/// may hold fewer than maxResults. IAM callers may use every device.
///
/// Changes are commands to the device (HeliosDeviceCommands; the page "Helios - State
/// Management: Tenets and Practices"): the device must be online, applies a change whole or not
/// at all, and answers within seconds, so a change's response shows the stream as it is after
/// it. A device that doesn't answer gives DeviceUnreachable; a refusal gives StreamChangeRefused
/// with every reason. Nothing is queued for later. Devices whose Helios predates the stream
/// commands still get changes as the `stream` shadow's desired state, applied when they can,
/// with `pending` until they report them. The device is the final judge of every value. The
/// cloud never sends ffmpeg arguments or pipelines; profiles and the streams themselves are
/// defined on the device.
@restJson1
@sigv4(name: "execute-api")
@title("Helios Control API")
service HeliosControl {
    version: "2026-11-21"
    resources: [
        Device
    ]
    errors: [
        ValidationException
        RateLimited
        InternalError
        AccessDenied
    ]
}

/// The operation group (OperationGroup) a token's caller needs on the device for this operation
/// (Helios LLD 16, section 13). IAM callers aren't checked.
@trait(selector: "operation")
structure operationGroup {
    @required
    group: OperationGroup
}

resource Device {
    identifiers: { deviceId: DeviceId }
    read: GetDevice
    list: ListDevices
    resources: [
        Stream
        Camera
    ]
    operations: [
        SetDeviceName
        DeleteDeviceName
        ListInputs
        ListProfiles
        GetDeviceLocation
        ListDeviceLocations
        GetDeviceUplinks
        GetUplinkShaping
        PutUplinkShaping
        ResetUplinkShaping
        ListWifiNetworks
        SetWifiNetwork
        DeleteWifiNetwork
        ListHotspots
        SetHotspot
        DeleteHotspot
        RebootDevice
        PowerOffDevice
    ]
}

/// A PTZ camera the device controls: one on its LAN that takes VISCA over IP (Sony's protocol,
/// which BirdDog's X and P series cameras speak). Commands go to the device, which sends them
/// to the camera; the camera's video comes in separately (RTMP, USB or a capture card).
resource Camera {
    identifiers: { deviceId: DeviceId, cameraId: CameraId }
    put: PutCamera
    delete: DeleteCamera
    list: ListCameras
    operations: [
        RecallCameraPreset
        SaveCameraPreset
        HomeCamera
    ]
}

resource Stream {
    identifiers: { deviceId: DeviceId, streamId: StreamId }
    read: GetStream
    list: ListStreams
    update: UpdateStream
    operations: [
        StartStream
        StopStream
        SetStreamDestination
        GetStreamStatus
        GetStreamMetrics
        ListStreamSessions
    ]
}

// --- Devices -------------------------------------------------------------------------------

/// Lists the devices in the bootstrap service, with whether each is connected now.
@readonly
@paginated(inputToken: "nextToken", outputToken: "nextToken", pageSize: "maxResults", items: "devices")
@http(method: "GET", uri: "/v1/control/devices", code: 200)
@operationGroup(group: "device.view")
operation ListDevices {
    input := {
        @httpQuery("nextToken")
        nextToken: String

        @httpQuery("maxResults")
        @range(min: 1, max: 100)
        maxResults: Integer
    }

    output := {
        @required
        devices: DeviceSummaryList

        nextToken: String
    }
}

/// Gets one device: its record, connection, Helios version and modules, and for a Synology NAS
/// its DSM version and model.
@readonly
@http(method: "GET", uri: "/v1/control/devices/{deviceId}", code: 200)
@operationGroup(group: "device.view")
operation GetDevice {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId
    }

    output := {
        @required
        device: DeviceSummary

        /// Each module's state from the `helios` shadow, by module name.
        modules: ModuleStateMap

        /// A Synology NAS's DSM and model, from its `synology` shadow (Helios's synology module,
        /// in the Synology package only). Absent for other devices, and for a NAS whose Helios
        /// hasn't reported it.
        synology: SynologySystem
    }

    errors: [
        DeviceNotFound
    ]
}

/// Names a device, or renames it: a label for people in the device's record (DeviceName), shown
/// by the Helios console and Workbench. It changes only the cloud's record, not the device, so
/// the device needn't be online. Idempotent: the same name again changes nothing.
@idempotent
@httpRequestTests([
    {
        id: "SetADeviceName"
        documentation: "The name is in the body, so any characters DeviceName allows work."
        protocol: restJson1
        method: "PUT"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/name"
        body: """
            {
              "name": "Orange Pi / backpack"
            }
            """
        bodyMediaType: "application/json"
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            name: "Orange Pi / backpack"
        }
    }
])
@http(method: "PUT", uri: "/v1/control/devices/{deviceId}/name", code: 200)
@operationGroup(group: "device.configure")
operation SetDeviceName {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        name: DeviceName
    }

    output := {
        /// The device with its new name.
        @required
        device: DeviceSummary
    }

    errors: [
        DeviceNotFound
    ]
}

/// Removes a device's name, so clients show its thing name or device ID again. Removing a name
/// the device doesn't have succeeds.
@idempotent
@http(method: "DELETE", uri: "/v1/control/devices/{deviceId}/name", code: 200)
@operationGroup(group: "device.configure")
operation DeleteDeviceName {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId
    }

    output := {
        /// The device without a name.
        @required
        device: DeviceSummary
    }

    errors: [
        DeviceNotFound
    ]
}

/// Lists what a device can stream from, as it last reported: attached cameras and audio
/// devices, its RTMP ingest keys and the test pattern.
@readonly
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/inputs", code: 200)
@operationGroup(group: "device.view")
operation ListInputs {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId
    }

    output := with [DeviceConnection] {
        @required
        inputs: InputList

        /// When the device last reported them.
        reportedAt: DateTime
    }

    errors: [
        DeviceNotFound
        DeviceStateUnavailable
    ]
}

/// Lists the encoding profiles defined on the device, which a stream can be switched between.
@readonly
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/profiles", code: 200)
@operationGroup(group: "device.view")
operation ListProfiles {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId
    }

    output := with [DeviceConnection] {
        @required
        profiles: ProfileList
    }

    errors: [
        DeviceNotFound
        DeviceStateUnavailable
    ]
}

/// The device's position, as its gps module last reported it (LLD 10): the current fix, or
/// the last one while there's no fix, with the receivers and satellites behind it.
///
/// **This is the device's exact location.** The device reports the full fix by design (the
/// owner's choice), so anyone allowed to call the Control API can read where the device is.
/// Keep positions out of logs, tickets and anything shared.
@readonly
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/location", code: 200)
@operationGroup(group: "location.view")
operation GetDeviceLocation {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId
    }

    output := with [DeviceConnection] {
        /// Whether the device's gps module can reach gpsd.
        @required
        gpsd: GpsdState

        /// The GPS receivers gpsd has open.
        @required
        receivers: GpsReceiverList

        /// The current fix: mode none, with no position, when there isn't one.
        @required
        fix: GpsFix

        /// The last fix the device had, while `fix` is none. It stays until a new fix replaces
        /// it, so its `time` says how old it is.
        lastFix: GpsFix

        /// The satellites behind the fix, from the receiver's last report.
        satellites: GpsSatellites

        /// When the fix's mode last changed (for example, when the fix was lost).
        @required
        since: DateTime

        /// The receiver path set in the device's config, and whether gpsd took it.
        configuredReceiver: GpsConfiguredReceiver

        /// When the device last reported its gps state.
        reportedAt: DateTime

        /// The cloud's latest position from the device's Wi-Fi and Bluetooth scans (LLD 18),
        /// when the device sends them: only devices with the network position on, and only
        /// while they have no `good` GPS fix. It comes from the cloud, so a device serving this
        /// API itself (LLD 13) leaves it out. Prefer a `good` `fix`; otherwise use this if it's
        /// newer than the fix.
        networkLocation: NetworkLocation
    }

    errors: [
        DeviceNotFound
        DeviceStateUnavailable
    ]
}

enum GpsdState {
    CONNECTED = "connected"

    /// gpsd isn't running or its socket can't be opened; the module retries.
    UNAVAILABLE = "unavailable"
}

enum GpsFixMode {
    NONE = "none"

    /// Latitude and longitude.
    TWO_D = "2d"

    /// With altitude.
    THREE_D = "3d"
}

/// How far a GPS fix can be trusted (LLD 18, section 4), by the satellites behind it: `good`
/// needs at least 4 satellites in the fix with a strong signal (25 dB-Hz by default), at least
/// half of the fix's satellites that strong, and HDOP at most 2 (the device's settings can
/// change these). A receiver behind a window can report confident 3D fixes that wander by
/// hundreds of metres; those are `poor`.
enum GpsFixQuality {
    GOOD = "good"

    POOR = "poor"
}

/// A fix. Every member but `mode` is absent when the mode is none, and any the receiver didn't
/// report is absent too.
structure GpsFix {
    @required
    mode: GpsFixMode

    /// The fix's quality, judged on the device. Absent from devices that don't judge it
    /// (Helios before the LLD 18 release) and when the mode is none.
    quality: GpsFixQuality

    /// The fix's time, from the satellites (UTC).
    time: DateTime

    /// Degrees north (WGS 84).
    latitude: Double

    /// Degrees east (WGS 84).
    longitude: Double

    /// Altitude above mean sea level, metres (3d fixes).
    altitudeM: Double

    /// Speed over ground, metres per second.
    speedMps: Double

    /// Course over ground, degrees from true north.
    trackDeg: Double

    /// Vertical speed, metres per second (up is positive).
    climbMps: Double

    /// Estimated horizontal error, metres (gpsd's eph, about 95% confidence).
    horizontalErrorM: Double

    /// Estimated vertical error, metres (gpsd's epv).
    verticalErrorM: Double
}

structure GpsSatellites {
    /// Satellites used in the fix.
    used: Integer

    /// Satellites the receiver can see.
    visible: Integer

    /// Horizontal dilution of precision.
    hdop: Double

    /// Position dilution of precision.
    pdop: Double
}

list GpsReceiverList {
    member: GpsReceiver
}

structure GpsReceiver {
    /// The receiver's device path on the device, for example /dev/ttyACM0.
    @required
    path: String

    /// gpsd's driver for it, for example NMEA0183.
    driver: String

    /// Its serial speed, bits per second.
    bps: Integer

    /// Its USB port, for example 1-1.3, when it's on USB.
    usbPort: UsbPort
}

structure GpsConfiguredReceiver {
    /// The path from the device's config (`[modules.gps] device`).
    @required
    path: String

    /// Whether gpsd has it open.
    @required
    added: Boolean

    /// Why gpsd didn't take it.
    error: String
}

enum NetworkLocationResult {
    /// The provider placed the device.
    FOUND = "found"

    /// The provider knows none of the access points or beacons sent (its coverage is thin in
    /// many places). No guess from the IP address is ever used.
    NOT_FOUND = "not_found"
}

/// A position the cloud looked up from a device's scan of nearby Wi-Fi access points and
/// Bluetooth beacons (LLD 18, section 5). **This is the device's location**, as a fix is: keep
/// it out of logs and anything shared.
structure NetworkLocation {
    @required
    result: NetworkLocationResult

    /// Degrees north (WGS 84), when found.
    latitude: Double

    /// Degrees east (WGS 84), when found.
    longitude: Double

    /// The provider's accuracy radius, metres, when found.
    @range(min: 0)
    accuracyM: Double

    /// When the device scanned (its clock).
    @required
    scannedAt: DateTime

    /// How many Wi-Fi access points the device sent.
    @required
    @range(min: 0)
    wifiAccessPoints: Integer

    /// How many Bluetooth beacons the device sent.
    @required
    @range(min: 0)
    bluetoothBeacons: Integer

    /// Who answered, for example `beacondb`.
    @required
    provider: String
}

// --- Uplinks ----------------------------------------------------------------------------------

/// The device's network interfaces, as its net module last reported them (LLD 3), and what each
/// SRTLA bond does with them: bonded, or held in standby because a better uplink shares its
/// public address (LLD 3, section 3.5.1).
///
/// Public IPv4 addresses are personal data (they locate the connection, often a home), so the
/// address itself is returned only with `includePublicAddresses`. `sharesPublicAddressWith` is
/// always returned, so shared connections can be seen without the address. Implementations
/// mustn't log public addresses.
@readonly
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/uplinks", code: 200)
@operationGroup(group: "network.view")
operation GetDeviceUplinks {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        /// Also return each uplink's public IPv4 address. Off by default.
        @httpQuery("includePublicAddresses")
        includePublicAddresses: Boolean
    }

    output := with [DeviceConnection] {
        /// Every interface the device reported, by name.
        @required
        uplinks: UplinkList

        /// When the device last reported its interfaces.
        reportedAt: DateTime
    }

    errors: [
        DeviceNotFound
        DeviceStateUnavailable
    ]
}

list UplinkList {
    member: Uplink
}

structure Uplink {
    /// The interface's name on the device, for example enP4p65s0 or wwan0.
    @required
    interface: InterfaceName

    /// What the device thinks it is: ethernet (built-in or USB), wifi, cellular, virtual or
    /// other. New kinds may be added.
    @required
    kind: String

    /// The kernel's operational state, for example up, down or dormant.
    @required
    operState: String

    /// Whether the link has a carrier (a cable, an association, a modem connection).
    carrier: Boolean

    /// Its IPv4 addresses, with prefix length (for example 192.168.5.31/24).
    @required
    ipv4: Ipv4AddressList

    /// The lowest metric of its IPv4 default routes in the main table; absent without one.
    /// Lower is preferred.
    defaultRouteMetric: Integer

    /// Whether it has its own routing table and rule, so traffic from its address leaves
    /// through it. SRTLA bonding and the public address check need this.
    @required
    sourceRouted: Boolean

    /// The network it's on, for a Wi-Fi interface.
    wifi: UplinkWifi

    /// The device's latest check of its public IPv4 address; absent when it isn't checked (not
    /// source-routed, or the device's check is off) or hasn't answered yet.
    publicIpv4: PublicAddressCheck

    /// What each SRTLA bond on the device does with it, while the bond is running.
    @required
    bonding: UplinkBondingList

    /// Its egress shaping, when a shaping rule matches it (LLD 3, section 11); absent when it
    /// isn't shaped or the device's Helios doesn't report shaping.
    shaping: UplinkShaping
}

@length(min: 1, max: 15)
string InterfaceName

list InterfaceNameList {
    member: InterfaceName
}

list Ipv4AddressList {
    member: String
}

structure UplinkWifi {
    ssid: String

    /// Signal strength, dBm.
    signalDbm: Integer

    frequencyMhz: Integer
}

structure PublicAddressCheck {
    /// The public IPv4 address the latest successful check saw. Only with
    /// `includePublicAddresses`.
    address: String

    /// The other interfaces whose latest checks saw the same public address: they leave
    /// through the same connection.
    @required
    sharesPublicAddressWith: InterfaceNameList

    /// When the address was last checked and found (the device reports a check that found the
    /// same address again at most hourly).
    checkedAt: DateTime

    /// Why the latest check failed (for example timeout, connect or http 403), if it did. The
    /// last address found stays, and doesn't count for `sharesPublicAddressWith`.
    error: String

    failedAt: DateTime
}

list UplinkBondingList {
    member: UplinkBonding
}

structure UplinkBonding {
    /// The device's output name, as a stream's output refers to it (for example bond).
    @required
    output: String

    @required
    state: UplinkBondingState

    /// For standby: the bonded interface it shares a public address with.
    sharesPublicAddressWith: InterfaceName
}

enum UplinkBondingState {
    /// In the bond: the sender sends over it.
    BONDED = "bonded"

    /// Left out of the bond: a better uplink leaves through the same public address. It takes
    /// over if that uplink goes.
    STANDBY = "standby"
}

// --- Uplink shaping --------------------------------------------------------------------------

/// The device's uplink shaping rules, as it last reported them (in its `net` shadow), and where
/// they come from (LLD 3, section 11). Each shaped uplink sends at most its rule's rate, with
/// the device's own control traffic (MQTT, its HTTPS calls) ahead of its streams, so commands
/// still get through while a stream fills the link. What each uplink has applied is in
/// GetDeviceUplinks.
@readonly
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/shaping", code: 200)
@operationGroup(group: "network.view")
operation GetUplinkShaping {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId
    }

    output := with [DeviceConnection] {
        @required
        rules: ShapingRuleList

        /// Whether the rules are the device's `helios.toml` ones or were set through this API.
        @required
        source: ShapingSource

        /// The delay threshold in force for automatic rules, ms (LLD 3, section 11.11.4).
        /// Absent when the device's Helios doesn't report it.
        delayThresholdMs: ShapingDelayThresholdMs

        /// Where the delay threshold comes from: set through this API, or the device's
        /// `helios.toml` (its default when the file sets none).
        delayThresholdSource: ShapingSource

        /// When the device last reported them.
        reportedAt: DateTime
    }

    errors: [
        DeviceNotFound
        DeviceStateUnavailable
    ]
}

/// Replaces the device's uplink shaping rules (an AWS IoT command execution,
/// helios-net-shaping-set-v1, Helios's net.shaping.set). The device keeps them across restarts,
/// in place of its `helios.toml` ones, until ResetUplinkShaping. An empty list shapes nothing.
/// A delay threshold given here is kept with them; one left out means the device's
/// `helios.toml` threshold (or its default). The answer comes once the device has saved them; it applies them within seconds, and
/// GetDeviceUplinks shows the result. The device must be online: if it doesn't answer in time,
/// the call fails with DeviceUnreachable and nothing is changed.
@idempotent
@httpRequestTests([
    {
        id: "PutUplinkShapingRules"
        documentation: "The rules are in the body, in order; the first that matches an uplink applies."
        protocol: restJson1
        method: "PUT"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/shaping"
        headers: { "Content-Type": "application/json" }
        body: """
            {
              "rules": [
                { "match": "enx*", "rateKbps": 5000 },
                { "match": "wwan0", "rateKbps": 4000 }
              ]
            }
            """
        bodyMediaType: "application/json"
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            rules: [
                { match: "enx*", rateKbps: 5000 }
                { match: "wwan0", rateKbps: 4000 }
            ]
        }
    }
    {
        id: "PutUplinkShapingAutomatic"
        documentation: "An automatic rule that starts from the stream's bitrate, with a delay threshold."
        protocol: restJson1
        method: "PUT"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/shaping"
        headers: { "Content-Type": "application/json" }
        body: """
            {
              "rules": [
                {
                  "match": "wwan*",
                  "rateKbps": 500,
                  "auto": true,
                  "startFromStream": true,
                  "minKbps": 500,
                  "maxKbps": 100000
                }
              ],
              "delayThresholdMs": 40
            }
            """
        bodyMediaType: "application/json"
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            rules: [
                {
                    match: "wwan*"
                    rateKbps: 500
                    auto: true
                    startFromStream: true
                    minKbps: 500
                    maxKbps: 100000
                }
            ]
            delayThresholdMs: 40
        }
    }
])
@http(method: "PUT", uri: "/v1/control/devices/{deviceId}/shaping", code: 200)
@operationGroup(group: "network.configure")
operation PutUplinkShaping {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        /// In order: an uplink takes the first rule that matches it, and one that none matches
        /// isn't shaped.
        @required
        rules: ShapingRuleList

        /// The delay threshold for automatic rules, ms. Left out: the device's `helios.toml`
        /// one (or its default, 30).
        delayThresholdMs: ShapingDelayThresholdMs
    }

    output := {
        /// The rules as the device saved them.
        @required
        rules: ShapingRuleList

        @required
        source: ShapingSource

        /// The delay threshold now in force, ms. Absent from a device that doesn't report it.
        delayThresholdMs: ShapingDelayThresholdMs

        delayThresholdSource: ShapingSource
    }

    errors: [
        DeviceNotFound
        DeviceUnreachable
        ShapingRefused
    ]
}

/// Drops the rules and delay threshold set through this API, so the device's `helios.toml`
/// ones apply again (the
/// same command as PutUplinkShaping). Resetting a device that has none set succeeds. The device
/// must be online, as for PutUplinkShaping.
@idempotent
@http(method: "DELETE", uri: "/v1/control/devices/{deviceId}/shaping", code: 200)
@operationGroup(group: "network.configure")
operation ResetUplinkShaping {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId
    }

    output := {
        /// The device's `helios.toml` rules, which now apply.
        @required
        rules: ShapingRuleList

        @required
        source: ShapingSource

        /// The `helios.toml` delay threshold (or the default), ms. Absent from a device that
        /// doesn't report it.
        delayThresholdMs: ShapingDelayThresholdMs

        delayThresholdSource: ShapingSource
    }

    errors: [
        DeviceNotFound
        DeviceUnreachable
        ShapingRefused
    ]
}

@length(max: 16)
list ShapingRuleList {
    member: ShapingRule
}

/// A rule. The device refuses one with startFromStream, minKbps or maxKbps but not auto, or whose
/// bounds aren't minKbps <= rateKbps <= maxKbps; PutUplinkShaping then fails with
/// ShapingRefused (`invalid_rule`), and nothing is changed.
structure ShapingRule {
    /// An interface name (for example wwan0), or a prefix ending in `*` (enx*, or * for every
    /// uplink).
    @required
    match: ShapingMatch

    /// A fixed rule: the most the uplink sends, kbit/s, a little below its real upload rate so
    /// the queue builds on the device rather than in the modem. An automatic rule: the rate it
    /// starts from, or with startFromStream, the rate it starts from while no stream uses the
    /// uplink. Within minKbps and maxKbps.
    @required
    rateKbps: ShapingRateKbps

    /// Whether the device sets the rate itself from the delay the uplink adds under load, as
    /// srtla_send measures it (LLD 3, section 11.11). Absent: false, a fixed rate.
    auto: Boolean

    /// Automatic rules only: start from what the device's streams send over the uplink rather
    /// than from rateKbps: their bitrate with their audio, divided by 0.85, the rate at which the
    /// encoder cap (bitrateCapKbps) leaves them their full bitrate. 3092 kbit/s for a 2500 kbit/s
    /// stream with 128 kbit/s of AAC. A `helios.toml` automatic rule with no rate is reported
    /// with this set, and its minimum as rateKbps.
    startFromStream: Boolean

    /// Automatic rules only: the lowest rate it sets, kbit/s. Absent: 500, or rateKbps if lower.
    minKbps: ShapingRateKbps

    /// Automatic rules only: the highest rate it sets, kbit/s, a safety bound. Absent: 100,000,
    /// or rateKbps if higher.
    maxKbps: ShapingRateKbps
}

@length(min: 1, max: 15)
@pattern("^([A-Za-z0-9_.-]{1,15}|[A-Za-z0-9_.-]{0,14}\\*)$")
string ShapingMatch

@range(min: 100, max: 1000000)
integer ShapingRateKbps

/// How much delay beyond the device an automatic uplink may add under load before its rate is
/// cut, ms (LLD 3, section 11.11.4). The device's default is 30.
@range(min: 10, max: 500)
integer ShapingDelayThresholdMs

enum ShapingSource {
    /// The device's `helios.toml` (`[modules.net.shaping]`).
    CONFIG = "config"

    /// Set through PutUplinkShaping.
    CONTROL = "control"
}

/// One uplink's shaping, as the device applied it.
structure UplinkShaping {
    /// The rate applied now, kbit/s: the matching rule's, or for an automatic rule, the rate
    /// it has set.
    @required
    rateKbps: ShapingRateKbps

    @required
    state: UplinkShapingState

    /// For an automatic rule, how it sets the rate (absent for a fixed one).
    auto: UplinkShapingAuto

    /// The queue the device put on it, when applied.
    queue: ShapingQueue

    /// The device's own control traffic (MQTT, its HTTPS calls), when applied.
    control: ShapingClassStats

    /// Everything else (streams), when applied.
    stream: ShapingClassStats

    /// Why it isn't applied, for people, when it failed.
    error: String
}

/// An automatic uplink's controller, as the device last reported it (LLD 3, section 11.11).
structure UplinkShapingAuto {
    /// The rate it started from, kbit/s.
    @required
    startKbps: ShapingRateKbps

    /// The bounds in force, defaults filled in.
    @required
    minKbps: ShapingRateKbps

    @required
    maxKbps: ShapingRateKbps

    @required
    phase: ShapingAutoPhase

    @required
    signal: ShapingAutoSignal

    /// The delay beyond the device under load, ms (the round trip less its baseline and the
    /// device's own queue), when there is a signal.
    delayMs: Integer

    /// The uplink's idle round trip to the ingest server, ms, when there is a signal.
    baselineMs: Integer
}

enum ShapingAutoPhase {
    /// Doubling the rate each second until the delay first rises.
    FAST_START = "fast_start"

    /// Following the link: cutting when the delay rises, raising slowly while it stays low. Below
    /// its start rate, low delay alone raises it, up to the start: a bonded uplink the stream has
    /// moved off after a cut climbs back.
    TRACKING = "tracking"
}

enum ShapingAutoSignal {
    /// srtla_send's statistics for this uplink drive the rate.
    SRTLA = "srtla"

    /// No stream measures this uplink: it holds its start rate.
    NONE = "none"
}

enum UplinkShapingState {
    /// The queue is on the uplink.
    APPLIED = "applied"

    /// Another queue (not the kernel's default, not the device's) is on the uplink, and the
    /// device leaves it alone.
    FOREIGN_QDISC = "foreign_qdisc"

    /// The device couldn't apply it (see error).
    FAILED = "failed"
}

enum ShapingQueue {
    /// CAKE, with the control traffic in its own tin.
    CAKE = "cake"

    /// HTB with fq_codel, where the kernel has no CAKE.
    HTB = "htb"
}

/// A traffic class's counters since the queue was set up.
structure ShapingClassStats {
    @required
    sentBytes: Long

    /// Bytes waiting now. A backlog that stays in the stream class means the streams send more
    /// than the rate.
    @required
    backlogBytes: Long

    @required
    drops: Long
}

// --- Wi-Fi networks -------------------------------------------------------------------------

/// Lists the Wi-Fi networks the device is set to join, as it last reported them (in its `net`
/// shadow). Passphrases are never reported or returned.
@readonly
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/wifi/networks", code: 200)
@operationGroup(group: "network.view")
operation ListWifiNetworks {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId
    }

    output := with [DeviceConnection] {
        @required
        networks: WifiNetworkList

        /// When the device last reported them.
        reportedAt: DateTime
    }

    errors: [
        DeviceNotFound
        DeviceStateUnavailable
    ]
}

/// Adds a Wi-Fi network for the device to join, or replaces the one with the same SSID. An AWS
/// IoT command execution (helios-net-wifi-set, Helios's net.wifi.set), not a shadow change,
/// because the passphrase is a secret a shadow mustn't hold. AWS keeps command executions, so
/// the service first seals the passphrase to the device's key (HPKE, RFC 9180, to the
/// `secrets_key` in its `helios` shadow, bound to the device and the SSID): AWS only ever holds
/// ciphertext, only that device can open it, and the service never stores or logs the
/// plaintext. The device keeps it readable only by root. The device must be online: if it
/// doesn't answer in time, the call fails with DeviceUnreachable and nothing is changed. The
/// device saves the network and applies it to its network configuration (netplan or
/// NetworkManager); its `net` shadow then shows whether the Wi-Fi adapter joined. HLD 7.3,
/// LLD 2 section 7.3, LLD 3 section 10.
@idempotent
@httpRequestTests([
    {
        id: "SetAPersonalWifiNetwork"
        documentation: "The SSID and passphrase are in the body, never the path."
        protocol: restJson1
        method: "PUT"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/wifi/networks"
        headers: { "Content-Type": "application/json" }
        body: """
            {
              "ssid": "Venue / Media",
              "passphrase": "correct horse battery",
              "hidden": false
            }
            """
        bodyMediaType: "application/json"
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            ssid: "Venue / Media"
            passphrase: "correct horse battery"
            hidden: false
        }
    }
    {
        id: "SetAnOpenWifiNetwork"
        documentation: "Without a passphrase, the network is open."
        protocol: restJson1
        method: "PUT"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/wifi/networks"
        headers: { "Content-Type": "application/json" }
        body: """
            {
              "ssid": "Cafe"
            }
            """
        bodyMediaType: "application/json"
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            ssid: "Cafe"
        }
    }
])
@http(method: "PUT", uri: "/v1/control/devices/{deviceId}/wifi/networks", code: 200)
@operationGroup(group: "network.configure")
operation SetWifiNetwork {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        ssid: WifiSsid

        /// WPA2/WPA3-Personal. Left out for an open network.
        passphrase: WifiPassphrase

        /// The network doesn't broadcast its SSID, so the device probes for it.
        hidden: Boolean = false
    }

    output := {
        /// The network as the device saved it.
        @required
        network: WifiNetwork
    }

    errors: [
        DeviceNotFound
        DeviceUnreachable
        WifiNetworkRefused
    ]
}

/// Removes a Wi-Fi network from the device (an AWS IoT command execution, helios-net-wifi-remove,
/// Helios's net.wifi.remove). Removing one the device doesn't have succeeds. The device must be
/// online, as for SetWifiNetwork.
@idempotent
@httpRequestTests([
    {
        id: "DeleteAWifiNetworkBySsid"
        documentation: "The SSID is a query parameter, so any characters work."
        protocol: restJson1
        method: "DELETE"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/wifi/networks"
        queryParams: ["ssid=Venue%20%2F%20Media"]
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            ssid: "Venue / Media"
        }
    }
])
@http(method: "DELETE", uri: "/v1/control/devices/{deviceId}/wifi/networks", code: 200)
@operationGroup(group: "network.configure")
operation DeleteWifiNetwork {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        @httpQuery("ssid")
        ssid: WifiSsid
    }

    output := {
        /// Whether the device had the network.
        @required
        removed: Boolean
    }

    errors: [
        DeviceNotFound
        DeviceUnreachable
        WifiNetworkRefused
    ]
}

// --- Cellular hotspots ----------------------------------------------------------------------

/// Lists the mobile hotspots the device reads cellular signal from, as it last reported them (in
/// its `net` shadow): each one's configuration merged with its latest reading. A hotspot is a
/// phone or travel router (Netgear, Fujisoft, GL.iNet) bonded as an uplink; the device polls it
/// over the LAN for the operator, radio access technology and signal (LLD 3 section 9).
/// Management credentials are never reported or returned: `security` says only whether one is set.
@readonly
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/cellular/hotspots", code: 200)
@operationGroup(group: "network.view")
operation ListHotspots {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId
    }

    output := with [DeviceConnection] {
        @required
        hotspots: HotspotList

        /// When the device last reported them.
        reportedAt: DateTime
    }

    errors: [
        DeviceNotFound
        DeviceStateUnavailable
    ]
}

/// Adds a mobile hotspot for the device to read, or replaces the one with the same name. An AWS
/// IoT command execution (helios-net-cellular-set, Helios's net.cellular.set), not a shadow
/// change, because the management credential is a secret a shadow mustn't hold. As for
/// SetWifiNetwork, the service first seals any credential to the device's key (HPKE, RFC 9180, to
/// the `secrets_key` in its `helios` shadow, bound to the device and the hotspot's name): AWS only
/// ever holds ciphertext, only that device can open it, and the service never stores or logs the
/// plaintext. The device keeps it readable only by root. A hotspot that needs no credential (an
/// open Fujisoft web interface) is set without one. The device must be online: if it doesn't
/// answer in time, the call fails with DeviceUnreachable and nothing is changed. The device saves
/// the hotspot; its `net` shadow then carries the hotspot's latest reading, or an error when it
/// can't be read. HLD 7.3, LLD 3 section 9.
@idempotent
@httpRequestTests([
    {
        id: "SetAHotspotWithACredential"
        documentation: "The credential is in the body, never the path, and the host is optional."
        protocol: restJson1
        method: "PUT"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/cellular/hotspots"
        headers: { "Content-Type": "application/json" }
        body: """
            {
              "name": "van roof",
              "vendor": "glinet",
              "interface": "eth1",
              "credential": {
                "username": "root",
                "secret": "correct horse battery"
              }
            }
            """
        bodyMediaType: "application/json"
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            name: "van roof"
            vendor: "glinet"
            interface: "eth1"
            credential: { username: "root", secret: "correct horse battery" }
        }
    }
    {
        id: "SetAHotspotWithAHostOverride"
        documentation: "A host overrides the auto-detected gateway; an open hotspot needs no credential."
        protocol: restJson1
        method: "PUT"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/cellular/hotspots"
        headers: { "Content-Type": "application/json" }
        body: """
            {
              "name": "fs030w",
              "vendor": "fujisoft",
              "interface": "eth2",
              "host": "192.168.100.1",
              "port": 80
            }
            """
        bodyMediaType: "application/json"
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            name: "fs030w"
            vendor: "fujisoft"
            interface: "eth2"
            host: "192.168.100.1"
            port: 80
        }
    }
])
@http(method: "PUT", uri: "/v1/control/devices/{deviceId}/cellular/hotspots", code: 200)
@operationGroup(group: "network.configure")
operation SetHotspot {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        /// The operator-given name that identifies the hotspot and is its key: setting one with a
        /// name the device already has replaces it.
        @required
        name: HotspotName

        @required
        vendor: HotspotVendor

        /// The uplink interface that currently reaches the hotspot. A hotspot can be moved between
        /// interfaces under the same name.
        @required
        interface: InterfaceName

        /// The hotspot's management address on the LAN. Left out (the usual case) to auto-detect
        /// it as the interface's current IPv4 default gateway, re-resolved each read so it follows
        /// DHCP changes and moves. Set it only to override that, for a device whose management
        /// address isn't its gateway.
        host: HotspotHost

        /// The web interface's TCP port, or the SSH port for a GL.iNet device. Defaults to 80.
        port: HotspotPort

        /// The management credential, for a hotspot that needs one to read its details (GL.iNet's
        /// root SSH, a Netgear admin password). Left out for one that needs none.
        credential: HotspotCredential
    }

    output := {
        /// The hotspot as the device saved it, without any reading yet.
        @required
        hotspot: Hotspot
    }

    errors: [
        DeviceNotFound
        DeviceUnreachable
        HotspotRefused
    ]
}

/// Removes a mobile hotspot from the device (an AWS IoT command execution,
/// helios-net-cellular-remove, Helios's net.cellular.remove). Removing one the device doesn't have
/// succeeds. The device must be online, as for SetHotspot.
@idempotent
@httpRequestTests([
    {
        id: "DeleteAHotspotByName"
        documentation: "The name is a query parameter, so any characters work."
        protocol: restJson1
        method: "DELETE"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/cellular/hotspots"
        queryParams: ["name=van%20roof"]
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            name: "van roof"
        }
    }
])
@http(method: "DELETE", uri: "/v1/control/devices/{deviceId}/cellular/hotspots", code: 200)
@operationGroup(group: "network.configure")
operation DeleteHotspot {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        @httpQuery("name")
        name: HotspotName
    }

    output := {
        /// Whether the device had the hotspot.
        @required
        removed: Boolean
    }

    errors: [
        DeviceNotFound
        DeviceUnreachable
        HotspotRefused
    ]
}

// --- Power ---------------------------------------------------------------------------------

/// Restarts the device (an AWS IoT command execution, helios-power-reboot-v1, Helios's
/// power.reboot). The response comes once the device has taken it; it restarts a few seconds
/// later (`at`) and reconnects when it's back, usually within a couple of minutes. It refuses
/// while any of its streams is live, unless `force` is true: then those streams stop and start
/// again after the restart if they're still wanted live. Sending it again while the restart is
/// on its way changes nothing. The device must be online: if it doesn't answer in time, the call
/// fails with DeviceUnreachable and nothing is changed. Not retried by the service, and callers
/// shouldn't retry it blindly either: a timed-out request may have restarted the device.
@httpRequestTests([
    {
        id: "RebootADeviceWithLiveStreams"
        documentation: "force is in the body."
        protocol: restJson1
        method: "POST"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/reboot"
        headers: { "Content-Type": "application/json" }
        body: """
            {
              "force": true
            }
            """
        bodyMediaType: "application/json"
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            force: true
        }
    }
])
@http(method: "POST", uri: "/v1/control/devices/{deviceId}/reboot", code: 202)
@operationGroup(group: "device.power")
operation RebootDevice {
    input: DevicePowerInput

    output: DevicePowerOutput

    errors: [
        DeviceNotFound
        DeviceUnreachable
        DevicePowerRefused
    ]
}

/// Shuts the device down and turns it off (helios-power-poweroff-v1, Helios's power.poweroff),
/// as RebootDevice does but without coming back: someone has to turn it on again by hand, so
/// clients ask the person first. The same refusal, timing and retry advice as RebootDevice.
@http(method: "POST", uri: "/v1/control/devices/{deviceId}/power-off", code: 202)
@operationGroup(group: "device.power")
operation PowerOffDevice {
    input: DevicePowerInput

    output: DevicePowerOutput

    errors: [
        DeviceNotFound
        DeviceUnreachable
        DevicePowerRefused
    ]
}

structure DevicePowerInput {
    @required
    @httpLabel
    deviceId: DeviceId

    /// Go ahead even if streams are live: they stop when the device goes down.
    force: Boolean = false
}

structure DevicePowerOutput {
    /// What the device is doing: `reboot` or `poweroff`. If another power command was already on
    /// its way, it's that one's.
    @required
    action: DevicePowerAction

    /// When the device goes down, by its clock.
    @required
    at: DateTime
}

enum DevicePowerAction {
    REBOOT = "reboot"
    POWEROFF = "poweroff"
}

// --- Cameras -------------------------------------------------------------------------------

/// Lists the cameras the device controls, as it last reported them (in its `ptz` shadow).
@readonly
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/cameras", code: 200)
@operationGroup(group: "camera.view")
operation ListCameras {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId
    }

    output := with [DeviceConnection] {
        @required
        cameras: CameraList

        /// When the device last reported them.
        reportedAt: DateTime
    }

    errors: [
        DeviceNotFound
        DeviceStateUnavailable
    ]
}

/// Adds a camera for the device to control, or replaces the one with this ID (an AWS IoT
/// command execution, helios-ptz-camera-set-v1, Helios's ptz.camera.set). The device keeps up
/// to 16 cameras and reports them in its `ptz` shadow. It refuses an address that isn't on a
/// local network (private or link-local IPv4, or unique local IPv6): it never sends camera
/// commands beyond its LAN. Saving a camera doesn't contact it. The device must be online: if
/// it doesn't answer in time, the call fails with DeviceUnreachable and nothing is changed.
@idempotent
@httpRequestTests([
    {
        id: "PutACameraWithTheDefaultPort"
        documentation: "The address and name are in the body; the port defaults to 52381."
        protocol: restJson1
        method: "PUT"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/cameras/stage-left"
        headers: { "Content-Type": "application/json" }
        body: """
            {
              "name": "Stage left",
              "address": "192.168.5.40",
              "port": 52381
            }
            """
        bodyMediaType: "application/json"
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            cameraId: "stage-left"
            name: "Stage left"
            address: "192.168.5.40"
            port: 52381
        }
    }
])
@http(method: "PUT", uri: "/v1/control/devices/{deviceId}/cameras/{cameraId}", code: 200)
@operationGroup(group: "camera.configure")
operation PutCamera {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        @httpLabel
        cameraId: CameraId

        /// A name for people, for example "Stage left".
        name: CameraName

        /// The camera's IP address on the device's LAN.
        @required
        address: CameraAddress

        /// Its VISCA over IP port (UDP).
        port: CameraPort = 52381
    }

    output := {
        /// The camera as the device saved it.
        @required
        camera: CameraSummary
    }

    errors: [
        DeviceNotFound
        DeviceUnreachable
        CameraRefused
    ]
}

/// Removes a camera from the device (an AWS IoT command execution, helios-ptz-camera-remove-v1,
/// Helios's ptz.camera.remove). Removing one the device doesn't have succeeds. The camera itself
/// is left as it is. The device must be online, as for PutCamera.
@idempotent
@http(method: "DELETE", uri: "/v1/control/devices/{deviceId}/cameras/{cameraId}", code: 200)
@operationGroup(group: "camera.configure")
operation DeleteCamera {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        @httpLabel
        cameraId: CameraId
    }

    output := {
        /// Whether the device had the camera.
        @required
        removed: Boolean
    }

    errors: [
        DeviceNotFound
        DeviceUnreachable
        CameraRefused
    ]
}

/// Moves a camera to one of its presets (an AWS IoT command execution,
/// helios-ptz-preset-recall-v1, Helios's ptz.preset.recall; VISCA's memory recall). The answer
/// comes once the camera has acknowledged the command; the move itself takes a few seconds
/// more. The camera may be on air, so clients ask the person first. A camera refuses a preset
/// number beyond the ones it has (CameraRefused, camera_error); one it has but never saved may
/// move nowhere. The device must be online, as for PutCamera.
@httpRequestTests([
    {
        id: "RecallPresetThree"
        documentation: "The camera and preset are in the path; there's no body."
        protocol: restJson1
        method: "POST"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/cameras/stage-left/presets/3/recall"
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            cameraId: "stage-left"
            preset: 3
        }
    }
])
@http(
    method: "POST"
    uri: "/v1/control/devices/{deviceId}/cameras/{cameraId}/presets/{preset}/recall"
    code: 200
)
@operationGroup(group: "camera.operate")
operation RecallCameraPreset {
    input: CameraPresetInput

    output: CameraCommandOutput

    errors: [
        DeviceNotFound
        DeviceUnreachable
        CameraNotFound
        CameraRefused
    ]
}

/// Saves where a camera points now (pan, tilt, zoom and focus) as one of its presets, replacing
/// what that preset held (an AWS IoT command execution, helios-ptz-preset-save-v1, Helios's
/// ptz.preset.save; VISCA's memory set). It can't be undone, so clients ask the person first.
/// The answer comes once the camera has finished saving. The device must be online, as for
/// PutCamera.
@http(
    method: "POST"
    uri: "/v1/control/devices/{deviceId}/cameras/{cameraId}/presets/{preset}/save"
    code: 200
)
@operationGroup(group: "camera.configure")
operation SaveCameraPreset {
    input: CameraPresetInput

    output: CameraCommandOutput

    errors: [
        DeviceNotFound
        DeviceUnreachable
        CameraNotFound
        CameraRefused
    ]
}

/// Moves a camera to its home position (an AWS IoT command execution, helios-ptz-home-v1,
/// Helios's ptz.home; VISCA's pan-tilt home). As RecallCameraPreset: the answer comes once the
/// camera has acknowledged it, and clients ask the person first.
@http(method: "POST", uri: "/v1/control/devices/{deviceId}/cameras/{cameraId}/home", code: 200)
@operationGroup(group: "camera.operate")
operation HomeCamera {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        @httpLabel
        cameraId: CameraId
    }

    output: CameraCommandOutput

    errors: [
        DeviceNotFound
        DeviceUnreachable
        CameraNotFound
        CameraRefused
    ]
}

structure CameraPresetInput {
    @required
    @httpLabel
    deviceId: DeviceId

    @required
    @httpLabel
    cameraId: CameraId

    @required
    @httpLabel
    preset: PresetNumber
}

structure CameraCommandOutput {
    /// When the camera acknowledged the command (recall, home) or finished it (save), by the
    /// device's clock.
    @required
    at: DateTime
}

// --- Streams -------------------------------------------------------------------------------

/// Lists a device's streams, desired and reported.
@readonly
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/streams", code: 200)
@operationGroup(group: "stream.view")
operation ListStreams {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId
    }

    output := with [DeviceConnection] {
        @required
        streams: StreamList

        /// The device's recordings storage. Absent if the device doesn't report one.
        recording: RecordingStorage
    }

    errors: [
        DeviceNotFound
        DeviceStateUnavailable
    ]
}

/// Gets one stream, desired and reported.
@readonly
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/streams/{streamId}", code: 200)
@operationGroup(group: "stream.view")
operation GetStream {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        @httpLabel
        streamId: StreamId
    }

    output := with [DeviceConnection] {
        @required
        stream: StreamDescription
    }

    errors: [
        DeviceNotFound
        StreamNotFound
    ]
}

/// Sets a stream live: it runs whenever its source is there. Idempotent. The response comes once
/// the device has taken it (helios-stream-start-v1), with the stream `starting` or
/// `waiting_for_input`; going on air takes a few seconds more.
@idempotent
@http(method: "POST", uri: "/v1/control/devices/{deviceId}/streams/{streamId}/start", code: 202)
@operationGroup(group: "stream.operate")
operation StartStream {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        @httpLabel
        streamId: StreamId

        @idempotencyToken
        clientToken: ClientToken
    }

    output: StreamChangeOutput

    errors: [
        DeviceNotFound
        StreamNotFound
        DeviceUnreachable
    ]
}

/// Sets a stream stopped (helios-stream-stop-v1). Idempotent.
@idempotent
@http(method: "POST", uri: "/v1/control/devices/{deviceId}/streams/{streamId}/stop", code: 202)
@operationGroup(group: "stream.operate")
operation StopStream {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        @httpLabel
        streamId: StreamId

        @idempotencyToken
        clientToken: ClientToken
    }

    output: StreamChangeOutput

    errors: [
        DeviceNotFound
        StreamNotFound
        DeviceUnreachable
    ]
}

/// Changes a stream's source, profile, bitrate, ceiling or recording (helios-stream-update-v1).
/// Members left out are unchanged. The device applies them all or none: a refusal gives
/// StreamChangeRefused with every reason. The destination has its own operation,
/// SetStreamDestination.
@idempotent
@httpRequestTests([
    {
        id: "UpdateStreamToARtmpSourceAndProfile"
        documentation: "A source union, a profile name and a bitrate override in the body."
        protocol: restJson1
        method: "PATCH"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/streams/pocket"
        headers: { "Content-Type": "application/json" }
        body: """
            {
              "source": { "rtmp": { "key": "ingest" } },
              "profile": "hevc-720p",
              "bitrate": { "overrideKbps": 3000 },
              "clientToken": "6a1f0c2e-1111-4222-8333-944455556666"
            }
            """
        bodyMediaType: "application/json"
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            streamId: "pocket"
            source: { rtmp: { key: "ingest" } }
            profile: "hevc-720p"
            bitrate: { overrideKbps: 3000 }
            clientToken: "6a1f0c2e-1111-4222-8333-944455556666"
        }
    }
    {
        id: "UpdateStreamToStopRecording"
        documentation: "Recording switched off; the device restarts the stream's encoder."
        protocol: restJson1
        method: "PATCH"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/streams/pocket"
        headers: { "Content-Type": "application/json" }
        body: """
            {
              "record": false,
              "clientToken": "6a1f0c2e-1111-4222-8333-944455556667"
            }
            """
        bodyMediaType: "application/json"
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            streamId: "pocket"
            record: false
            clientToken: "6a1f0c2e-1111-4222-8333-944455556667"
        }
    }
])
@http(method: "PATCH", uri: "/v1/control/devices/{deviceId}/streams/{streamId}", code: 202)
@operationGroup(group: "stream.configure")
operation UpdateStream {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        @httpLabel
        streamId: StreamId

        source: Source

        profile: ProfileName

        bitrate: BitrateSetting

        sourceCeilingPercent: SourceCeilingPercent

        /// Records the stream on the device as sent (LLD 4, section 16). Switching it restarts
        /// the stream's encoder, a few seconds' gap.
        record: Boolean

        @idempotencyToken
        clientToken: ClientToken
    }

    output: StreamChangeOutput

    errors: [
        DeviceNotFound
        StreamNotFound
        SettingUnavailable
        DeviceUnreachable
        StreamChangeRefused
    ]
}

/// Sets where a stream's video goes: an SRT or SRTLA URL (DestinationUrl). Its own operation
/// because it decides where a device's video is sent; the response shows the previous
/// destination as well as the new one. The URL goes to the device sealed to its key (it can hold a
/// passphrase, and AWS keeps a command's parameters); the cloud keeps it, encrypted at rest, so
/// GetStream can show it to operators.
@idempotent
@httpRequestTests([
    {
        id: "SetStreamDestinationToAnSrtUrl"
        documentation: "The destination is one URL in the body."
        protocol: restJson1
        method: "PUT"
        uri: "/v1/control/devices/d-01JD5VY2K7M9Q4R6T8V0X2Z4B6/streams/pocket/destination"
        headers: { "Content-Type": "application/json" }
        body: """
            {
              "url": "srt://ingest.example.com:4001?streamid=publish/live/pocket&latency=2000",
              "clientToken": "6a1f0c2e-1111-4222-8333-944455556666"
            }
            """
        bodyMediaType: "application/json"
        params: {
            deviceId: "d-01JD5VY2K7M9Q4R6T8V0X2Z4B6"
            streamId: "pocket"
            url: "srt://ingest.example.com:4001?streamid=publish/live/pocket&latency=2000"
            clientToken: "6a1f0c2e-1111-4222-8333-944455556666"
        }
    }
])
@http(method: "PUT", uri: "/v1/control/devices/{deviceId}/streams/{streamId}/destination", code: 202)
@operationGroup(group: "stream.route")
operation SetStreamDestination {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        @httpLabel
        streamId: StreamId

        @required
        url: DestinationUrl

        @idempotencyToken
        clientToken: ClientToken
    }

    output := {
        @required
        stream: StreamDescription

        /// The destination before this change (the one last set through this API if any, else the
        /// reported one).
        previous: DestinationUrl

        /// The `stream` shadow's version: the one written for a device on desired state, the one
        /// read for a device on commands (deprecated, as `pending` is).
        @required
        shadowVersion: Long
    }

    errors: [
        DeviceNotFound
        StreamNotFound
        InvalidDestination
        DeviceUnreachable
        StreamChangeRefused
    ]
}

/// Asks the device for the stream's status now (a stream.status command), with its recent log
/// lines. Fails with DeviceUnreachable if the device doesn't answer in time.
@readonly
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/streams/{streamId}/status", code: 200)
@operationGroup(group: "stream.view")
operation GetStreamStatus {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        @required
        @httpLabel
        streamId: StreamId
    }

    output := {
        @required
        stream: StreamReported

        /// The stream's most recent encoder log lines, oldest first.
        log: LogLines
    }

    errors: [
        DeviceNotFound
        StreamNotFound
        DeviceUnreachable
    ]
}

/// What a change returns: the stream as it is after the change. For a device on commands it has
/// applied it already; for one on desired state, GetStream shows when reported has caught up.
structure StreamChangeOutput {
    @required
    stream: StreamDescription

    /// The `stream` shadow's version: the one written for a device on desired state, the one
    /// read for a device on commands (deprecated, as `pending` is).
    @required
    shadowVersion: Long
}

// --- Shapes: devices -----------------------------------------------------------------------

/// Whether the device is connected to AWS IoT now, for the reads served from what it last
/// reported. While it's offline, that report can be old: clients say so, with the report's
/// time, rather than show it as current.
@mixin
structure DeviceConnection {
    /// Whether the device is connected to AWS IoT now, if known.
    connected: Boolean

    /// When it last connected or disconnected.
    connectionChangedAt: DateTime
}

structure DeviceSummary {
    @required
    deviceId: DeviceId

    @required
    thingName: ThingName

    /// Its name for people (SetDeviceName), if it has one. Clients show this when it's there,
    /// and the thing name or device ID when it isn't.
    name: DeviceName

    @required
    role: DeviceRole

    @required
    status: DeviceStatus

    /// Whether the device is connected to AWS IoT now, if known.
    connected: Boolean

    /// When it last connected or disconnected.
    connectionChangedAt: DateTime

    /// The Helios version it last reported.
    heliosVersion: String
}

list DeviceSummaryList {
    member: DeviceSummary
}

/// A Synology NAS's system, as its Helios synology module last read it from DSM's own files
/// (`/etc.defaults/VERSION`, `/etc.defaults/synoinfo.conf`). Helios reads it when it starts and
/// every hour, so a DSM update shows within the hour (or at once: DSM restarts packages when it
/// updates).
///
/// The shadow's reported state, snake_case: `{"dsm": {"version": "7.2.2", "build": 72806,
/// "update": 11}, "model": "DS220+", "platform": "geminilake", "read_at": <RFC 3339>}`. A
/// member Helios couldn't read is left out; without `dsm.version` the shadow isn't reported.
structure SynologySystem {
    /// DSM's version, for example 7.2.2.
    @required
    dsmVersion: SynologyText

    /// DSM's build number, for example 72806.
    @range(min: 0)
    dsmBuild: Integer

    /// The update installed on that build (DSM's "Update 11"), 0 for none.
    @range(min: 0)
    dsmUpdate: Integer

    /// The model, for example DS220+.
    model: SynologyText

    /// The platform (DSM's name for the board), for example geminilake or v1000.
    platform: SynologyText

    /// When Helios last read it.
    readAt: DateTime
}

/// A value read from DSM's files.
@length(min: 1, max: 64)
string SynologyText

/// A module's state, from the `helios` shadow: for example running, failed, disabled.
@length(min: 1, max: 32)
string ModuleState

map ModuleStateMap {
    key: ModuleName
    value: ModuleState
}

@length(min: 1, max: 32)
@pattern("^[a-z][a-z0-9-]*$")
string ModuleName

// --- Shapes: inputs ------------------------------------------------------------------------

list InputList {
    member: Input
}

/// Something a device can stream from.
union Input {
    camera: CameraInput
    audio: AudioInput
    rtmp: RtmpIngestInput
    test: TestPatternInput
}

/// A USB camera (or HDMI capture device): a V4L2 capture node, and its own audio if it has one.
structure CameraInput {
    /// How to select it as a source: its key (`<vid>:<pid>:<serial>`) if it has a serial
    /// number, else its port (`usb:<port>`), which changes if it's plugged in elsewhere.
    @required
    selector: DeviceSelector

    /// Its USB port, for example 1-1.3.
    @required
    port: UsbPort

    product: String

    manufacturer: String

    /// Whether it has its own audio capture device.
    @required
    hasAudio: Boolean

    /// What it can capture, if the device has read it (V4L2).
    formats: VideoFormatList
}

/// An audio-only capture device (a USB microphone), which a camera source can pair with.
structure AudioInput {
    @required
    selector: DeviceSelector

    @required
    port: UsbPort

    product: String

    manufacturer: String
}

/// An RTMP ingest key: a camera publishes to it (push), and a stream reads it.
structure RtmpIngestInput {
    @required
    key: RtmpKey

    /// The URL to set on the camera, with the device's LAN address, for example
    /// rtmp://192.168.5.31:1935/live/ingest. Absent if the device has no LAN address now.
    publishUrl: String

    /// Who is publishing to the key now, if anyone.
    publisher: RtmpPublisher
}

structure RtmpPublisher {
    /// The camera's IP address.
    @required
    address: String

    @required
    since: DateTime

    /// The incoming video, from nginx's statistics: codec (for example H264), size and bitrate.
    videoCodec: String

    width: Integer

    height: Integer

    videoKbps: Integer
}

/// The generated test pattern (with a tone).
structure TestPatternInput {}

structure VideoFormat {
    /// The V4L2 pixel format or codec: for example MJPG, YUYV, H264.
    @required
    pixelFormat: String

    @required
    width: Integer

    @required
    height: Integer

    /// The frame rates offered at this size.
    @required
    fps: FpsList
}

list VideoFormatList {
    member: VideoFormat
}

list FpsList {
    member: Float
}

/// `usb:<port>` (for example usb:1-1.3) or `<vid>:<pid>:<serial>` (for example
/// 0bda:5830:CAM1), as in the device's configuration.
@length(min: 5, max: 200)
@pattern("^(usb:[0-9]+-[0-9]+(\\.[0-9]+)*|[0-9a-fA-F]{4}:[0-9a-fA-F]{4}:[^\\s]+)$")
string DeviceSelector

/// A USB port as the kernel names it: bus, then the port chain (for example 1-1.3).
@pattern("^[0-9]+-[0-9]+(\\.[0-9]+)*$")
string UsbPort

/// An RTMP ingest key: `ingest`, or `ingest-<n>` for additional cameras (owner's convention).
@pattern("^ingest(-[1-9][0-9]{0,2})?$")
string RtmpKey

// --- Shapes: profiles ----------------------------------------------------------------------

list ProfileList {
    member: ProfileDescription
}

/// An encoding profile defined on the device. Read-only here: profiles are defined in the
/// device's configuration.
structure ProfileDescription {
    @required
    name: ProfileName

    /// The video encoder: copy, libx264, libx265, h264_rkmpp, hevc_rkmpp, h264_v4l2m2m.
    @required
    video: String

    /// What encodes: ffmpeg, belacoder or ceracoder.
    @required
    encoder: String

    @required
    bitrateMode: BitrateMode

    @required
    bitrateKbps: Integer

    @required
    minBitrateKbps: Integer

    @required
    maxBitrateKbps: Integer

    /// WIDTHxHEIGHT, if the profile scales.
    scale: String

    /// aac, none or copy.
    @required
    audio: String
}

enum BitrateMode {
    FIXED = "fixed"
    ADAPTIVE = "adaptive"
}

/// A stream or profile name: letters, digits, - and _ (as on the device).
@length(min: 1, max: 64)
@pattern("^[A-Za-z0-9_-]+$")
string ProfileName

@length(min: 1, max: 64)
@pattern("^[A-Za-z0-9_-]+$")
string StreamId

// --- Shapes: streams -----------------------------------------------------------------------

list StreamList {
    member: StreamDescription
}

/// A stream: what's been asked of it through this API (desired) and what the device reports
/// (reported).
structure StreamDescription {
    @required
    streamId: StreamId

    @required
    desired: StreamDesired

    /// What the device last reported. Absent if it never has.
    reported: StreamReported

    /// Whether the device hasn't caught up with the desired state yet. Always false for a device
    /// on commands, which applies a change before the response; computed only for devices whose
    /// Helios predates the stream commands, and removed with them.
    @deprecated(message: "Changes are commands now; a change's response shows the result.", since: "2026-11-26")
    @required
    pending: Boolean

    /// Desired values a device on desired state refused, and why. A device on commands refuses a
    /// change in the response instead (StreamChangeRefused).
    rejected: RejectedSettingList
}

/// What's been asked of a stream through this API: for a device on commands, the cloud's record
/// of the settings it last applied (stored encrypted at rest, so a destination's passphrase is
/// shown to operators); for one on desired state, the shadow's desired state.
structure StreamDesired {
    @required
    state: DesiredState

    /// Set only if changed through this API; else the stream's configured source applies.
    source: Source

    profile: ProfileName

    destination: DestinationUrl

    bitrate: BitrateSetting

    sourceCeilingPercent: SourceCeilingPercent

    /// Set only if changed through this API; else the stream's configured `record` applies.
    record: Boolean
}

enum BitrateCapReason {
    /// The uplinks' automatic shaping rates.
    SHAPING = "shaping"
}

structure StreamReported {
    @required
    state: StreamState

    @required
    since: DateTime

    @required
    source: Source

    @required
    profile: ProfileName

    @required
    destination: DestinationUrl

    /// The bitrate in use, kbps: the override if there is one, else the profile's.
    @required
    bitrateKbps: Integer

    bitrateOverrideKbps: Integer

    /// An adaptive RTMP stream's ceiling from its camera's bitrate.
    bitrateCeilingKbps: Integer

    /// A cap on the encoder's bitrate below bitrateKbps, kbps, while one applies: for an SRTLA
    /// stream whose uplinks all have shaping, 85% of their current rates less the stream's audio
    /// (128 kbit/s, none without audio), at least 100 (LLD 3, section 11.11.7). Absent once that
    /// is at or above bitrateKbps.
    bitrateCapKbps: Integer

    /// Why bitrateCapKbps applies.
    bitrateCapReason: BitrateCapReason

    /// The camera's video bitrate (RTMP), kbps.
    sourceKbps: Integer

    encoder: EncoderFigures

    /// Active links of an SRTLA destination.
    activeLinks: Integer

    lastError: String

    /// The stream's local recording. Absent from devices without recordings.
    recording: StreamRecording
}

/// A stream's local recording (LLD 4, section 16): MPEG-TS segments at
/// `<dir>/<stream>/<run start>-<n>.ts` on the device.
structure StreamRecording {
    @required
    state: RecordingState

    /// This encoder run's files, relative to the storage's `dir`, such as
    /// `pocket/20261126T101500Z-*.ts`.
    files: String

    /// The newest segment's file name, as of the device's last check (every minute).
    segment: String

    /// When this run's recording began.
    since: DateTime

    lastError: String
}

enum RecordingState {
    /// The stream isn't set to record.
    OFF = "off"

    /// Set to record; the stream isn't running.
    IDLE = "idle"

    RECORDING = "recording"

    /// The recordings storage isn't mounted.
    UNAVAILABLE = "unavailable"

    /// Above its limit with nothing left to delete; new runs don't record.
    DISK_FULL = "disk_full"

    ERROR = "error"
}

/// Where the device keeps recordings. The oldest closed segments are deleted when it fills.
structure RecordingStorage {
    @required
    dir: String

    /// Whether `dir` is a mounted filesystem; recording needs it.
    @required
    mounted: Boolean

    /// Above its limit with nothing left to delete.
    @required
    full: Boolean

    totalBytes: Long

    freeBytes: Long

    segments: Integer

    oldest: DateTime

    lastError: String
}

structure EncoderFigures {
    fps: Float

    bitrateKbps: Float

    dropFrames: Long

    dupFrames: Long

    speed: Float
}

enum DesiredState {
    LIVE = "live"
    STOPPED = "stopped"
}

/// Where a stream is in its life (LLD 4, section 6.4).
enum StreamState {
    STOPPED = "stopped"
    WAITING_FOR_INPUT = "waiting_for_input"
    STARTING = "starting"
    LIVE = "live"
    RECONNECTING = "reconnecting"
    FAILED = "failed"
}

/// Where a stream's video comes from: one of the inputs the device reports (ListInputs).
union Source {
    camera: CameraSource
    rtmp: RtmpSource
    test: TestSource
}

structure CameraSource {
    @required
    video: DeviceSelector

    /// Its audio: the camera's own (the same selector) or a separate audio device. Absent: none.
    audio: DeviceSelector
}

structure RtmpSource {
    @required
    key: RtmpKey
}

structure TestSource {
    /// WIDTHxHEIGHT, default 1280x720.
    @pattern("^[0-9]{2,4}x[0-9]{2,4}$")
    size: String

    @range(min: 1, max: 120)
    fps: Integer
}

/// A bitrate override, within the profile's limits, or back to the profile's own bitrate.
union BitrateSetting {
    overrideKbps: BitrateKbps

    /// Clears the override.
    profileDefault: Unit
}

@range(min: 100, max: 100000)
integer BitrateKbps

/// Adaptive RTMP streams: the ceiling follows the camera's bitrate times this percentage; 0
/// keeps the stream's bitrate as the ceiling.
@range(min: 0, max: 400)
integer SourceCeilingPercent

structure RejectedSetting {
    /// The desired member the device refused: source, profile, destination, bitrate,
    /// sourceCeilingPercent, record.
    @required
    setting: String

    @required
    reason: String

    @required
    at: DateTime
}

list RejectedSettingList {
    member: RejectedSetting
}

/// Log lines, for display only.
list LogLines {
    member: String
}

/// An SRT or SRTLA destination, and nothing else (owner, 2026-11-21):
///
///     srt://<host>:<port>?<parameters>      direct, over one uplink
///     srtla://<host>:<port>?<parameters>    bonded (srtla_rec), over the device's own uplinks
///
/// - host: a host name or IP address (letters, digits, - . _; an IPv6 address in brackets).
/// - port: 1 to 65535.
/// - parameters, each at most once, percent-encoded, and no others:
///   - streamid: up to 512 characters of letters, digits and / _ . - : = ,
///   - latency: milliseconds, 20 to 30000 (default 2000). Milliseconds, as in SRT's own URIs
///     (not ffmpeg's microseconds).
///   - passphrase: 10 to 79 characters of letters, digits and - . _ ~ ! $ ' ( ) * + , ; : @
///     (SRT passphrases aren't secrets here, owner 2026-11-21).
///
/// The pattern below checks only the shape; the service and the device check every rule above
/// and refuse anything else (InvalidDestination). The device builds its own SRT URL from the
/// parts, so this text never reaches a child process as-is.
@length(min: 10, max: 1024)
@pattern("^srt(la)?://(\\[[0-9A-Fa-f:.]+\\]|[A-Za-z0-9._-]+):[0-9]{1,5}(\\?[^\\s#]*)?$")
string DestinationUrl

/// Makes a change safe to retry: the same token within an hour returns the first result.
@length(min: 1, max: 64)
@pattern("^[A-Za-z0-9_-]+$")
string ClientToken

// --- Shapes: Wi-Fi -------------------------------------------------------------------------

/// A Wi-Fi network's name. At most 32 bytes in UTF-8: the device refuses a longer one.
@length(min: 1, max: 32)
string WifiSsid

/// A WPA2/WPA3-Personal passphrase: 8 to 63 printable ASCII characters, or a 64-digit hex
/// pre-shared key (which can't be used for WPA3).
@sensitive
@length(min: 8, max: 64)
@pattern("^([ -~]{8,63}|[0-9A-Fa-f]{64})$")
string WifiPassphrase

/// A network the device is set to join.
structure WifiNetwork {
    @required
    ssid: WifiSsid

    /// The passphrase as last set through this API, from the cloud's record (stored encrypted at
    /// rest; for operators). Absent for an open network, and for one set before the cloud kept
    /// passphrases or on the device by other means.
    passphrase: WifiPassphrase

    /// open or personal.
    @required
    security: WifiSecurity

    @required
    hidden: Boolean
}

enum WifiSecurity {
    OPEN = "open"
    PERSONAL = "personal"
}

list WifiNetworkList {
    member: WifiNetwork
}

// --- Shapes: cellular hotspots -------------------------------------------------------------

/// A hotspot's operator-given name, which identifies it on the device. 1 to 64 characters, no
/// control characters.
@length(min: 1, max: 64)
@pattern("^[^\\x00-\\x1F\\x7F]+$")
string HotspotName

/// A hotspot's management address on the LAN: an IP address or host name, no scheme, path, port,
/// slash or whitespace. 1 to 253 characters.
@length(min: 1, max: 253)
@pattern("^[^\\x00-\\x20\\x7F/]+$")
string HotspotHost

/// The hotspot's management port (the web interface's TCP port, or the SSH port for a GL.iNet
/// device).
@range(min: 1, max: 65535)
integer HotspotPort

/// A management secret (a password, or an SSH password for GL.iNet). Sealed to the device in
/// transit; never reported or returned.
@sensitive
@length(min: 1, max: 1024)
string HotspotSecret

/// Which adapter the device uses to read a hotspot. New vendors may be added.
enum HotspotVendor {
    /// Netgear Nighthawk (M6, M1): the `model.json` web API.
    NETGEAR = "netgear"

    /// Fujisoft +F FS030W: the `ajax_get.cgi` endpoints. Needs no credential.
    FUJISOFT = "fujisoft"

    /// GL.iNet (Mudi 7, GL-E5800): `ubus` over SSH. Needs the root SSH credential.
    GLINET = "glinet"
}

/// Whether a hotspot has a management credential set. `password` means one is stored (sealed to
/// the device); the credential itself is never returned.
enum HotspotSecurity {
    NONE = "none"
    PASSWORD = "password"
}

/// A hotspot's management credential. The secret is sealed to the device in transit; only that
/// device can open it, and it is never stored or logged in the clear.
structure HotspotCredential {
    /// The management user, when the hotspot needs one (GL.iNet's is `root`). Left out when the
    /// secret alone is enough.
    username: String

    @required
    secret: HotspotSecret
}

/// A cellular signal reading. Each metric is absent when the current radio access technology
/// doesn't provide it or the device reported a sentinel for it.
structure CellularSignal {
    /// Reference Signal Received Power, dBm.
    rsrpDbm: Integer

    /// Reference Signal Received Quality, dB.
    rsrqDb: Integer

    /// Signal-to-Interference-plus-Noise Ratio, dB.
    sinrDb: Integer

    /// Received Signal Strength Indicator, dBm.
    rssiDbm: Integer
}

list BandLabelList {
    member: String
}

/// A mobile hotspot the device reads cellular signal from: its configuration merged with its
/// latest reading. The management credential is never included.
structure Hotspot {
    @required
    name: HotspotName

    @required
    vendor: HotspotVendor

    /// The uplink interface that currently reaches the hotspot.
    @required
    interface: InterfaceName

    /// The configured management-address override; absent when the address is auto-detected from
    /// the interface's default gateway.
    host: HotspotHost

    @required
    port: HotspotPort

    /// Whether a management credential is set.
    @required
    security: HotspotSecurity

    /// The address actually polled for the latest reading: the `host` override, or the interface's
    /// auto-detected IPv4 default gateway. Absent before the first read.
    address: String

    /// The registered operator's display name.
    operator: String

    /// The radio access technology, as the device names it (for example `5G` or `LTE`).
    technology: String

    /// Whether the connection is roaming.
    roaming: Boolean

    /// The serving cell identity, as the device reports it.
    cellId: String

    /// The operator's PLMN as `MCC-MNC`.
    plmn: String

    /// The band labels in use (for example `B2`, `n41`).
    bands: BandLabelList

    /// The LTE (or the connection's primary) signal.
    lte: CellularSignal

    /// The 5G NR signal, when the device connects over 5G.
    nr5g: CellularSignal

    /// Why the device couldn't read the hotspot at its last attempt (the interface is absent, has
    /// no gateway to auto-detect, or the hotspot didn't answer). Absent when the last read
    /// succeeded.
    error: String
}

list HotspotList {
    member: Hotspot
}

// --- Shapes: cameras -----------------------------------------------------------------------

/// A camera's ID on its device, chosen when it's added: lowercase letters, digits and hyphens.
@length(min: 1, max: 32)
@pattern("^[a-z0-9][a-z0-9-]*$")
string CameraId

/// A camera's name for people, as DeviceName: 1 to 64 characters, no control characters, and no
/// spaces at either end.
@length(min: 1, max: 64)
@pattern("^[^\\x00-\\x1F\\x7F\\s]([^\\x00-\\x1F\\x7F]*[^\\x00-\\x1F\\x7F\\s])?$")
string CameraName

/// An IPv4 or IPv6 address, with no brackets, port, zone or host name. The device refuses one
/// that doesn't parse or isn't on a local network.
@length(min: 2, max: 39)
@pattern("^[0-9A-Fa-f.:]+$")
string CameraAddress

@range(min: 1, max: 65535)
integer CameraPort

/// A camera preset. VISCA's numbers go from 0 to 255; how many a camera has depends on the
/// camera.
@range(min: 0, max: 255)
integer PresetNumber

/// A camera the device controls.
structure CameraSummary {
    @required
    cameraId: CameraId

    name: CameraName

    @required
    address: CameraAddress

    @required
    port: CameraPort
}

list CameraList {
    member: CameraSummary
}

/// Why the device or the camera refused a camera command. Nothing changed.
enum CameraRefusalReason {
    /// The device already has the most cameras it keeps (16).
    TOO_MANY = "too_many"

    /// The address doesn't parse as an IP address.
    INVALID_ADDRESS = "invalid_address"

    /// The address isn't on a local network.
    NOT_LOCAL = "not_local"

    /// The camera didn't answer on the device's LAN (off, or the address or port is wrong).
    NO_ANSWER = "no_answer"

    /// The camera answered with a VISCA error, for example for a preset it doesn't have.
    CAMERA_ERROR = "camera_error"

    /// The device's Helios has no camera control (it's older, or its ptz module isn't running).
    UNSUPPORTED = "unsupported"
}

// --- Errors --------------------------------------------------------------------------------

/// The device has no stream with this ID.
@error("client")
@httpError(404)
structure StreamNotFound {
    message: String
}

/// The device hasn't reported this yet (it may never have connected).
@error("client")
@httpError(409)
structure DeviceStateUnavailable {
    message: String
}

/// The source or profile isn't one the device last reported: not attached, not an ingest key
/// it has, or not one of its profiles. The device would refuse it.
@error("client")
@httpError(409)
structure SettingUnavailable {
    message: String

    /// source or profile.
    setting: String
}

/// The destination isn't an SRT or SRTLA URL within DestinationUrl's rules.
@error("client")
@httpError(400)
structure InvalidDestination {
    message: String

    /// The part that's wrong: scheme, host, port, a parameter's name or value.
    part: String
}

/// The device refused the Wi-Fi change: it has no Wi-Fi adapter, already has the most networks
/// it keeps (16), found the SSID or passphrase invalid, couldn't open the sealed passphrase, or
/// can't take it at all (no key to seal to, or a Helios without Wi-Fi commands).
@error("client")
@httpError(409)
structure WifiNetworkRefused {
    message: String

    /// no_adapter, too_many, invalid_ssid, invalid_passphrase, secret_unreadable (the device
    /// couldn't open the sealed passphrase), no_secrets_key (the device reports no key to seal
    /// it to; nothing was sent), unsupported (its Helios has no Wi-Fi commands) or apply_failed.
    reason: String
}

/// The device refused the hotspot change: the name, interface, host or port is invalid, it
/// already has the most hotspots it keeps (16), it couldn't open the sealed credential, or it
/// can't take the change at all (no key to seal a credential to, or a Helios without cellular
/// commands). Nothing changed.
@error("client")
@httpError(409)
structure HotspotRefused {
    message: String

    /// invalid_name, invalid_interface, invalid_host, invalid_port, too_many, secret_unreadable
    /// (the device couldn't open the sealed credential), no_secrets_key (the device reports no key
    /// to seal it to; nothing was sent) or unsupported (its Helios has no cellular commands).
    reason: String
}

/// The device can't take uplink shaping rules: its Helios is older, or its net module isn't
/// running, or it's older than a field the call uses (`unsupported`); or a rule's automatic
/// fields don't fit together (`invalid_rule`).
@error("client")
@httpError(409)
structure ShapingRefused {
    message: String

    @required
    reason: ShapingRefusalReason
}

enum ShapingRefusalReason {
    UNSUPPORTED = "unsupported"

    /// A rule's automatic fields don't fit together (see ShapingRule).
    INVALID_RULE = "invalid_rule"
}

/// The device has no camera with this ID.
@error("client")
@httpError(404)
structure CameraNotFound {
    message: String
}

/// The device or the camera refused a camera command, or the camera didn't answer.
@error("client")
@httpError(409)
structure CameraRefused {
    message: String

    @required
    reason: CameraRefusalReason
}

/// The device refused a stream change and changed nothing. Every refused setting is listed.
@error("client")
@httpError(409)
structure StreamChangeRefused {
    message: String

    @required
    refused: RefusedSettingList
}

list RefusedSettingList {
    member: RefusedSetting
}

structure RefusedSetting {
    /// The input member refused: source, profile, destination, bitrate, sourceCeilingPercent or
    /// record.
    @required
    setting: String

    /// Why, for people.
    @required
    reason: String
}

/// The device refused to go down and changed nothing: streams are live (send `force` to go
/// ahead anyway), or its Helios has no power commands.
@error("client")
@httpError(409)
structure DevicePowerRefused {
    message: String

    /// streams_live or unsupported.
    @required
    reason: String

    /// The live streams, when the reason is streams_live.
    liveStreams: StreamIdList
}

list StreamIdList {
    member: StreamId
}

/// The caller's teams may read this device but not change it.
@error("client")
@httpError(403)
structure AccessDenied {
    message: String
}

/// The device didn't answer the command in time: it may be offline.
@error("server")
@httpError(504)
structure DeviceUnreachable {
    message: String
}
