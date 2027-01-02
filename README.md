# helios-contract

The contract between [helios](https://github.com/kench/helios) (the on-device agent) and
[helios-cloud](https://github.com/kench/helios-cloud) (the cloud side). It is the single
source of truth for:

- the **Bootstrap API**: the device API (`HeliosBootstrap`) and the admin API
  (`HeliosBootstrapAdmin`), modelled in [Smithy](https://smithy.io/),
- the **Control API** (`HeliosControl`, namespace `tv.kenley.helios.control`): operators and
  agents see devices and their streams and start, stop and adjust them (HLD section 7.3),
- the **challenge test vectors**, used by both sides to test the signed bootstrap challenge,
- the **device commands** (`HeliosDeviceCommands`, namespace `tv.kenley.helios.device`): the
  AWS IoT commands the cloud sends a device (stream start, stop, update and status; the display's idle
  screen; reboot and power-off; camera control) and its answers, with argument test vectors. Writes
  to a device are commands, its shadows reported-only (Notion: *Helios - State Management:
  Tenets and Practices*). The reported shadows' shapes come later.

Design docs (Notion): *Helios - Bootstrap API*, *Helios - LLD 1*, section 4.8, and the HLD,
section 7.3 (the Control API).

> **Status:** draft. CI runs `smithy build` on every pull request; the model validates with no
> errors. The only warnings are `MemberShouldReferenceResource` on `deviceId` members, which
> Smithy raises because both the admin and control services have their own `Device` resource.

## Layout

```
model/
  common.smithy      shapes shared by both services (MAC, thing name, PIN, errors, ...)
  bootstrap.smithy   device API: Bootstrap, AnswerChallenge, plus protocol tests
  admin.smithy       admin API: the Device resource and its operations
  control.smithy     control API: devices, their inputs, profiles, location and uplinks, and the Stream and Camera resources
  control-metrics.smithy  control API: a stream's metrics sessions and windows (LLD 15)
  control-locations.smithy  control API: a device's location history (LLD 17)
  device.smithy      device commands: stream start, stop, update and status, display idle, power, ptz, net shaping (not an HTTP API)
  events.smithy      device events: stream.metrics, gps.network_scan (MQTT, not an HTTP API)
smithy-build.json    build config: OpenAPI 3.1 output for each service
test-vectors/
  challenge-v1.json  challenge message, digest and signature vectors (TEST KEY ONLY)
  stream-commands-v1.json  valid and invalid arguments of the stream commands
  display-commands-v1.json valid and invalid arguments of the display commands
  power-commands-v1.json   valid and invalid arguments of the power commands
  ptz-commands-v1.json     valid and invalid arguments of the ptz (camera) commands
  shaping-commands-v1.json valid and invalid arguments of the net shaping command
  control-reports-v1.json  a device's reports in, the Control API's read responses out
  stream-events-v1.json    valid and invalid stream.metrics messages, topic and envelope
  gps-events-v1.json       valid and invalid gps.network_scan messages (made-up addresses only)
scripts/
  generate_challenge_vectors.py   regenerates challenge-v1.json
  check_command_vectors.py        checks the command vectors against a reference reading of the model
  check_event_vectors.py          checks the event vectors against a reference reading of the model
  check_challenge_vectors.py      checks the vector files (run in CI)
  check_report_vectors.py         checks the report vectors against the built Control API OpenAPI
  requirements.txt                Python dependencies for both scripts
.github/workflows/ci.yml          CI and releases
```

## Protocol and wire format

Both services use `aws.protocols#restJson1`, which works for any HTTP/JSON service, not only
AWS ones. In practice that means:

- JSON member names are the Smithy member names (camelCase), for example `heliosVersion`.
- Blobs (`nonce`, `signature`) are base64 strings. Timestamps use `@timestampFormat("date-time")`
  (RFC 3339).
- `Bootstrap` returns a union as the whole body: `{"identity": {...}}` or
  `{"challenge": {...}}`. `AnswerChallenge` returns the identity object itself.
- Errors use the HTTP status from `@httpError` and name the error in the `X-Amzn-Errortype`
  header (for example `DeviceDisabled`). Several errors share 403, so clients go by the
  error type, not only the status code.
- Invalid input is rejected with `smithy.framework#ValidationException` (400).
- The admin and control APIs use SigV4 (`@sigv4(name: "execute-api")`), matching IAM
  authorization on API Gateway (the control API's callers assume `helios-operator`). The device
  API has no authentication. All three are served by one API Gateway REST API, under
  `/v1/device`, `/v1/admin` and `/v1/control`.
- Browsers call the control API with access tokens from the identity provider instead (Helios
  LLD 16). Each control operation names the operation group it needs (`@operationGroup`). A
  token's caller may use a device when one of their teams has that group on it, set with the
  admin API's `SetDeviceGroups`, or a level that stands for it, set with `SetDeviceAccess`
  (`read`: every view group; `write`: every group). Any group makes the device visible. A device
  they can't see is `DeviceNotFound` (404); one they can see but not use this way is
  `AccessDenied` (403); `ListDevices` lists only what they can see, so a page may hold fewer
  than `maxResults`.
- Control API changes (`StartStream`, `StopStream`, `UpdateStream`, `SetStreamDestination`)
  write the device's `stream` shadow and return 202: the device applies them when it can and
  reports the result in `GetStream` (`pending`, `rejected`). They take an optional
  `clientToken` (`@idempotencyToken`), so a retry is safe.
- Power changes (`RebootDevice`, `PowerOffDevice`) are AWS IoT command executions, like the Wi-Fi
  changes below (`helios-power-reboot-v1`, `helios-power-poweroff-v1`; Helios's `power.reboot` and
  `power.poweroff`) and return 202 once the device has taken them, with what it's doing and when
  it goes down (about 5 seconds later). The device refuses while a stream is live unless the
  request sets `force`, giving `DevicePowerRefused` (409, `reason` `streams_live` with
  `liveStreams`, or `unsupported` for a Helios without them). They aren't retried: a timed-out
  request may have taken the device down. A powered-off device comes back only by hand.
- `GetStreamStatus` is an AWS IoT command execution too (`helios-stream-status-v1`; Helios's
  `stream.status`, since Helios 0.2.0): it asks the device for the stream as it is now, with its
  encoder's recent log lines, and changes nothing. It fails with `DeviceUnreachable` if the
  device doesn't answer in time.
- Wi-Fi changes (`SetWifiNetwork`, `DeleteWifiNetwork`) are the exception: they're AWS IoT
  command executions (`helios-net-wifi-set`, `helios-net-wifi-remove`; Helios's `net.wifi.set`
  and `net.wifi.remove`) and return 200 once the device answers, because the passphrase is a
  secret a shadow mustn't hold. AWS keeps executions, so the service seals the passphrase to the
  device's `secrets_key` first (HPKE, RFC 9180: DHKEM(P-256, HKDF-SHA256), HKDF-SHA256,
  AES-128-GCM; `info` `helios secret v1 <thing>`, AAD `wifi.passphrase <ssid>`): AWS holds only
  ciphertext, and the service never stores or logs the plaintext. If the device doesn't answer in
  time the call fails with `DeviceUnreachable` and nothing is changed. Both are idempotent (a network is identified by its SSID). The SSID goes
  in the body or the query string, never the path, since it can hold any character.
  `WifiPassphrase` is `@sensitive`. `ListWifiNetworks` reads the `net` shadow and never returns
  passphrases.
- Camera control (the `Camera` resource): a device controls PTZ cameras on its LAN that take
  VISCA over IP (UDP, port 52381 by default; BirdDog's X and P series). `PutCamera` and
  `DeleteCamera` add and remove one; `RecallCameraPreset`, `SaveCameraPreset` and `HomeCamera`
  move it or save where it points. All five are AWS IoT command executions (`helios-ptz-*-v1`;
  Helios's `ptz` module) and return 200 once the device answers: for a recall or home, once the
  camera acknowledged it (the move takes a few seconds more); for a save, once it's done. The
  device only sends to addresses on a local network, so a camera can't be used to reach
  anything beyond its LAN. Refusals are `CameraRefused` (409, with `reason`), an unknown
  camera `CameraNotFound` (404), and a device that doesn't answer `DeviceUnreachable`.
  Moving a camera that may be on air, and replacing a preset, are changes clients ask the
  person about first. `ListCameras` reads the `ptz` shadow, in camera ID order; entries that
  don't fit `CameraSummary` are left out.
- Uplink shaping (LLD 3, section 11): each shaped uplink sends at most its rule's rate, with
  the device's own control traffic (MQTT, its HTTPS calls) ahead of its streams, so commands
  still reach a device whose stream fills its uplink. Rules are ordered `{match, rateKbps}`
  pairs (an interface name or a prefix ending in `*`; 100 to 1,000,000 kbit/s; at most 16),
  and an uplink takes the first that matches. `PutUplinkShaping` replaces them and
  `ResetUplinkShaping` goes back to the device's `helios.toml` ones, both through one AWS IoT
  command execution (`helios-net-shaping-set-v1`; Helios's `net` module), answered once the
  device has saved them. A Helios without it is `ShapingRefused` (409, `unsupported`).
  `GetUplinkShaping` reads the `net` shadow's `shaping`; rules that don't fit `ShapingRule`
  are left out. What each uplink applied (CAKE or HTB, its classes' counters, or why not) is
  `shaping` in `GetDeviceUplinks`.
- Automatic shaping (LLD 3, section 11.11): a rule with `auto: true` has the device set the
  rate itself, from the delay the uplink adds under load as srtla_send measures it, between
  `minKbps` and `maxKbps` (defaults 500 and 100,000). `rateKbps` stays required: it's the rate
  an automatic rule starts from or, with `startFromStream`, the one it holds while no stream
  uses the uplink; with a stream, `startFromStream` starts from (bitrate + audio) / 0.85, the
  rate the cap below leaves the stream its full bitrate at. The automatic fields without `auto`, or bounds that aren't
  `minKbps <= rateKbps <= maxKbps`, are `ShapingRefused` (`invalid_rule`). `delayThresholdMs`
  (10 to 500 ms, default 30) is set with the rules and dropped by `ResetUplinkShaping`. Each
  automatic uplink reports `auto` (its start rate, bounds, phase, signal, delay and baseline)
  in `GetDeviceUplinks`, with `rateKbps` the rate it has set. An SRTLA stream whose uplinks
  are all shaped is capped at 85% of their rates less its audio (at least 100 kbit/s), while
  that's below its bitrate: `bitrateCapKbps` and `bitrateCapReason` in its status.
- `GetDeviceLocation` reads the `gps` shadow (LLD 10): the current fix (or the last one while
  there's none), receivers and satellites. **It returns the device's exact position**, which
  the device reports by design, to anyone allowed to call the Control API; implementations
  mustn't log positions. Since LLD 18 a fix has a `quality` (`good` or `poor`, judged on the
  device from its satellites' signals and HDOP), and `networkLocation` is the cloud's latest
  lookup of the device's Wi-Fi and Bluetooth scan (`found` with a position and accuracy, or
  `not_found`).
- `GetDeviceUplinks` reads the `net` and `stream` shadows (LLD 3): each interface, its public
  IPv4 check, and whether each SRTLA bond has it bonded or in standby. Public addresses are
  personal data: returned only with `?includePublicAddresses=true`, never logged.
  `sharesPublicAddressWith` (interface names) is always returned.
- A device's `name` (`DeviceName`) is a label for people in the device's record, not an
  identifier: two devices may share one, and clients identify devices by `deviceId`. Operators
  set it with `SetDeviceName` (`PUT …/name`) and remove it with `DeleteDeviceName`; both change
  only the cloud's record, so the device needn't be online. Clients show the name when there is
  one, and the thing name or device ID otherwise. The admin API's `RegisterDevice` and
  `UpdateDevice` can set it too.
- Control API unions (`Source`, `Input`, `BitrateSetting`) are objects with one member, for
  example `{"rtmp": {"key": "ingest"}}`; `{"profileDefault": {}}` clears a bitrate override.
- `DestinationUrl` is an SRT or SRTLA URL only (`srt://host:port?streamid=…&latency=…&passphrase=…`,
  latency in milliseconds); its documentation lists every rule, which the service and the
  device both enforce.
- `Pin` is `@sensitive`, so generated code redacts it from `toString` and logs.
- Device events (`events.smithy`, `HeliosDeviceEvents`) are MQTT messages, not an API: each
  operation's input is the `payload` of Helios's envelope `{"v", "id", "correlation_id", "ts",
  "thing", "module", "type", "payload"}` (`correlation_id` null on an event) on
  `helios/<thing>/evt/<module>`, snake_case like the commands. The first
  is `stream.metrics` (LLD 15): one 10 s window of a live stream's encoder, output and per-link
  figures, under 5 KB, with links named by interface and never by address.
- `gps.network_scan` (LLD 18) on `helios/<thing>/evt/gps`: the Wi-Fi access points and
  Bluetooth beacons a device hears (at most 20 of each, strongest first, addresses and signals
  only, never a network's name), sent while it has no `good` GPS fix. The device leaves out
  `_nomap` networks, locally administered Wi-Fi addresses, random private Bluetooth addresses
  and its own interfaces. A scan locates the device like a fix: never log one.
- `ListStreamSessions` and `GetStreamMetrics` (`control-metrics.smithy`) read what the cloud
  kept from those events (session summaries 28 days, windows 14), so they work while the
  device is offline. `GetStreamMetrics` takes `afterSeq` (only newer windows, to follow a live
  session) and `step` (`10s`, `1m`, `5m`: windows merged into buckets, the lowest minimum, the
  highest maximum and averages weighted by samples).
- `ListDeviceLocations` (`control-locations.smithy`) reads the location history the cloud keeps
  from the `gps` shadow's updates (LLD 17): each 2D or 3D fix, newest first, 30 days from when
  it was received, between `startTime` and `endTime`. Like `GetDeviceLocation` it returns exact
  positions; `DeleteDevice` deletes a device's history. Each record's `source` says whether it
  came from the GPS or the network lookup (LLD 18); older rows have none and are GPS.

## Building

```sh
smithy build        # needs the Smithy CLI (1.75.0); Maven dependencies come from smithy-build.json
python3 scripts/check_challenge_vectors.py test-vectors/challenge-*.json   # needs `cryptography`
python3 scripts/check_command_vectors.py test-vectors/*-commands-v*.json
python3 scripts/check_event_vectors.py test-vectors/*-events-v*.json
python3 scripts/check_report_vectors.py \
  build/smithy/control-api/openapi/HeliosControl.openapi.json test-vectors/control-reports-v*.json
```

`test-vectors/control-reports-v1.json` pins how a device's reports become Control API read
responses: each case is the `reported` section of the device's named shadows, a read request
and the response (status, error type, and for a 200 the body). They were recorded from
helios-cloud's Control API, with nothing kept in the cloud's settings. Both sides that serve the
API must answer them alike: helios-cloud from the shadows, and Helios's on-device console (LLD 13)
from the modules' own reports. Error messages, fields from the shadow's metadata
(`reportedAt`) and the device's connection (`connected`, `connectionChangedAt`, which only the
cloud knows) aren't compared.

The Smithy CLI version is pinned in `.github/workflows/ci.yml` (`SMITHY_VERSION`) and must match
the dependency versions in `smithy-build.json`. Bump them together, and regenerate the SBOM
(`sbom.cdx.json`, with `.github/scripts/sbom.sh`).

The outputs go to `build/smithy/<projection>/openapi/`:

- `device-api`: OpenAPI 3.1 for `HeliosBootstrap`
- `admin-api`: OpenAPI 3.1 for `HeliosBootstrapAdmin`

The schemas in the OpenAPI output are JSON Schema 2020-12. The `helios` Rust client checks its
hand-written `serde` types against them and against the protocol-test bodies in the model.

## How the other repositories use this one

Both include this repository as a **git submodule pinned to a tagged release**, so a contract
change reaches each side only when that repository bumps the submodule.

- **helios-cloud** generates Java types from the model (Smithy Java type code generation, Java 25)
  for the bootstrap Lambdas, and can generate a Java client for the admin API (SigV4) for
  provisioning tools. The code generation config lives in helios-cloud, not here.
- **helios** uses hand-written Rust types for the two device operations, tested against the
  OpenAPI schemas, the protocol-test bodies and the challenge vectors.

## Challenge test vectors

`test-vectors/challenge-v1.json` holds:

- a P-256 **test** key pair (committed on purpose, never to be registered for a real device),
- a challenge (`challengeId`, `nonce`) and the request's adapters,
- one signature in DER (base64) and raw `r||s` (hex) form, for testing the PKCS#11
  raw-to-DER conversion,
- cases with the exact message bytes and SHA-256 digest, and whether the signature should
  verify: `valid`, `different-macs` and `different-nonce`.

The message is:

```
helios-bootstrap-v1\n<challengeId>\n<nonce base64, as received>\n<MACs sorted ascending, joined with ",">
```

with no trailing newline. To regenerate (this creates a new key and new signatures):

```sh
python3 scripts/generate_challenge_vectors.py > test-vectors/challenge-v1.json
```

## CI and releases

`.github/workflows/ci.yml` runs on every pull request, on pushes to `main`, and on version tags:

- **Smithy build:** installs the pinned Smithy CLI (checking its published SHA-256), runs
  `smithy build`, which fails on any validation error, and uploads the OpenAPI files as the
  `openapi` artifact. It also runs `check_report_vectors.py`, so every recorded response fits
  the API the model generates.
- **Challenge test vectors:** runs `check_challenge_vectors.py` on the challenge vectors,
  `check_command_vectors.py` on the command vectors and `check_event_vectors.py` on the event
  vectors.
- **Release:** pushing a tag `vX.Y.Z` (once both jobs pass) creates a GitHub release with the
  OpenAPI files and the test vectors attached.

`smithy build` checks that the protocol tests in the model are well-formed, but it doesn't run
them. They are run by the consumers: `helios-cloud` against its Java implementation, and
`helios` against its Rust types.

## Versioning

- The API version is in the path (`/v1`). Within v1, changes may only add things: new optional
  members, new operations, new enum values. Clients ignore unknown members and must cope with
  unknown enum values.
- Each tag on this repository is a release that `helios` and `helios-cloud` can pin.

## To do

- [x] Fix any validator findings from the first CI run of `smithy build`.
- [x] CI: run `smithy build`, check the challenge vectors, and attach the OpenAPI outputs to
      each tagged release.
- [ ] Add the MQTT message shapes from LLD 2 (events: `stream.metrics` and `gps.network_scan` so far, in `events.smithy`).

## License

[CC0 1.0 Universal](LICENSE).
