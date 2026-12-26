#!/usr/bin/env python3
"""Checks the command vectors (test-vectors/*-commands-v*.json) against a reference reading of
model/device.smithy: every case marked valid must pass it and every invalid one must fail it.

The reference covers what the model says about the arguments' shape (required members,
unions with exactly one member, no unknown members, the patterns and ranges). The device
checks more (that a profile exists, a bitrate within the profile's limits), and that's tested
in Helios, not here.
"""

import json
import re
import sys

STREAM_ID = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
PROFILE = STREAM_ID
DEVICE_SELECTOR = re.compile(
    r"^(usb:[0-9]+-[0-9]+(\.[0-9]+)*|[0-9a-fA-F]{4}:[0-9a-fA-F]{4}:[^\s]+)$"
)
RTMP_KEY = re.compile(r"^ingest(-[1-9][0-9]{0,2})?$")
SIZE = re.compile(r"^[0-9]{2,4}x[0-9]{2,4}$")
CAMERA_ID = re.compile(r"^[a-z0-9][a-z0-9-]*$")
CAMERA_NAME = re.compile(r"^[^\x00-\x1F\x7F\s]([^\x00-\x1F\x7F]*[^\x00-\x1F\x7F\s])?$")
CAMERA_ADDRESS = re.compile(r"^[0-9A-Fa-f.:]+$")
SHAPING_MATCH = re.compile(r"^([A-Za-z0-9_.-]{1,15}|[A-Za-z0-9_.-]{0,14}\*)$")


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


def integer(value, low, high):
    require(isinstance(value, int) and not isinstance(value, bool), "not an integer")
    require(low <= value <= high, f"{value} outside {low}..{high}")


def string(value, pattern, low=1, high=1024):
    require(isinstance(value, str), "not a string")
    require(low <= len(value) <= high, "wrong length")
    require(pattern.match(value), f"{value!r} doesn't match")


def union(value, variants):
    require(isinstance(value, dict) and len(value) == 1, "a union has exactly one member")
    (name, inner), = value.items()
    require(name in variants, f"unknown union member {name}")
    variants[name](inner)


def unit(value):
    require(value == {}, "a Unit member is {}")


def source(value):
    def camera(v):
        members(v, ["video", "audio"], ["video"])
        string(v["video"], DEVICE_SELECTOR, 5, 200)
        if "audio" in v:
            string(v["audio"], DEVICE_SELECTOR, 5, 200)

    def rtmp(v):
        members(v, ["key"], ["key"])
        string(v["key"], RTMP_KEY)

    def test(v):
        members(v, ["size", "fps"])
        if "size" in v:
            string(v["size"], SIZE)
        if "fps" in v:
            integer(v["fps"], 1, 120)

    union(value, {"camera": camera, "rtmp": rtmp, "test": test})


def sealed(value):
    members(value, ["sealed"], ["sealed"])
    members(value["sealed"], ["enc", "ct"], ["enc", "ct"])
    for part in ("enc", "ct"):
        require(isinstance(value["sealed"][part], str) and value["sealed"][part], f"{part} is empty")


def setting(set_value):
    return lambda value: union(value, {"set": set_value, "configured": unit})


def boolean(value):
    require(isinstance(value, bool), "not a boolean")


UPDATE = {
    "source": setting(source),
    "profile": setting(lambda v: string(v, PROFILE, 1, 64)),
    "destination": setting(sealed),
    "bitrate": setting(lambda v: integer(v, 100, 100000)),
    "source_ceiling_percent": setting(lambda v: integer(v, 0, 400)),
    "record": setting(boolean),
}


def stream_only(args):
    members(args, ["stream_id"], ["stream_id"])
    string(args["stream_id"], STREAM_ID, 1, 64)


def update(args):
    members(args, ["stream_id", *UPDATE], ["stream_id"])
    string(args["stream_id"], STREAM_ID, 1, 64)
    for name, check in UPDATE.items():
        if name in args:
            check(args[name])


def text(value, low, high):
    """A screen's text: trimmed, control characters other than newlines dropped, then counted."""
    require(isinstance(value, str), "not a string")
    cleaned = "".join(c for c in value if c == "\n" or not (ord(c) < 32 or 127 <= ord(c) < 160)).strip()
    require(low <= len(cleaned) <= high, f"{len(cleaned)} characters outside {low}..{high}")


def one_of(value, allowed):
    require(value in allowed, f"{value!r} isn't one of {allowed}")


def screen(value):
    def message(v):
        members(v, ["title", "body", "severity"], ["title"])
        text(v["title"], 1, 40)
        if "body" in v:
            text(v["body"], 0, 300)
        if "severity" in v:
            one_of(v["severity"], ["info", "success", "warning", "error"])

    def result(v):
        members(v, ["outcome", "title", "body"], ["outcome"])
        one_of(v["outcome"], ["accepted", "rejected"])
        if "title" in v:
            text(v["title"], 0, 40)
        if "body" in v:
            text(v["body"], 0, 160)

    union(value, {"status": unit, "blank": unit, "test": unit, "message": message, "result": result})


def display_idle(args):
    members(args, ["idle"], ["idle"])
    setting(screen)(args["idle"])


def power(args):
    members(args, ["force"])
    if "force" in args:
        require(isinstance(args["force"], bool), "force is a boolean")


def camera_set(args):
    members(args, ["camera_id", "name", "address", "port"], ["camera_id", "address"])
    string(args["camera_id"], CAMERA_ID, 1, 32)
    if "name" in args:
        string(args["name"], CAMERA_NAME, 1, 64)
    string(args["address"], CAMERA_ADDRESS, 2, 39)
    if "port" in args:
        integer(args["port"], 1, 65535)


def camera_only(args):
    members(args, ["camera_id"], ["camera_id"])
    string(args["camera_id"], CAMERA_ID, 1, 32)


def preset(args):
    members(args, ["camera_id", "preset"], ["camera_id", "preset"])
    string(args["camera_id"], CAMERA_ID, 1, 32)
    integer(args["preset"], 0, 255)



def shaping_set(args):
    members(args, ["rules", "delay_threshold_ms"], ["rules"])

    def rule(value):
        members(
            value,
            ["match", "rate_kbps", "auto", "start_from_stream", "min_kbps", "max_kbps"],
            ["match", "rate_kbps"],
        )
        string(value["match"], SHAPING_MATCH, 1, 15)
        integer(value["rate_kbps"], 100, 1000000)
        for flag in ("auto", "start_from_stream"):
            if flag in value:
                require(isinstance(value[flag], bool), f"{flag} is a boolean")
        for bound in ("min_kbps", "max_kbps"):
            if bound in value:
                integer(value[bound], 100, 1000000)
        if not value.get("auto", False):
            for name in ("start_from_stream", "min_kbps", "max_kbps"):
                require(name not in value, f"{name} only with auto")
        require(value.get("min_kbps", 0) <= value["rate_kbps"], "min_kbps above rate_kbps")
        require(value["rate_kbps"] <= value.get("max_kbps", 1000000), "max_kbps below rate_kbps")

    def rules(value):
        require(isinstance(value, list), "rules is a list")
        require(len(value) <= 16, "at most 16 rules")
        for each in value:
            rule(each)

    union(args["rules"], {"set": rules, "configured": unit})
    if "delay_threshold_ms" in args:
        require("set" in args["rules"], "delay_threshold_ms only with set")
        integer(args["delay_threshold_ms"], 10, 500)


COMMANDS = {
    "helios-stream-start-v1": stream_only,
    "helios-stream-stop-v1": stream_only,
    "helios-stream-update-v1": update,
    "helios-display-idle-v1": display_idle,
    "helios-power-reboot-v1": power,
    "helios-power-poweroff-v1": power,
    "helios-ptz-camera-set-v1": camera_set,
    "helios-ptz-camera-remove-v1": camera_only,
    "helios-ptz-preset-recall-v1": preset,
    "helios-ptz-preset-save-v1": preset,
    "helios-ptz-home-v1": camera_only,
    "helios-net-shaping-set-v1": shaping_set,
}


def main(paths):
    failures = 0
    for path in paths:
        with open(path, encoding="utf-8") as file:
            cases = json.load(file)["cases"]
        names = [case["name"] for case in cases]
        if len(names) != len(set(names)):
            print(f"{path}: duplicate case names")
            failures += 1
        for case in cases:
            check = COMMANDS.get(case["command"])
            if check is None:
                print(f"{path}: {case['name']}: unknown command {case['command']}")
                failures += 1
                continue
            try:
                check(case["args"])
                passed, why = True, ""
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
