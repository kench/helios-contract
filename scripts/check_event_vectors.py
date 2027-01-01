#!/usr/bin/env python3
"""Checks the event vectors (test-vectors/*-events-v*.json) against a reference reading of
model/events.smithy: every case marked valid must pass it and every invalid one must fail it.

Each case is one MQTT message as a device publishes it: its topic and the envelope
`{"v", "id", "correlation_id", "ts", "thing", "module", "type", "payload"}` (`correlation_id`
null or absent on an event), with the payload one of
HeliosDeviceEvents' inputs. The reference covers what the model says (required members, no
unknown members, ranges, patterns, the link and scan limits, and for a scan: no locally
administered Wi-Fi address, no address twice, strongest first) and the 5 KB message budget
(LLD 15, section 4.3). Receivers ignore unknown members in practice; the vectors pin what devices send,
so here they're refused.
"""

import json
import re
import sys
from datetime import datetime

ULID = re.compile(r"^[0-9A-HJKMNP-TV-Z]{26}$")
THING = re.compile(r"^[a-zA-Z0-9:_-]{1,128}$")
NAME = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
INTERFACE = re.compile(r"^[^/\s]{1,15}$")
MAX_MESSAGE_BYTES = 5 * 1024


class Invalid(Exception):
    pass


def require(condition, why):
    if not condition:
        raise Invalid(why)


def members(value, allowed, required=()):
    require(isinstance(value, dict), "not an object")
    unknown = set(value) - set(allowed)
    require(not unknown, f"unknown members {sorted(unknown)}")
    for name in required:
        require(name in value, f"{name} is required")


def integer(value, low=None, high=None):
    require(isinstance(value, int) and not isinstance(value, bool), "not an integer")
    require(low is None or value >= low, f"{value} below {low}")
    require(high is None or value <= high, f"{value} above {high}")


def number(value):
    require(isinstance(value, (int, float)) and not isinstance(value, bool), "not a number")


def boolean(value):
    require(isinstance(value, bool), "not a boolean")


def string(value, pattern):
    require(isinstance(value, str), "not a string")
    require(pattern.match(value), f"{value!r} doesn't match")


def text(value):
    require(isinstance(value, str) and value, "not a string")


def date_time(value):
    require(isinstance(value, str) and value.endswith("Z"), "not an RFC 3339 UTC time")
    try:
        datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError as error:
        raise Invalid(f"not an RFC 3339 time: {error}") from error


def metric_range(value):
    members(value, ("min", "avg", "max"), ("min", "avg", "max"))
    for name in ("min", "avg", "max"):
        number(value[name])
    require(value["min"] <= value["avg"] <= value["max"], "not min <= avg <= max")


def optional(value, name, check, *args):
    if name in value:
        check(value[name], *args)


def window(value):
    members(value, ("start", "duration_ms", "samples"), ("start", "duration_ms", "samples"))
    date_time(value["start"])
    integer(value["duration_ms"], 1000, 60000)
    integer(value["samples"], 0, 60)


def encoder(value):
    members(
        value,
        ("kind", "fps", "bitrate_kbps", "drop_frames", "dup_frames", "speed"),
        ("kind",),
    )
    text(value["kind"])
    for name in ("fps", "bitrate_kbps", "speed"):
        optional(value, name, metric_range)
    for name in ("drop_frames", "dup_frames"):
        optional(value, name, integer, 0)


def link(value):
    members(
        value,
        (
            "interface", "kind", "connected_s", "weak_s", "timed_out", "rtt_ms", "rtt_min_ms",
            "bitrate_kbps", "window", "in_flight", "naks", "cc_loss_permille", "tx_bytes",
            "tx_dropped", "reset", "wifi_signal_dbm", "shaping_rate_kbps",
        ),
        ("interface", "kind", "connected_s"),
    )
    string(value["interface"], INTERFACE)
    text(value["kind"])
    integer(value["connected_s"], 0, 60)
    optional(value, "weak_s", integer, 0, 60)
    for name in ("timed_out", "rtt_min_ms", "naks", "tx_bytes", "tx_dropped", "shaping_rate_kbps"):
        optional(value, name, integer, 0)
    for name in ("rtt_ms", "bitrate_kbps", "window", "in_flight", "cc_loss_permille"):
        optional(value, name, metric_range)
    optional(value, "reset", boolean)
    optional(value, "wifi_signal_dbm", integer)


def output(value):
    members(
        value,
        ("id", "transport", "state", "negotiated_latency_ms", "active_links", "total_links", "links"),
        ("id", "transport", "state", "links"),
    )
    string(value["id"], NAME)
    require(value["transport"] in ("srt", "srtla"), f"unknown transport {value['transport']!r}")
    require(
        value["state"] in ("starting", "up", "degraded", "down", "no_uplinks"),
        f"unknown state {value['state']!r}",
    )
    optional(value, "negotiated_latency_ms", integer, 0)
    optional(value, "total_links", integer, 0)
    if "active_links" in value:
        counts = value["active_links"]
        members(counts, ("min", "max"), ("min", "max"))
        integer(counts["min"], 0)
        integer(counts["max"], counts["min"])
    links = value["links"]
    require(isinstance(links, list), "links is not a list")
    require(len(links) <= 6, f"{len(links)} links, at most 6")
    for entry in links:
        link(entry)
    interfaces = [entry["interface"] for entry in links]
    require(len(interfaces) == len(set(interfaces)), "a link is listed twice")


def stream_metrics(value):
    members(
        value,
        ("stream_id", "session_id", "seq", "window", "final", "encoder", "source_kbps", "output"),
        ("stream_id", "session_id", "seq", "window", "output"),
    )
    string(value["stream_id"], NAME)
    string(value["session_id"], ULID)
    integer(value["seq"], 0)
    window(value["window"])
    optional(value, "final", boolean)
    optional(value, "encoder", encoder)
    optional(value, "source_kbps", metric_range)
    output(value["output"])


MAC = re.compile(r"^[0-9a-f]{2}(:[0-9a-f]{2}){5}$")


def signal(value):
    integer(value, -127, 0)


def wifi_access_point(value):
    members(value, ("bssid", "signal_dbm", "frequency_mhz", "channel"), ("bssid", "signal_dbm"))
    string(value["bssid"], MAC)
    # A locally administered address (hotspots, extra networks) isn't fixed: never sent.
    require(not int(value["bssid"][:2], 16) & 0x02, f"{value['bssid']} is locally administered")
    signal(value["signal_dbm"])
    optional(value, "frequency_mhz", integer, 2400, 7125)
    optional(value, "channel", integer, 1, 233)


def bluetooth_beacon(value):
    members(value, ("address", "signal_dbm"), ("address", "signal_dbm"))
    string(value["address"], MAC)
    signal(value["signal_dbm"])


def strongest_first(entries, check, key):
    require(isinstance(entries, list), "not a list")
    require(len(entries) <= 20, f"{len(entries)} entries, at most 20")
    for entry in entries:
        check(entry)
    addresses = [entry[key] for entry in entries]
    require(len(addresses) == len(set(addresses)), "an address is listed twice")
    signals = [entry["signal_dbm"] for entry in entries]
    require(signals == sorted(signals, reverse=True), "not strongest first")


def network_scan(value):
    members(value, ("scanned_at", "wifi", "bluetooth"), ("scanned_at", "wifi", "bluetooth"))
    date_time(value["scanned_at"])
    strongest_first(value["wifi"], wifi_access_point, "bssid")
    strongest_first(value["bluetooth"], bluetooth_beacon, "address")


EVENTS = {
    ("stream", "stream.metrics"): stream_metrics,
    ("gps", "gps.network_scan"): network_scan,
}


def message(topic, envelope):
    members(
        envelope,
        ("v", "id", "correlation_id", "ts", "thing", "module", "type", "payload"),
        ("v", "id", "ts", "thing", "module", "type", "payload"),
    )
    # Helios's envelope has it on every message: a command's ID on a response, null otherwise.
    require(envelope.get("correlation_id") is None, "an event has no correlation_id")
    require(envelope["v"] == 1, f"unknown envelope version {envelope['v']!r}")
    string(envelope["id"], ULID)
    date_time(envelope["ts"])
    string(envelope["thing"], THING)
    parts = topic.split("/")
    require(len(parts) == 4 and parts[0] == "helios" and parts[2] == "evt", f"not an event topic: {topic}")
    require(parts[1] == envelope["thing"], "the topic's thing isn't the envelope's")
    require(parts[3] == envelope["module"], "the topic's module isn't the envelope's")
    check = EVENTS.get((envelope["module"], envelope["type"]))
    require(check is not None, f"unknown event {envelope['module']}/{envelope['type']}")
    check(envelope["payload"])
    size = len(json.dumps(envelope, separators=(",", ":")).encode())
    require(size <= MAX_MESSAGE_BYTES, f"{size} bytes, over the 5 KB budget")


def main(paths):
    failures = 0
    for path in paths:
        with open(path) as file:
            cases = json.load(file)["cases"]
        names = [case["name"] for case in cases]
        if len(names) != len(set(names)):
            print(f"{path}: case names aren't unique")
            failures += 1
        for case in cases:
            why = None
            try:
                message(case["topic"], case["message"])
                passed = True
            except Invalid as error:
                passed, why = False, str(error)
            if passed != case["valid"]:
                expected = "valid" if case["valid"] else "invalid"
                print(f"{path}: {case['name']}: expected {expected}, reference says {why or 'valid'}")
                failures += 1
        print(f"{path}: {len(cases)} cases")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
