import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

import mooncub as nv
from PySide6.QtGui import QMouseEvent


class ViewerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = nv.QApplication.instance() or nv.QApplication([])

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        settings = nv.QSettings

        def isolated(domain, name):
            return settings(str(Path(folder.name) / f"{domain}.ini"), settings.IniFormat)

        self.enterContext(patch.object(nv, "QSettings", side_effect=isolated))
        self.viewer = self.new_viewer()

    def new_viewer(self):
        v = nv.Viewer()
        self.addCleanup(v.close)
        return v

    def test_delay_floor_and_reset_when_timing_or_video_is_lost(self):
        c = self.viewer.canvas
        with patch.object(nv.time, "monotonic", return_value=100.0):
            c.set_frame_time(99.51)
            self.assertEqual(c.delay_label(), ("Delay <0.5s", False))
            c.set_frame_time(None)
            self.assertEqual(c.delay_label(), ("Delay —", False))
            c.set_frame_time(99.5)
            self.assertEqual(c.delay_label(), ("Delay 0.5s", False))
            c.clear_frame()
            self.assertEqual(c.delay_label(), ("Delay —", False))
            c.set_frame_time(98.8)
            self.assertEqual(c.delay_label(), ("Delay 1.2s", False))

    def test_delay_averages_new_frames_once_per_second_and_ignores_repaints(self):
        c = self.viewer.canvas
        with patch.object(nv.time, "monotonic", return_value=100.0) as clock:
            c.set_frame_time(99.55)
            for now, age in ((100.25, 0.6), (100.5, 0.8), (100.75, 0.8)):
                clock.return_value = now
                # The decoder can deliver pixels before their timestamps.
                c.set_frame_time(None)
                c.set_frame_time(now - age)
                self.assertEqual(c.delay_label(), ("Delay <0.5s", False))
            clock.return_value = 100.99
            for _ in range(20):
                self.assertEqual(c.delay_label(), ("Delay <0.5s", False))
            clock.return_value = 101.0
            c.set_frame_time(100.0)
            self.assertEqual(c.delay_label(), ("Delay 0.8s", False))
            clock.return_value = 101.5
            c.set_frame_time(101.3)
            self.assertEqual(c.delay_label(), ("Delay 0.8s", False))
            clock.return_value = 102.0
            c.set_frame_time(101.7)
            self.assertEqual(c.delay_label(), ("Delay <0.5s", False))

    def test_delay_alert_and_recovery_bypass_averaging(self):
        c = self.viewer.canvas
        with patch.object(nv.time, "monotonic", return_value=100.0) as clock:
            c.set_frame_time(99.8)
            self.assertEqual(c.delay_label(), ("Delay <0.5s", False))
            clock.return_value = 100.2
            c.set_frame_time(98.0)
            self.assertEqual(c.delay_label(), ("Delay 2.2s", True))
            clock.return_value = 100.4
            c.set_frame_time(99.8)
            self.assertEqual(c.delay_label(), ("Delay 0.6s", False))

    def test_held_picture_ages_and_triggers_alert_between_refreshes(self):
        c = self.viewer.canvas
        with patch.object(nv.time, "monotonic", return_value=100.0) as clock:
            c.set_frame_time(99.5)
            clock.return_value = 100.25
            c.set_frame_time(99.75)
            original_time = c.frame_time
            clock.return_value = 101.05
            self.assertEqual(c.delay_label(), ("Delay 1.3s", False))
            clock.return_value = 101.75
            self.assertEqual(c.delay_label(), ("Delay 2.0s", True))
            self.assertEqual(c.frame_time, original_time)

    def test_context_menu_toggles_persist_and_match_view_menu(self):
        v = self.viewer
        items = []
        commands = []

        def inspect_menu():
            menu = self.app.activePopupWidget()
            try:
                for action in menu.actions():
                    commands.append(action)
                    if action.text() == "HUD":
                        items.extend(action.menu().actions())
            finally:
                menu.close()

        nv.QTimer.singleShot(0, inspect_menu)
        v.show_context_menu(nv.QPoint(100, 100))
        self.assertIn(v.act_full_video, commands)
        self.assertEqual(items, v.hud.actions())
        actions = {a.text(): a for a in items}
        self.assertEqual(set(actions), {"Time", "Delay", "Temperature", "Stream route"})
        self.assertTrue(all(a.isChecked() for a in items))
        actions["Time"].trigger()
        actions["Temperature"].trigger()
        self.assertFalse(v.canvas.show_frame_time)
        self.assertTrue(v.canvas.show_delay)
        self.assertFalse(v.show_temperature.isChecked())
        self.assertFalse(v.canvas.temperature_text)
        v.show_temperature.trigger()
        self.assertTrue(actions["Temperature"].isChecked())
        w = self.new_viewer()
        self.assertFalse(w.canvas.show_frame_time)
        self.assertTrue(w.canvas.show_delay)
        self.assertTrue(w.show_temperature.isChecked())
        self.assertTrue(w.canvas.show_route)
        w.show_route.trigger()
        self.assertFalse(self.new_viewer().canvas.show_route)
        w.show_delay.trigger()
        self.assertFalse(self.new_viewer().canvas.show_delay)

    def test_route_shares_top_left_with_other_readings(self):
        c = self.viewer.canvas
        c.set_frame(nv.QPixmap(640, 360))
        c.route = "Relay"
        c.temperature_text = "21 °C"
        badges = []
        draw_badge = c.draw_badge

        def capture_badge(painter, bounds, text, corner, **kwargs):
            badges.append((text, corner))
            draw_badge(painter, bounds, text, corner, **kwargs)

        self.enterContext(patch.object(c, "draw_badge", capture_badge))
        for size in ((160, 90), (640, 360)):
            c.resize(*size)
            for corner in ("Top left", "Top right", "Bottom left", "Bottom right"):
                c.temperature_corner = corner
                badges.clear()
                c.grab()
                labels = [text for text, position in badges if position == "Top left"]
                self.assertEqual(len(labels), 1)
                self.assertEqual(labels[0].splitlines()[0], "Relay")
                all_text = " ".join(text for text, _ in badges)
                self.assertIn(c.temperature_text, all_text)
                self.assertIn(c.frame_time, all_text)

    def test_hidden_readings_leave_video_and_warnings_intact(self):
        v = self.viewer
        c = v.canvas
        frame = nv.QPixmap(640, 360)
        frame.fill(nv.Qt.GlobalColor.white)
        c.set_frame(frame)
        original_time = c.frame_time
        v.show_temperature.setChecked(False)
        badges = []
        draw_badge = c.draw_badge

        def capture_badge(painter, bounds, text, corner, **kwargs):
            badges.append(text)
            draw_badge(painter, bounds, text, corner, **kwargs)

        self.enterContext(patch.object(c, "draw_badge", capture_badge))
        for size in ((160, 90), (640, 360), (210, 337)):
            c.resize(*size)
            for clock, delay in ((True, True), (True, False), (False, True), (False, False)):
                v.show_frame_time.setChecked(clock)
                v.show_delay.setChecked(delay)
                badges.clear()
                c.grab()
                labels = " ".join(badges)
                self.assertNotIn("Frame", labels)
                self.assertEqual(original_time in labels, clock)
                self.assertEqual("Delay" in labels, delay)
                if not clock and not delay:
                    self.assertFalse(badges)
        c.watchdog_offline = True
        c.grab()
        self.assertEqual(badges, ["Hang alert off"])
        self.assertEqual(c.frame_time, original_time)
        v.warn_stale()
        self.assertIsNone(c._frame)
        self.assertIn("frozen", c._warning)

    def test_resize_all_edges_and_corners_keeps_opposite_anchor(self):
        v = self.viewer
        v.pages.setCurrentIndex(1)
        v._apply_window_mode(True)
        v.show()
        self.app.processEvents()
        start = nv.QRect(100, 100, 480, 270)
        button = nv.Qt.MouseButton.LeftButton
        for x in (-1, 0, 1):
            for y in (-1, 0, 1):
                if not x and not y:
                    continue
                with self.subTest(x=x, y=y):
                    v.setGeometry(start)
                    pos = nv.QPoint((x + 1) * 479 // 2, (y + 1) * 269 // 2)
                    origin = v.canvas.mapToGlobal(pos)
                    dest = origin + nv.QPoint(64 * x, 47 * y)
                    events = ((nv.QEvent.Type.MouseButtonPress, origin, button, button),
                              (nv.QEvent.Type.MouseMove, dest, nv.Qt.MouseButton.NoButton, button),
                              (nv.QEvent.Type.MouseButtonRelease, dest, button, nv.Qt.MouseButton.NoButton))
                    for kind, point, changed, held in events:
                        event = QMouseEvent(kind, nv.QPointF(v.canvas.mapFromGlobal(point)),
                                            nv.QPointF(point), changed, held, nv.Qt.KeyboardModifier.NoModifier)
                        self.app.sendEvent(v.canvas, event)
                    self.assertEqual(v.geometry(), nv.QRect(100 + min(0, 64 * x), 100 + min(0, 47 * y),
                                                           480 + 64 * abs(x), 270 + 47 * abs(y)))
                    self.assertEqual(v.canvas.size(), v.size())

    def test_minimum_size_and_asymmetric_corner_drag(self):
        start = nv.QRect(150, 100, 640, 360)
        edges = nv.Qt.Edge.LeftEdge | nv.Qt.Edge.TopEdge
        for delta in (nv.QPoint(0, -55), nv.QPoint(-37, 10), nv.QPoint(999, 999)):
            rect = nv.resized_video_rect(start, edges, delta)
            self.assertEqual(rect.bottomRight(), start.bottomRight())
            self.assertEqual(rect.size(), nv.QSize(max(160, 640 - delta.x()), max(90, 360 - delta.y())))
        self.assertEqual(rect.size(), nv.QSize(160, 90))

    def test_saved_and_external_sizes_are_preserved(self):
        v = self.viewer
        v.settings.setValue("watch_rect", nv.QRect(40, 50, 640, 420))
        v.pages.setCurrentIndex(1)
        v._apply_window_mode(True)
        v.show()
        self.app.processEvents()
        self.assertEqual(v.geometry(), nv.QRect(40, 50, 640, 420))
        v.resize(170, 237)
        self.app.processEvents()
        self.assertEqual(v.size(), nv.QSize(170, 237))
        frame = nv.QPixmap(640, 360)
        frame.fill(nv.Qt.GlobalColor.white)
        v.canvas.set_frame(frame)
        v.canvas.pan_by_pixels(60, 0)
        v._save_watch_state()
        restored = self.new_viewer()
        restored.pages.setCurrentIndex(1)
        restored._apply_window_mode(True)
        restored.show()
        self.app.processEvents()
        restored.canvas.set_frame(frame)
        self.assertEqual(restored.geometry(), v.geometry())
        self.assertLess(v.canvas.center[0], 0.5)
        self.assertEqual(restored.canvas.center, v.canvas.center)
        v.pages.setCurrentIndex(0)
        v._apply_window_mode(False)
        v.resize(540, 410)
        self.app.processEvents()
        self.assertEqual(v.size(), nv.QSize(540, 410))

    def test_window_fills_without_stretching_and_cropped_edges_can_be_panned_into_view(self):
        c = nv.VideoCanvas()
        self.addCleanup(c.close)
        c.show_frame_time = c.show_delay = False
        frame = nv.QPixmap(640, 360)
        frame.fill(nv.Qt.GlobalColor.white)
        p = nv.QPainter(frame)
        red, blue, green, yellow, white = "#ff0000", "#0000ff", "#00ff00", "#ffff00", "#ffffff"
        p.fillRect(0, 0, 80, 360, nv.QColor(red))
        p.fillRect(560, 0, 80, 360, nv.QColor(blue))
        p.fillRect(0, 0, 640, 40, nv.QColor(green))
        p.fillRect(0, 320, 640, 40, nv.QColor(yellow))
        p.end()
        c.set_frame(frame)

        def edge_colors():
            image = c.grab().toImage()
            x, y = image.width() - 1, image.height() - 1
            return tuple(image.pixelColor(i, j).name() for i, j in
                         ((0, y // 2), (x, y // 2), (x // 2, 0), (x // 2, y)))

        for size, colors in (((160, 90), (red, blue, green, yellow)),
                             ((200, 200), (white, white, green, yellow)),
                             ((181, 359), (white, white, green, yellow)),
                             ((597, 119), (red, blue, white, white))):
            with self.subTest(size=size):
                c.resize(*size)
                c.reset_view()
                self.assertEqual(edge_colors(), colors)
                c.pan_by_pixels(5000, 5000)
                self.assertEqual(edge_colors()[::2], (red, green))
                c.pan_by_pixels(-5000, -5000)
                self.assertEqual(edge_colors()[1::2], (blue, yellow))

    def test_show_full_video_uses_actual_picture_shape_and_resets_zoom(self):
        v = self.viewer
        v.pages.setCurrentIndex(1)
        v._apply_window_mode(True)
        v.show()
        for width, height in ((640, 360), (640, 480)):
            v.resize(320, 320)
            frame = nv.QPixmap(width, height)
            frame.fill(nv.Qt.GlobalColor.white)
            v.canvas.set_frame(frame)
            v.canvas.set_view(3, 0.3, 0.7)
            v.act_full_video.trigger()
            self.assertEqual(v.size(), nv.QSize(width // 2, height // 2))
            self.assertEqual(v.canvas.zoom, 1)
            self.assertEqual(v.canvas.center, (0.5, 0.5))
            self.assertFalse(v.canvas.can_pan())

    def test_decoder_preserves_non_widescreen_picture_and_timing_without_padding(self):
        v = self.viewer
        # No periodic tick runs while waitForFinished blocks the Qt event loop.
        self.enterContext(patch.object(v, "viewer_paused", return_value=False))
        v.start_decoder(["-f", "lavfi", "-i", "color=red:size=384x288:rate=5:duration=1,setpts=PTS+60/TB"])
        self.assertTrue(v.decoder.waitForFinished(30000))
        self.assertEqual(v.decoder.exitCode(), 0)
        self.assertEqual(v.timing.index, 4)
        self.assertIsNotNone(v.canvas.frame_received)
        self.assertEqual(v.canvas.frame_size(), nv.QSize(1440, 1080))
        picture = v.canvas._frame.toImage()
        for x in (0, picture.width() - 1):
            self.assertGreater(picture.pixelColor(x, 540).red(), 240)

    def test_split_and_coalesced_frames_keep_latest_complete_picture(self):
        first = b"P6\n2 1\n255\n123456"
        second = b"P6\n1 1\n255\nabc"
        for end in range(len(first)):
            buffer = bytearray(first[:end])
            self.assertIsNone(nv.take_latest_frame(buffer))
            buffer.extend(first[end:] + second + first[:end])
            self.assertEqual(nv.take_latest_frame(buffer), (2, b"abc", 1, 1))
            self.assertEqual(buffer, first[:end])
        for invalid in (b"P6\n9999 1080\n255\n", b"invalid video data"):
            with self.assertRaises(ValueError):
                nv.take_latest_frame(bytearray(invalid))
