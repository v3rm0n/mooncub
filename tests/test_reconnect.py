"""Run after ./build.sh with PYTHONPATH=.build/client .build/venv/bin/python -m unittest discover -s tests."""
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

import mooncub as nv
from PySide6.QtTest import QSignalSpy, QTest

FRAME_SIZE = nv.WIDTH * nv.HEIGHT * 3
WRITE_FRAME = (f"printf 'P6\\n{nv.WIDTH} {nv.HEIGHT}\\n255\\n'\n"
               f"dd if=/dev/zero bs={FRAME_SIZE} count=1 2>/dev/null")


class ReconnectTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = nv.QApplication.instance() or nv.QApplication([])

    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        resources = Path(tmp.name)
        # Stand-ins keep the real QProcess lifecycle without accessing a camera.
        for name, command in (("bridge", "cat >/dev/null"),
                              ("viewer-watchdog", "exec /bin/cat"),
                              ("video-decoder", WRITE_FRAME)):
            path = resources / name
            path.write_text(f"#!/bin/sh\n{command}\nexec /bin/sleep 60\n")
            path.chmod(0o700)
        self.enterContext(patch.object(nv, "RESOURCES", resources))
        settings = nv.QSettings(str(resources / "test.ini"), nv.QSettings.IniFormat)
        self.enterContext(patch.object(nv, "QSettings", return_value=settings))
        self.enterContext(patch.object(nv, "Keyring"))
        self.viewer = v = nv.Viewer()
        self.addCleanup(v.close)
        v.act_audio.setChecked(False)
        v.show_temperature.setChecked(False)
        v.config = {"lan_streaming": True}
        v.cameras = [{"camera_id": "one"}, {"camera_id": "two"}]
        v.connect_camera()

    def assert_route(self, relay):
        bridge = self.viewer.bridge
        self.assertTrue(bridge.waitForStarted(2000))
        self.assertEqual(bridge.processEnvironment().value("MOONCUB_RELAY"), str(int(relay)))
        self.assertEqual(bridge.processEnvironment().value("MOONCUB_EPOCH_MS"),
                         str(self.viewer.timing.epoch_ms))

    def test_local_delay_follows_displayed_picture_across_skips_and_repeats(self):
        v = self.viewer
        timing = v.timing
        ticks = timing.LEAD_SECONDS * timing.RATE
        now = timing.origin + timing.LEAD_SECONDS + 4
        with patch.object(nv.time, "monotonic", return_value=now), patch.object(nv.time, "time", return_value=1000):
            # Simulate the newest of three coalesced frames. Its timestamp
            # crosses a read boundary and frame 1 has no timing metadata.
            timing.feed(f"decoder log\nNV 0 {ticks} 1/90000\nNV 2 ".encode())
            timing.feed(f"{ticks + 135000} 1/90000\n".encode())
            timing.index += 3
            pixels = bytes(FRAME_SIZE)
            v.receive_frame(pixels)
            self.assertEqual(v.canvas.delay_label(), ("Delay 2.5s", True))
            self.assertEqual(v.canvas.frame_time, nv.time.strftime("%H:%M:%S", nv.time.localtime(997.5)))
            timing.feed(f"NV 3 {ticks + 342000} 1/90000\n".encode())
            timing.index += 1
            v.receive_frame(pixels)
            self.assertEqual(v.canvas.delay_label(), ("Delay 2.5s", True))
            timing.index += 1
            v.receive_frame(pixels[:-1] + b"\x01")
            self.assertEqual(v.canvas.delay_label(), ("Delay —", False))
            v.canvas.set_frame_time(now - 0.02)
            self.assertEqual(v.canvas.delay_label(), ("Delay <0.5s", False))
        v.reconnect_if_watching()
        self.assertIsNone(v.canvas.frame_received)
        self.assertIsNot(v.timing, timing)
        self.assertEqual(v.timing.index, -1)

    def test_invalid_or_rebased_timing_never_claims_low_delay(self):
        timing = self.viewer.timing
        timing.displayed = 0
        timing.feed(b"unrelated log\nNV 0 0 1/90000\nNV 0 5400000 1/1000\n"
                    b"NV 0 9999999999 1/90000\nNV 0 -12 1/90000\n")
        self.assertIsNone(timing.received)
        # A decoder that silently started at zero also passes 60s eventually.
        with patch.object(nv.time, "monotonic", return_value=timing.origin + 130):
            timing.feed(b"NV 0 6300000 1/90000\n")
            self.assertIsNone(timing.received)

    def wait_for_decoder_frame(self):
        # These tests stop the periodic tick. A slow child process launch
        # must not simulate Mac sleep before the first frame arrives.
        v = self.viewer
        with patch.object(v, "viewer_paused", return_value=False):
            v.start_decoder([])
            deadline = nv.time.monotonic() + 15
            while v.last_frame is None and nv.time.monotonic() < deadline:
                QTest.qWait(20)
            self.assertIsNotNone(v.last_frame)
        v.last_tick_time = nv.time.time()

    def test_late_decoder_timing_does_not_refresh_freeze_timer(self):
        v = self.viewer
        v.timer.stop()
        # Release timing only after the viewer has processed the frame.
        (nv.RESOURCES / "video-decoder").write_text(
            f"#!/bin/sh\n{WRITE_FRAME}\n"
            "read go\necho 'NV 0 5400000 1/90000' >&2\nexec /bin/sleep 60\n")
        self.wait_for_decoder_frame()
        first = v.last_frame
        self.assertIsNone(v.canvas.frame_received)
        v.decoder.write(b"go\n")
        for _ in range(100):
            QTest.qWait(10)
            if v.canvas.frame_received is not None:
                break
        self.assertEqual(v.canvas.frame_received, v.timing.origin + 60)
        self.assertEqual(v.last_frame, first)
        self.assertTrue(v.stale_timer.isActive())

    def test_duplicates_cannot_change_timestamp_or_revive_stale_picture(self):
        v = self.viewer
        self.assert_route(False)
        pixels = bytes(FRAME_SIZE)
        with patch.object(nv.time, "strftime", return_value="23:59:59"):
            v.receive_frame(pixels)
        self.assertEqual(v.canvas.frame_time, "23:59:59")
        first = v.last_frame
        self.assertTrue(v.stale_timer.isActive())
        self.assertEqual(v.stale_timer.interval(), 2000)
        with patch.object(nv.time, "monotonic", return_value=first + 1.99):
            v.receive_frame(bytes(FRAME_SIZE))
            v.tick()
        self.assertEqual(v.last_frame, first)
        self.assertEqual(v.canvas.frame_time, "23:59:59")
        self.assertIsNotNone(v.canvas._frame)
        with patch.object(nv.time, "monotonic", return_value=first + 2):
            v.tick()
        self.assertIsNone(v.canvas._frame)
        self.assertIn("frozen", v.canvas._warning)
        self.assertIn("23:59:59", v.canvas._placeholder)
        self.assertFalse(v.retry_timer.isActive())
        v.receive_frame(pixels)
        v.update_temperature()
        self.assertIsNone(v.canvas._frame)
        self.assertEqual(v.last_frame, first)
        # A change in the final pixel must count, even outside the zoomed view.
        v.canvas.set_zoom(3)
        with patch.object(nv.time, "strftime", return_value="00:00:02"):
            v.receive_frame(pixels[:-1] + b"\x01")
        self.assertEqual(v.canvas.frame_time, "00:00:02")
        self.assertFalse(v.canvas._warning)
        self.assertFalse(v.canvas.accessibleDescription())
        self.assertIsNotNone(v.canvas._frame)
        self.assertTrue(v.stale_timer.isActive())

    def test_same_camera_retries_stay_covered_until_image_changes(self):
        v = self.viewer
        self.assert_route(False)
        pixels = bytes(FRAME_SIZE)
        v.receive_frame(pixels)
        v.last_frame -= 8
        v.receive_frame(pixels)
        v.tick()
        self.assertTrue(v.retry_timer.isActive())
        self.assertFalse(v.stale_timer.isActive())
        self.assertTrue(v.canvas._warning)
        v.retry_timer.stop()
        v.retry_timer.timeout.emit()
        self.assert_route(True)
        v.receive_frame(pixels)
        self.assertIsNone(v.canvas._frame)
        self.assertTrue(v.canvas._warning)
        self.assertEqual(v.retry_count, 1)
        v.reconnect_if_watching()
        v.receive_frame(pixels)
        self.assertIsNone(v.canvas._frame)
        v.select_camera(1)
        v.receive_frame(pixels)
        self.assertIsNotNone(v.canvas._frame)
        self.assertFalse(v.canvas._warning)
        v.sign_out()
        self.assertIsNone(v.last_pixels)
        self.assertFalse(v.canvas.frame_time)
        self.assertFalse(v.stale_timer.isActive())

    def test_stalled_decoder_hides_picture_even_without_periodic_tick(self):
        v = self.viewer
        v.timer.stop()
        self.wait_for_decoder_frame()
        self.assertIsNotNone(v.canvas._frame)
        self.assertTrue(QSignalSpy(v.stale_timer.timeout).wait(3000))
        self.assertIsNone(v.canvas._frame)
        self.assertIn("frozen", v.canvas._warning)
        self.assertFalse(v.retry_timer.isActive())

    def test_resume_discards_queued_video_before_reconnecting(self):
        v = self.viewer
        self.assert_route(False)
        v.timer.stop()
        pixels = bytes([123]) * FRAME_SIZE
        v.receive_frame(pixels)
        v.last_tick_time -= 3
        v.start_decoder([])
        self.assertTrue(v.decoder.waitForReadyRead(15000))
        self.assertFalse(v.buffer)
        self.assertEqual(v.last_pixels, pixels)
        v.tick()
        self.assertIsNone(v.canvas._frame)
        self.assertIn("paused", v.canvas._placeholder)
        self.assertTrue(v.retry_timer.isActive())

    def test_watchdog_only_receives_window_bounds_and_disarms(self):
        v = self.viewer
        v.timer.stop()
        v.pages.setCurrentIndex(1)
        v.show()
        self.app.processEvents()
        v.receive_frame(bytes(FRAME_SIZE))
        helper = v.watchdog
        self.assertTrue(helper.waitForStarted(2000))

        def read_line():
            if not helper.canReadLine():
                self.assertTrue(helper.waitForReadyRead(2000))
            return bytes(helper.readLine())

        pos = v.canvas.mapToGlobal(nv.QPoint())
        rect = f"{pos.x()} {pos.y()} {v.canvas.width()} {v.canvas.height()}\n".encode()
        self.assertEqual(read_line(), rect)
        v.hide()
        self.assertEqual(read_line(), b"\n")
        v.show()
        v.tick()
        self.assertEqual(read_line(), rect)
        v.warn_stale()
        self.assertEqual(read_line(), b"\n")
        helper.kill()
        helper.waitForFinished(2000)
        self.assertTrue(v.canvas.watchdog_offline)
        v.sign_out()
        self.assertEqual(helper.state(), nv.QProcess.ProcessState.NotRunning)

    def test_stalled_video_recovers(self):
        v = self.viewer
        self.assert_route(False)
        v.last_frame = nv.time.monotonic() - 9
        v.tick()
        self.assertIsNone(v.bridge)
        self.assertIsNone(v.canvas._frame)
        self.assertTrue(v.retry_timer.isActive())
        self.assertTrue(QSignalSpy(v.retry_timer.timeout).wait(2500))
        self.assert_route(True)
        v.timer.stop()
        self.wait_for_decoder_frame()
        self.assertIsNotNone(v.canvas._frame)
        self.assertEqual(v.retry_count, 0)
        v.decoder.kill()
        v.decoder.waitForFinished()
        v.tick()
        self.assertTrue(v.retry_timer.isActive())
        self.assertEqual(v.retry_timer.interval(), 1000)
        self.assertIsNone(v.canvas._frame)

    def test_failed_attempts_back_off_and_alternate(self):
        v = self.viewer
        for attempt, delay in enumerate((1, 2, 4, 8, 16, 30, 30)):
            self.assert_route(attempt % 2 == 1)
            self.assertTrue(v.stream_url.endswith("/sd" if attempt % 4 >= 2 else "/hd"))
            v.bridge.kill()
            v.bridge.waitForFinished()
            v.tick()
            self.assertEqual(v.retry_timer.interval(), delay * 1000)
            v.retry_timer.stop()
            v.retry_timer.timeout.emit()

    def send_bridge_output(self, output):
        v = self.viewer
        v.stop_stream()
        (nv.RESOURCES / "bridge").write_text(
            f"#!/bin/sh\ncat >/dev/null\necho '{output}' >&2\nexec /bin/sleep 60\n")
        v.start_stream()
        self.assertTrue(v.bridge.waitForReadyRead(2000))
        v.tick()

    def test_selected_route_survives_startup_and_resets_on_disconnect(self):
        v = self.viewer
        self.send_bridge_output("TURN allocation ready")
        self.assertEqual(v.canvas.route, "")
        self.send_bridge_output("TURN allocation ready\nMooncub route: Local")
        self.assertEqual(v.canvas.route, "Local")
        v.last_frame = nv.time.monotonic()
        with patch.object(v, "bridge") as bridge:
            bridge.canReadLine.side_effect = [True, True, False]
            bridge.readLine.side_effect = [b"Mooncub route: Relay\n", b"Mooncub route: unknown\n"]
            v.connection_progress()
        self.assertEqual(v.canvas.route, "Relay")
        v.stop_stream()
        self.assertEqual(v.canvas.route, "")

    def test_no_relay_skips_wait_and_tries_sd(self):
        v = self.viewer
        v.retry_count = 1
        self.send_bridge_output("Requesting TURN relay\nNo TURN allocation")
        self.assertIsNone(v.bridge)
        self.assertTrue(v.retry_timer.isActive())
        v.retry_timer.stop()
        v.retry_timer.timeout.emit()
        self.assert_route(False)
        self.assertTrue(v.stream_url.endswith("/sd"))
        self.assertIn("Cloud relay unavailable", v.canvas._placeholder)

    def test_camera_answer_timeout_does_not_expose_logs(self):
        v = self.viewer
        self.send_bridge_output("Answer from monitor: private details")
        self.assertIn("Connecting video", v.canvas._placeholder)
        self.assertNotIn("private details", v.canvas._placeholder)
        v.started -= nv.START_TIMEOUT
        v.tick()
        self.assertIn("Camera answered", v.canvas._placeholder)
        self.assertTrue(v.retry_timer.isActive())

    def test_expired_session_stops_retries(self):
        v = self.viewer
        self.send_bridge_output("error: USER_SESSION_INVALID")
        self.assertIn("sign in again", v.canvas._placeholder)
        self.assertIsNone(v.bridge)
        self.assertFalse(v.retry_timer.isActive())

    def test_user_actions_cancel_retries(self):
        v = self.viewer
        for action in (v.reconnect_if_watching, lambda: v.select_camera(1), v.sign_out):
            self.assert_route(False)
            v.started -= 56
            v.tick()
            self.assertTrue(v.retry_timer.isActive())
            action()
            self.assertFalse(v.retry_timer.isActive())
        self.assertIsNone(v.bridge)
        self.assertIsNone(v.config)
