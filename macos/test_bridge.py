import unittest
from types import SimpleNamespace
from unittest import mock

from bridge import Session, answer, apply_and_read, read_device, update_device
from pybmap.errors import BmapConnectionError, BmapNotFoundError, BmapTimeoutError, BmapUnreachableError


class Headphones:
    device_info = {"name": "QuietComfort 35", "codename": "baywolf"}
    level = "high"

    def has_feature(self, name):
        return name in {"anr", "sidetone"}

    def can_write(self, name):
        return self.has_feature(name)

    def volume(self):
        raise BmapTimeoutError("No response from device")

    def battery(self):
        return 74

    def anr(self):
        return self.level

    def set_anr(self, value):
        self.level = value

    def sidetone(self):
        raise BmapTimeoutError("No response from device")


class BridgeTests(unittest.TestCase):
    def test_update_reads_only_changed_setting(self):
        device = Headphones()
        previous = read_device(device)
        device.battery = lambda: self.fail("read battery during ANR update")
        device.sidetone = lambda: self.fail("read sidetone during ANR update")
        snapshot, warning = apply_and_read(device, "anr", "low", previous)
        self.assertEqual(snapshot["anr"], "low")
        self.assertEqual(snapshot["battery"], 74)
        self.assertEqual(snapshot["unavailable"], ["Sidetone"])
        self.assertIsNone(warning)

    def test_eq_verification_reuses_single_readback(self):
        device = Headphones()
        device.has_feature = lambda name: name == "eq"
        device.set_eq = lambda *_: None
        reads = iter([[SimpleNamespace(band_id=i, name=str(i), min_val=-10,
                                       max_val=10, current=0) for i in range(3)]])
        device.eq = lambda: next(reads)
        snapshot, warning = apply_and_read(device, "eq", [1, 0, 0], {"battery": 74})
        self.assertEqual([band["value"] for band in snapshot["eq"]], [0, 0, 0])
        self.assertIn("confirm", warning)

    def test_qc35_reports_only_available_controls_and_read_failures(self):
        snapshot = read_device(Headphones())
        self.assertEqual(snapshot["battery"], 74)
        self.assertEqual(snapshot["anr"], "high")
        self.assertNotIn("eq", snapshot)
        self.assertIsNone(snapshot["sidetone"])
        self.assertEqual(snapshot["unavailable"], ["Sidetone"])

    def test_anr_is_read_back_after_update(self):
        device = Headphones()
        update_device(device, "anr", "low")
        self.assertEqual(read_device(device)["anr"], "low")

    def test_eq_uses_band_ids_and_preserves_hardware_limits(self):
        device = Headphones()
        device.has_feature = lambda name: name == "eq"
        device.eq = lambda: [
            SimpleNamespace(band_id=i, name=name, min_val=-6, max_val=8, current=i)
            for i, name in ((2, "Treble"), (0, "Bass"), (1, "Mid"))
        ]
        self.assertEqual(read_device(device)["eq"], [
            {"id": i, "name": name, "minimum": -6, "maximum": 8, "value": i}
            for i, name in enumerate(("Bass", "Mid", "Treble"))
        ])

    def test_unsupported_control_is_rejected_before_write(self):
        with self.assertRaisesRegex(ValueError, "unavailable"):
            update_device(Headphones(), "eq", [0, 0, 0])

    def test_dropped_connection_is_reopened_once(self):
        stale, fresh = Headphones(), Headphones()
        stale.close = mock.Mock()
        stale.battery = mock.Mock(side_effect=BmapConnectionError("closed"))
        session = Session()
        session.device = stale
        with mock.patch("bridge.pybmap.find_bmap_device", return_value=("mac", "qc35")), \
                mock.patch("bridge.pybmap.connect", return_value=fresh) as connect:
            self.assertEqual(session.handle({})["snapshot"]["battery"], 74)
        stale.close.assert_called_once()
        connect.assert_called_once()

    def test_reused_channel_respects_new_device_filter(self):
        session = Session()
        session.address = "aa-bb-cc-dd-ee-ff"
        session.device = old = Headphones()
        old.close = mock.Mock()
        old.set_anr = mock.Mock()
        with mock.patch("bridge.pybmap.find_bmap_device", return_value=(None, None)):
            with self.assertRaises(BmapNotFoundError):
                session.handle({"among": ["11-22-33-44-55-66"], "control": "anr", "value": "low"})
        old.set_anr.assert_not_called()
        old.close.assert_called_once()

    def test_only_listed_devices_are_contacted(self):
        with mock.patch("bridge.pybmap.find_bmap_device", return_value=(None, None)) as find, \
                mock.patch("bridge.pybmap.connect") as connect:
            with self.assertRaises(BmapNotFoundError):
                Session().handle({"among": ["other-earbuds"]})
        find.assert_called_once_with(["other-earbuds"])
        connect.assert_not_called()

    def test_only_a_failed_channel_asks_for_a_new_helper(self):
        for error, retry in ((BmapConnectionError("channel"), True),
                             (BmapUnreachableError("off"), None),
                             (BmapNotFoundError("none"), None),
                             (BmapTimeoutError("silent"), None)):
            with self.subTest(type(error).__name__), \
                    mock.patch("bridge.pybmap.find_bmap_device", return_value=("mac", "qc35")), \
                    mock.patch("bridge.pybmap.connect", side_effect=error):
                self.assertEqual(answer(Session(), "{}").get("retry"), retry)

    def test_power_off_succeeds_when_the_headphones_drop_first(self):
        for error in (None, BmapConnectionError("closed"), BmapTimeoutError("silent")):
            device = Headphones()
            device.can_write = lambda name: name == "power"
            device.power_off = mock.Mock(side_effect=error)
            device.close = mock.Mock()
            with self.subTest(error=error), \
                    mock.patch("bridge.pybmap.find_bmap_device", return_value=("mac", "qc35")), \
                    mock.patch("bridge.pybmap.connect", return_value=device):
                reply = answer(Session(), '{"control": "power", "value": false}')
            self.assertEqual(reply, {"powerSent": True})
            device.power_off.assert_called_once()
            device.close.assert_called_once()

    def test_power_off_is_refused_where_unsupported(self):
        device = Headphones()
        device.power_off = lambda: self.fail("sent an unsupported command")
        device.close = mock.Mock()
        with mock.patch("bridge.pybmap.find_bmap_device", return_value=("mac", "qc35")), \
                mock.patch("bridge.pybmap.connect", return_value=device):
            self.assertIn("error", answer(Session(), '{"control": "power", "value": false}'))

    def test_volume_steps_are_optional(self):
        device = Headphones()
        snapshot = read_device(device)
        self.assertIsNone(snapshot["volumeSteps"])
        self.assertEqual(snapshot["unavailable"], ["Sidetone"])
        device.volume = lambda: (5, 31)
        self.assertEqual(read_device(device)["volumeSteps"], 31)

    def test_read_only_settings_get_no_control(self):
        device = Headphones()
        device.can_write = lambda name: name == "sidetone"
        self.assertNotIn("anr", read_device(device))
        with self.assertRaisesRegex(ValueError, "unavailable"):
            update_device(device, "anr", "low")

    def test_mode_switch_reuses_confirmed_mode(self):
        device = Headphones()
        device.has_feature = lambda name: name == "current_mode"
        device.set_mode = mock.Mock()
        device.mode_idx = mock.Mock(return_value=2)
        snapshot, warning = apply_and_read(device, "mode", 2, {"mode": 0})
        self.assertIsNone(warning)
        self.assertEqual(snapshot["mode"], 2)
        device.mode_idx.assert_called_once()

    def test_mode_switch_waits_for_a_late_change(self):
        device = Headphones()
        device.has_feature = lambda name: name == "current_mode"
        device.set_mode = lambda _: None
        modes = iter([0, 0, 2])
        device.mode_idx = lambda: next(modes)
        update_device(device, "mode", 2)
        self.assertIsNone(next(modes, None))

    def test_lost_connection_is_not_reported_as_missing_settings(self):
        device = Headphones()
        device.anr = mock.Mock(side_effect=BmapConnectionError("closed"))
        with self.assertRaises(BmapConnectionError):
            read_device(device)

    def test_quick_refresh_skips_rarely_changing_settings(self):
        session = Session()
        session.device = Headphones()
        session.handle({})
        session.device.sidetone = lambda: self.fail("read sidetone during quick refresh")
        session.device.level = "low"
        self.assertEqual(session.handle({"quick": True})["snapshot"]["anr"], "low")


if __name__ == "__main__":
    unittest.main()
