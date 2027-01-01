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

/// Lists a device's past fixes, newest first, from its last 30 days. Empty when it has none in
/// the range (no fix, no gps module, or nothing reported since the history began).
///
/// **These are the device's exact positions**, as GetDeviceLocation's are: anyone allowed to
/// read the device can see where it was. Keep positions out of logs, tickets and anything
/// shared.
@readonly
@paginated(inputToken: "nextToken", outputToken: "nextToken", pageSize: "maxResults", items: "locations")
@http(method: "GET", uri: "/v1/control/devices/{deviceId}/locations", code: 200)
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

/// One fix the device reported.
structure DeviceLocationRecord {
    /// The fix, as GetDeviceLocation returns it: mode 2d or 3d, with a position. Its `time` is
    /// the receiver's; when the receiver gave none, it's `receivedAt`.
    @required
    fix: GpsFix

    /// Satellites used in the fix, when the device reported them.
    @range(min: 0)
    satellitesUsed: Integer

    /// When AWS IoT received the report. The fix is kept 30 days from then.
    @required
    receivedAt: DateTime
}
