$version: "2"

namespace tv.kenley.helios.control

use tv.kenley.helios.contract#DateTime
use tv.kenley.helios.contract#DeviceId
use tv.kenley.helios.contract#DeviceNotFound

// Location history (LLD 17): what the cloud keeps from the devices' `gps` shadow updates
// (LLD 10). Each 2D or 3D fix a device reports is kept 30 days from when AWS IoT received it:
// every 25 m (at most every 10 s) while moving, and once an hour while still. Fixes reported
// while the device was offline never reach the cloud, so a history can have gaps. Deleting
// the device (the admin API's DeleteDevice) deletes its history. These reads come from the
// cloud's store, not the device, so they work while it's offline.
//
// Since LLD 18 the history also keeps the positions the cloud finds from a device's Wi-Fi and
// Bluetooth scans (`source` network), and the latest of those is GetDeviceLocation's
// `networkLocation`. A `not_found` lookup isn't a position, so it isn't in the history.

/// Lists a device's past fixes, newest first, from its last 30 days. Empty when it has none in
/// the range (no fix, no gps module, or nothing reported since the history began).
///
/// **These are the device's exact positions**, as GetDeviceLocation's are: anyone allowed to
/// read the device can see where it was. Keep positions out of logs, tickets and anything
/// shared.
@readonly
@paginated(inputToken: "nextToken", outputToken: "nextToken", pageSize: "maxResults", items: "locations")
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/locations", code: 200)
@operationGroup(group: "location.view")
operation ListDeviceLocations {
    input := {
        @required
        @httpLabel
        deviceId: DeviceId

        /// Only fixes at or after this time. Absent: 30 days ago.
        @httpQuery("startTime")
        startTime: DateTime

        /// Only fixes before this time. Absent: now. Must be after `startTime`
        /// (ValidationException otherwise).
        @httpQuery("endTime")
        endTime: DateTime

        @httpQuery("nextToken")
        nextToken: String

        /// At most this many fixes in a page; 100 when absent.
        @httpQuery("maxResults")
        @range(min: 1, max: 500)
        maxResults: Integer
    }

    output := {
        @required
        locations: DeviceLocationRecordList

        nextToken: String
    }

    errors: [
        DeviceNotFound
    ]
}

// --- Shapes --------------------------------------------------------------------------------

list DeviceLocationRecordList {
    member: DeviceLocationRecord
}

/// Where a position in the history came from.
enum LocationSource {
    /// The device's GPS receiver.
    GPS = "gps"

    /// The cloud's lookup of the device's Wi-Fi and Bluetooth scan (LLD 18).
    NETWORK = "network"
}

/// One position the device reported, or the cloud found from its scan.
structure DeviceLocationRecord {
    /// The position, as GetDeviceLocation returns a fix: mode 2d or 3d, with a position. Its
    /// `time` is the receiver's; when the receiver gave none, it's `receivedAt`. A network
    /// position is mode 2d, with `time` the scan's and `horizontalErrorM` the provider's
    /// accuracy radius.
    @required
    fix: GpsFix

    /// Where it came from. Absent on rows stored before LLD 18: those are `gps`.
    source: LocationSource

    /// Satellites used in the fix, when the device reported them.
    @range(min: 0)
    satellitesUsed: Integer

    /// When AWS IoT received the report (for a network position, the scan). It's kept 30 days
    /// from then.
    @required
    receivedAt: DateTime
}
