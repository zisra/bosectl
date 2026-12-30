"""JSON interface from the macOS app to the existing Python Bluetooth backend.

Runs for as long as the app does, answering one JSON request per line:
    {}                              read everything
    {"quick": true}                 read only what changes on its own
    {"control": ..., "value": ...}  change a setting and read it back
    {"control": "power", "value": false}  turn the headphones off
Adding "among" limits which device addresses may be connected to.
A reply with "retry" means the connection failed and a new helper may succeed.
"""

import json
import select
import sys
import time

import pybmap
from pybmap.devices import get_device
from pybmap.errors import BmapUnreachableError

# Only one process can hold the headphones' control channel, so release it
# between bursts of requests. Reopening takes about 0.1 s.
IDLE_SECONDS = 3
QUICK_FIELDS = {"battery", "mode", "audio", "anr", "eq"}


def read_device(device, *, fields=None, previous=None, confirmed_mode=None):
    snapshot = dict(previous or {}, model=device.device_info["name"])
    unavailable = list(snapshot.get("unavailable", []))
    snapshot["unavailable"] = unavailable

    if fields is None or "battery" in fields:
        snapshot["battery"] = device.battery()

    def read(key, label, getter):
        if fields is not None and key not in fields:
            return
        if label in unavailable:
            unavailable.remove(label)
        try:
            value = getter()
            if value is not None:
                snapshot[key] = value
                return
        except pybmap.BmapConnectionError:
            raise
        except pybmap.BmapError:
            pass
        snapshot[key] = None
        unavailable.append(label)

    snapshot["canPowerOff"] = device.can_write("power")
    if device.has_feature("product_name"):
        read("name", "Device name", device.name)
    if device.has_feature("firmware"):
        read("firmware", "Firmware version", device.firmware)

    # The app shows a control for everything below, so skip what it can't change.
    features = {
        "anr": ("anr", "Noise cancellation", "anr"),
        "sidetone": ("sidetone", "Sidetone", "sidetone"),
        "multipoint": ("multipoint", "Multipoint", "multipoint"),
        "auto_pause": ("autoPause", "Auto-pause", "auto_pause"),
        "auto_answer": ("autoAnswer", "Auto-answer", "auto_answer"),
    }
    for feature, (key, label, method) in features.items():
        if device.can_write(feature):
            read(key, label, getattr(device, method))

    if device.can_write("voice_prompts"):
        read("prompts", "Voice prompts", lambda: device.prompts()[0])
    if device.has_feature("current_mode"):
        if fields is None:
            modes = {entry["idx"]: name for name, entry in device.preset_modes.items()}
            if device.has_feature("get_all_modes"):
                read("profiles", "Custom modes", lambda: [
                    {"id": p.mode_idx, "name": p.name, "icon": "custom"}
                    for p in device.profiles()
                    if p.editable and p.configured and p.mode_idx not in modes
                    and p.name.strip().lower() not in ("", "none")  # A deleted slot.
                ])
            snapshot["profiles"] = [
                {"id": idx, "name": name.capitalize(), "icon": name}
                for idx, name in sorted(modes.items())
            ] + (snapshot.get("profiles") or [])
        read("mode", "Active mode", device.mode_idx if confirmed_mode is None else lambda: confirmed_mode)
    if device.can_write("audio_settings"):
        def read_audio():
            settings = device.audio_settings()
            return settings._asdict() if settings is not None else None
        read("audio", "Audio settings", read_audio)
    if device.can_write("eq"):
        def read_eq():
            bands = sorted(device.eq(), key=lambda band: band.band_id)
            if [band.band_id for band in bands] != [0, 1, 2]:
                return None
            return [
                {"id": b.band_id, "name": b.name, "minimum": b.min_val,
                 "maximum": b.max_val, "value": b.current}
                for b in bands
            ]
        read("eq", "Equalizer", read_eq)
    if fields is None:
        # Optional: without it the app uses the standard macOS volume steps.
        try:
            snapshot["volumeSteps"] = device.volume()[1] or None
        except pybmap.BmapConnectionError:
            raise
        except pybmap.BmapError:
            snapshot["volumeSteps"] = None
    return snapshot


def update_device(device, control, value):
    controls = {
        "mode": ("current_mode", "set_mode"),
        "anr": ("anr", "set_anr"),
        "noise": ("audio_settings", "set_cnc"),
        "anc": ("audio_settings", "set_anc"),
        "wind": ("audio_settings", "set_wind"),
        "spatial": ("audio_settings", "set_spatial"),
        "eq": ("eq", "set_eq"),
        "sidetone": ("sidetone", "set_sidetone"),
        "multipoint": ("multipoint", "set_multipoint"),
        "autoPause": ("auto_pause", "set_auto_pause"),
        "autoAnswer": ("auto_answer", "set_auto_answer"),
        "prompts": ("voice_prompts", "set_prompts"),
    }
    if control not in controls:
        raise ValueError("Unknown headphone control")
    feature, method = controls[control]
    if not device.can_write(feature):
        raise ValueError("This control is unavailable on the connected headphones")
    if control == "eq":
        if len(value) != 3 or any(type(v) is not int or not -10 <= v <= 10 for v in value):
            raise ValueError("Expected three EQ values from −10 to +10")
        device.set_eq(*value)
    else:
        getattr(device, method)(value)
    if control == "mode":
        # Some models acknowledge the switch before they make it.
        deadline = time.monotonic() + 1
        while True:
            mode = device.mode_idx()
            if mode == value or time.monotonic() >= deadline:
                return mode
            time.sleep(0.1)


def apply_and_read(device, control, value, previous):
    warning = confirmed_mode = None
    try:
        confirmed_mode = update_device(device, control, value)
    except pybmap.BmapConnectionError:
        raise
    except (pybmap.BmapError, ValueError) as error:
        warning = str(error)
    fields = {control}
    if control == "mode":
        fields.update(("audio", "eq"))
    elif control in {"noise", "anc", "wind", "spatial"}:
        fields = {"audio"}
    snapshot = read_device(device, fields=fields if previous else None,
                           previous=previous, confirmed_mode=confirmed_mode)
    if control == "mode" and warning is None and snapshot.get("mode") != value:
        warning = "The headphones did not confirm the requested mode."
    if control == "eq" and warning is None:
        if [band["value"] for band in snapshot.get("eq") or []] != value:
            warning = "Couldn’t confirm every EQ value on the headphones."
    if warning is None and any(key in snapshot and snapshot[key] is None for key in fields):
        warning = "Couldn’t read the updated setting. Use Refresh to retry."
    return snapshot, warning


class Session:
    """Keeps the connection and last known state between requests."""

    def __init__(self):
        self.address = self.model = self.device = self.snapshot = None

    def release(self):
        if self.device:
            self.device.close()
            self.device = None

    def open(self, among=None):
        address, model = pybmap.find_bmap_device(among)
        if not address:
            raise pybmap.BmapNotFoundError("No supported Bose headphones are paired with this Mac.")
        get_device(model)  # Validate the model before opening an RFCOMM channel.
        if address != self.address:
            self.address, self.model, self.snapshot = address, model, None
        self.device = pybmap.connect(mac=address, device_type=model)

    def power_off(self, request):
        # A new connection, so a failure below can't mean the old one had closed.
        self.release()
        self.open(request.get("among"))
        if not self.device.can_write("power"):
            raise ValueError("These headphones can’t be turned off from the Mac.")
        try:
            self.device.power_off()
        except (pybmap.BmapConnectionError, pybmap.BmapTimeoutError):
            pass  # They can switch off before they answer.
        self.release()
        return {"powerSent": True}

    def handle(self, request):
        if request.get("control") == "power":
            return self.power_off(request)
        among = request.get("among")
        if self.device and among is not None and (self.address or "").lower() not in among:
            self.release()
        reused = self.device is not None
        try:
            if not reused:
                self.open(request.get("among"))
            return self.run(request)
        except pybmap.BmapConnectionError:
            self.release()
            if not reused:
                raise
            # The channel closed while idle. Every request is safe to repeat.
            self.open(request.get("among"))
            return self.run(request)

    def run(self, request):
        warning = None
        if control := request.get("control"):
            self.snapshot, warning = apply_and_read(
                self.device, control, request["value"], self.snapshot)
        else:
            quick = request.get("quick") and self.snapshot
            self.snapshot = read_device(
                self.device, fields=QUICK_FIELDS if quick else None,
                previous=self.snapshot if quick else None)
        return {"snapshot": self.snapshot, "address": self.address, "warning": warning}


def answer(session, line):
    try:
        return session.handle(json.loads(line))
    except pybmap.BmapNotFoundError as error:
        return {"error": str(error), "notFound": True}
    except Exception as error:
        session.release()
        reply = {"error": str(error) or type(error).__name__}
        # Headphones that are off or out of range will not answer a new helper either.
        if isinstance(error, pybmap.BmapConnectionError) and not isinstance(error, BmapUnreachableError):
            reply["retry"] = True
        return reply


def main():
    if sys.argv[1:] == ["--check"]:
        print(json.dumps({"ready": True}))
        return
    session = Session()
    # Unbuffered, so select() sees every request that has not been read.
    with open(0, "rb", buffering=0) as requests:
        while True:
            if session.device and not select.select([requests], [], [], IDLE_SECONDS)[0]:
                session.release()
            line = requests.readline()
            if not line:
                break
            print(json.dumps(answer(session, line)), flush=True)
    session.release()


if __name__ == "__main__":
    main()
