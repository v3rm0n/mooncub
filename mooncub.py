import asyncio
import json
import math
import os
from pathlib import Path
import re
import socket
import sys
import tempfile
import time

from keyring.backends.macOS import Keyring
from PySide6.QtCore import (QEvent, QLocale, QPoint, QPointF, QProcess, QProcessEnvironment,
    QRect, QRectF, QSettings, QSize, QThread, QTimer, Qt, Signal)
from PySide6.QtGui import QActionGroup, QAction, QColor, QCursor, QIcon, QImage, QInputDevice, QKeySequence, QPainter, QPixmap
from PySide6.QtWidgets import (QApplication, QCheckBox, QComboBox, QFormLayout,
    QHBoxLayout, QLabel, QLineEdit, QMenu, QMenuBar, QPushButton, QStackedWidget, QVBoxLayout, QWidget)

from avent_account import read_temperature, request_code, verify
from region import COUNTRY_ROUTING

RESOURCES = Path(getattr(sys, "_MEIPASS", Path(__file__).parent / ".build"))
WIDTH, HEIGHT = 1920, 1080
PPM_HEADER = re.compile(rb"P6\n(\d{1,4}) (\d{1,4})\n255\n")
APP_NAME = "Mooncub"
# Keep the original Keychain service and QSettings identifiers across upgrades.
SERVICE = "Nursery View"
ACCOUNT = "Baby Monitor+ session"
MIN_ZOOM, MAX_ZOOM = 1.0, 8.0
RESIZE_MARGIN = 8
MIN_WATCH_SIZE = QSize(160, 90)
DEFAULT_WATCH_SIZE = QSize(540, 304)
DEFAULT_LOGIN_SIZE = (460, 320)
ZOOM_PRESETS = (1.0, 1.5, 2.0, 3.0, 4.0, 6.0, 8.0)
RETRY_DELAYS = (1, 2, 4, 8, 16, 30)
START_TIMEOUT = 35
STALE_SECONDS = 2
RECONNECT_SECONDS = 8
DELAY_FLOOR_SECONDS = 0.5
DELAY_REFRESH_SECONDS = 1.0


def resized_video_rect(start, edges, delta):
    """Move just the dragged edges, keeping the opposite edges in place."""
    rect = QRect(start)
    if edges & Qt.Edge.LeftEdge:
        rect.setLeft(min(start.left() + delta.x(), start.right() - MIN_WATCH_SIZE.width() + 1))
    elif edges & Qt.Edge.RightEdge:
        rect.setWidth(max(start.width() + delta.x(), MIN_WATCH_SIZE.width()))
    if edges & Qt.Edge.TopEdge:
        rect.setTop(min(start.top() + delta.y(), start.bottom() - MIN_WATCH_SIZE.height() + 1))
    elif edges & Qt.Edge.BottomEdge:
        rect.setHeight(max(start.height() + delta.y(), MIN_WATCH_SIZE.height()))
    return rect


def take_latest_frame(buffer):
    """Consume complete FFmpeg PPM frames, leaving any partial frame for the next read."""
    count = end = 0
    while end < len(buffer):
        header = PPM_HEADER.match(buffer, end)
        if not header:
            if len(buffer) - end < len(b"P6\n1920 1080\n255\n"):
                break
            raise ValueError("Invalid video header")
        w, h = map(int, header.groups())
        if not (0 < w <= WIDTH and 0 < h <= HEIGHT):
            raise ValueError("Invalid video dimensions")
        next_end = header.end() + w * h * 3
        if next_end > len(buffer):
            break
        start, end = header.end(), next_end
        width, height = w, h
        count += 1
    if count:
        pixels = bytes(memoryview(buffer)[start:end])
        del buffer[:end]
        return count, pixels, width, height


class VideoTiming:
    """Match the bridge's local frame times to FFmpeg's numbered RGB output."""

    # A nonzero lead lets us distinguish our timestamps from a decoder that
    # silently rebased the first frame to zero. Never report that as low delay.
    LEAD_SECONDS = 60
    RATE = 90000

    def __init__(self):
        self.epoch_ms = time.time_ns() // 1_000_000 - self.LEAD_SECONDS * 1000
        self.origin = time.monotonic() - self.LEAD_SECONDS
        self.index = -1
        self.displayed = None
        self._partial = b""
        self._times = {}
        self._aligned = False

    def feed(self, data):
        # stderr and raw video are separate pipes. A timestamp can arrive
        # before or after its frame. Ignore all other decoder messages.
        *lines, tail = (self._partial + data).split(b"\n")
        self._partial = tail[-128:]
        now = time.monotonic()
        for line in lines:
            match = re.fullmatch(rb"NV ([0-9]{1,14}) ([0-9]{1,17}) 1/90000", line)
            if not match:
                continue
            number, pts = map(int, match.groups())
            received = self.origin + pts / self.RATE
            if pts < self.LEAD_SECONDS * self.RATE or received > now + 0.01:
                continue
            if not self._aligned and now - received > START_TIMEOUT:
                continue
            self._aligned = True
            self._times[number] = received
            if len(self._times) > 64:
                self._times.pop(next(iter(self._times)))

    @property
    def received(self):
        return self._times.get(self.displayed)


class DelayReadout:
    """Smooth only the HUD. A redraw can age the picture but never adds a sample."""

    def __init__(self):
        self.value = None
        self.next_refresh = 0.0
        self.last_sample = 0.0
        self.total = 0.0
        self.count = 0

    def update(self, now, received, *, new_frame):
        age = max(0.0, now - received)
        if new_frame:
            self.last_sample = now
            self.total += age
            self.count += 1

        alert = age >= STALE_SECONDS
        alert_changed = self.value is None or alert != (self.value >= STALE_SECONDS)
        if alert_changed or now >= self.next_refresh:
            # Show threshold crossings immediately. If frames have stopped,
            # report the held picture's age instead of averaging older frames.
            held = now - self.last_sample >= DELAY_REFRESH_SECONDS / 2
            if alert_changed or alert or held or not self.count:
                self.value = age
            else:
                self.value = self.total / self.count
            self.next_refresh = now + DELAY_REFRESH_SECONDS
            self.total = 0.0
            self.count = 0
        return self.value, alert


class Work(QThread):
    done = Signal(object)
    failed = Signal(str)

    def __init__(self, func, args, parent):
        super().__init__(parent)
        self.func, self.args = func, args

    def run(self):
        try:
            self.done.emit(asyncio.run(self.func(*self.args)))
        except Exception as error:
            if isinstance(error, ValueError):
                self.failed.emit(str(error))
            elif hasattr(error, "code"):
                self.failed.emit(f"Account service returned {error.code}. Check your details and retry.")
            else:
                self.failed.emit("Could not reach the account service. Check the connection and retry.")
        finally:
            self.args = ()


class ViewerWatchdog(QProcess):
    """Keep the independent Mac warning armed while a picture is visible."""

    def __init__(self, canvas):
        super().__init__(canvas)
        self.canvas = canvas
        self.next_attempt = 0
        self.setProgram(str(RESOURCES / "viewer-watchdog"))
        self.setArguments([str(STALE_SECONDS)])
        self.stateChanged.connect(self.status_changed)

    def status_changed(self, state):
        if state != QProcess.ProcessState.Starting:
            self.canvas.watchdog_offline = state == QProcess.ProcessState.NotRunning
            self.canvas.update()

    def pulse(self):
        if not self.canvas.isVisible() or self.canvas.window().isMinimized():
            return self.disarm()
        if self.state() == QProcess.ProcessState.NotRunning:
            now = time.monotonic()
            if now < self.next_attempt:
                return
            self.next_attempt = now + 5
            self.start()
        pos = self.canvas.mapToGlobal(QPoint())
        self.write(f"{pos.x()} {pos.y()} {self.canvas.width()} {self.canvas.height()}\n".encode())

    def disarm(self):
        if self.state() != QProcess.ProcessState.NotRunning:
            self.write(b"\n")


class VideoCanvas(QWidget):
    """Frameless pure-video surface supporting zoom, pan, window move, and edge resize."""

    view_changed = Signal()
    context_menu_requested = Signal(QPoint)

    def __init__(self, parent=None):
        super().__init__(parent)
        self.setMouseTracking(True)
        self.setFocusPolicy(Qt.FocusPolicy.StrongFocus)
        self.setAttribute(Qt.WidgetAttribute.WA_OpaquePaintEvent, True)
        self._frame = None
        self.frame_time = ""
        self.frame_received = None
        self._delay = DelayReadout()
        self.show_frame_time = True
        self.show_delay = True
        self.show_route = True
        self.route = ""
        self.watchdog_offline = False
        self.temperature_text = ""
        self._placeholder = ""
        self._warning = ""
        self._zoom = 1.0
        self._cx = 0.5
        self._cy = 0.5
        self._mode = None
        self._resize_edges = Qt.Edge(0)
        self._drag_origin_global = QPointF()
        self._drag_last_pos = QPointF()
        self._drag_start_geo = QRect()

    @property
    def zoom(self):
        return self._zoom

    @property
    def center(self):
        return (self._cx, self._cy)

    def set_frame_time(self, received):
        self.frame_received = received
        if received is None:
            self.frame_time = time.strftime("%H:%M:%S")
        else:
            now = time.monotonic()
            self._delay.update(now, received, new_frame=True)
            wall_time = time.time() - (now - received)
            self.frame_time = time.strftime("%H:%M:%S", time.localtime(wall_time))

    def set_frame(self, pixmap, received=None):
        self._frame = pixmap
        self.set_frame_time(received)
        if self._placeholder:
            self.setAccessibleDescription("")
        self._placeholder = ""
        self._warning = ""
        self._clamp_pan()
        self.update()

    def clear_frame(self, placeholder="", *, warning=""):
        had_picture = self._frame is not None
        self._frame = None
        self.frame_time = ""
        self.frame_received = None
        self._delay = DelayReadout()
        self._placeholder = placeholder
        self._warning = warning
        self.setAccessibleDescription(f"{warning} {placeholder}".strip())
        if had_picture:
            # Cover stale pixels before disarming the helper or waiting for processes.
            self.repaint()
        else:
            self.update()

    def set_view(self, zoom, cx, cy):
        self._zoom = max(MIN_ZOOM, min(MAX_ZOOM, float(zoom)))
        if abs(self._zoom - 1.0) < 0.01:
            self._zoom = 1.0
        self._cx = float(cx)
        self._cy = float(cy)
        self._clamp_pan()
        self.update()

    def frame_size(self):
        return self._frame.size() if self._frame else QSize(WIDTH, HEIGHT)

    def _metrics(self):
        size = self.frame_size()
        fw, fh = size.width(), size.height()
        ww = max(1, self.width())
        wh = max(1, self.height())
        # At 100% fill the window and let the user pan to any cropped edges.
        base_scale = max(ww / fw, wh / fh)
        scale = base_scale * self._zoom
        return fw, fh, ww, wh, base_scale, scale, fw * scale, fh * scale

    def _clamp_pan(self):
        if self._frame is None:
            # Wait for the actual picture dimensions before clamping a saved view.
            return
        _, _, ww, wh, _, _, disp_w, disp_h = self._metrics()
        vis_w = ww / disp_w
        vis_h = wh / disp_h
        if vis_w >= 1.0:
            self._cx = 0.5
        else:
            half = vis_w / 2.0
            self._cx = max(half, min(1.0 - half, self._cx))
        if vis_h >= 1.0:
            self._cy = 0.5
        else:
            half = vis_h / 2.0
            self._cy = max(half, min(1.0 - half, self._cy))

    def can_pan(self):
        _, _, ww, wh, _, _, disp_w, disp_h = self._metrics()
        return (disp_w > ww + 0.5) or (disp_h > wh + 0.5)

    def set_zoom(self, new_zoom, anchor=None):
        fw, fh, ww, wh, base_scale, _, disp_w, disp_h = self._metrics()
        new_zoom = max(MIN_ZOOM, min(MAX_ZOOM, float(new_zoom)))
        if abs(new_zoom - 1.0) < 0.01:
            new_zoom = 1.0
        if anchor is None:
            mx, my = ww / 2.0, wh / 2.0
        else:
            mx, my = anchor.x(), anchor.y()
        vx = self._cx + (mx - ww / 2.0) / disp_w
        vy = self._cy + (my - wh / 2.0) / disp_h
        self._zoom = new_zoom
        new_scale = base_scale * self._zoom
        new_disp_w = fw * new_scale
        new_disp_h = fh * new_scale
        self._cx = vx - (mx - ww / 2.0) / new_disp_w
        self._cy = vy - (my - wh / 2.0) / new_disp_h
        self._clamp_pan()
        self._update_cursor(self.mapFromGlobal(QCursor.pos()))
        self.update()
        self.view_changed.emit()

    def zoom_by(self, factor, anchor=None):
        self.set_zoom(self._zoom * factor, anchor)

    def pan_by_pixels(self, dx, dy):
        if not self.can_pan():
            return
        _, _, _, _, _, _, disp_w, disp_h = self._metrics()
        self._cx -= dx / disp_w
        self._cy -= dy / disp_h
        self._clamp_pan()
        self.update()
        self.view_changed.emit()

    def reset_view(self):
        self._zoom = 1.0
        self._cx = 0.5
        self._cy = 0.5
        self._update_cursor(self.mapFromGlobal(QCursor.pos()))
        self.update()
        self.view_changed.emit()

    def _edges_at(self, pos):
        edges = Qt.Edge(0)
        x, y, w, h = pos.x(), pos.y(), self.width(), self.height()
        if x <= RESIZE_MARGIN:
            edges |= Qt.Edge.LeftEdge
        elif x >= w - RESIZE_MARGIN:
            edges |= Qt.Edge.RightEdge
        if y <= RESIZE_MARGIN:
            edges |= Qt.Edge.TopEdge
        elif y >= h - RESIZE_MARGIN:
            edges |= Qt.Edge.BottomEdge
        return edges

    def _update_cursor(self, pos):
        if self._mode in ("pan", "move"):
            self.setCursor(Qt.CursorShape.ClosedHandCursor)
            return
        edges = self._edges_at(pos)
        left = bool(edges & Qt.Edge.LeftEdge)
        right = bool(edges & Qt.Edge.RightEdge)
        top = bool(edges & Qt.Edge.TopEdge)
        bottom = bool(edges & Qt.Edge.BottomEdge)
        if (left and top) or (right and bottom):
            self.setCursor(Qt.CursorShape.SizeFDiagCursor)
        elif (right and top) or (left and bottom):
            self.setCursor(Qt.CursorShape.SizeBDiagCursor)
        elif left or right:
            self.setCursor(Qt.CursorShape.SizeHorCursor)
        elif top or bottom:
            self.setCursor(Qt.CursorShape.SizeVerCursor)
        else:
            self.setCursor(Qt.CursorShape.ArrowCursor)

    def paintEvent(self, event):
        painter = QPainter(self)
        if self._warning:
            self.draw_warning(painter)
            return
        if self._frame is not None:
            fw, fh, ww, wh, _, scale, _, _ = self._metrics()
            src = QRectF(0, 0, ww / scale, wh / scale)
            src.moveCenter(QPointF(self._cx * fw, self._cy * fh))
            painter.setRenderHint(QPainter.RenderHint.SmoothPixmapTransform, True)
            painter.drawPixmap(QRectF(self.rect()), self._frame, src)
            route = self.route if self.show_route else ""
            clock_corner = "Bottom left"
            if self.temperature_text:
                temperature = self.temperature_text
                if route and self.temperature_corner == "Top left":
                    temperature = f"{route}\n{temperature}"
                    route = ""
                self.draw_badge(painter, self.rect(), temperature, self.temperature_corner)
                if self.temperature_corner.startswith("Bottom"):
                    clock_corner = "Top left"
            if route and clock_corner != "Top left":
                self.draw_badge(painter, self.rect(), route, "Top left")
                route = ""
            self.draw_timing(painter, self.rect(), clock_corner, route)
            return
        painter.fillRect(self.rect(), QColor("#000000"))
        if self._placeholder:
            painter.setPen(QColor("#cccccc"))
            painter.drawText(
                self.rect().adjusted(16, 16, -16, -16),
                Qt.AlignmentFlag.AlignCenter | Qt.TextFlag.TextWordWrap,
                self._placeholder,
            )

    def draw_warning(self, painter):
        # Replace the entire picture, including overlays, even when zoomed in.
        painter.fillRect(self.rect(), QColor("#941c30"))
        painter.setPen(Qt.GlobalColor.white)
        font = painter.font()
        size = min(self.width() / 12, self.height() / 6, 40)
        font.setPixelSize(int(size))
        font.setBold(True)
        painter.setFont(font)
        heading = painter.fontMetrics().height()
        gap = max(3, int(size / 3))
        top = (self.height() - heading - gap - int(size * 2)) // 2
        center = Qt.AlignmentFlag.AlignCenter
        painter.drawText(QRect(0, top, self.width(), heading), center, self._warning)
        font.setPixelSize(max(11, int(size * 0.62)))
        font.setBold(False)
        painter.setFont(font)
        body = QRect(5, top + heading + gap, self.width() - 10, self.height() - top - heading - gap)
        painter.drawText(body, Qt.AlignmentFlag.AlignHCenter | Qt.TextFlag.TextWordWrap, self._placeholder)

    def delay_label(self):
        if self.frame_received is None:
            # Timing sometimes arrives just after the pixels. Only reset the
            # average if the picture still lacks a timestamp when drawn.
            self._delay = DelayReadout()
            return "Delay —", False
        delay, alert = self._delay.update(time.monotonic(), self.frame_received, new_frame=False)
        amount = f"<{DELAY_FLOOR_SECONDS:.1f}s" if delay < DELAY_FLOOR_SECONDS else f"{delay:.1f}s"
        return f"Delay {amount}", alert

    def draw_timing(self, painter, bounds, corner, route):
        clock = self.frame_time if self.show_frame_time else ""
        if route:
            clock = f"{route}\n{clock}".rstrip()
        delay, delayed = self.delay_label() if self.show_delay else ("", False)
        if self.watchdog_offline:
            clock = f"{clock}\nHang alert off".lstrip()
        # Stack readings in compact windows, keeping the temperature on its own row.
        if clock and delay and bounds.width() < 23 * self.badge_size(bounds):
            self.draw_badge(painter, bounds, f"{clock}\n{delay}", corner,
                            alert=delayed or self.watchdog_offline)
            return
        if clock:
            self.draw_badge(painter, bounds, clock, corner, alert=self.watchdog_offline)
        if delay:
            self.draw_badge(painter, bounds, delay, corner.replace("left", "right"), alert=delayed)

    @staticmethod
    def badge_size(bounds):
        return max(12, min(28, bounds.height() // 18, bounds.width() // 13))

    def draw_badge(self, painter, bounds, text, corner, *, alert=False):
        painter.setRenderHint(QPainter.RenderHint.Antialiasing)
        font = painter.font()
        font.setPixelSize(self.badge_size(bounds))
        font.setBold(True)
        painter.setFont(font)
        margin, padding = (4, 2) if bounds.height() < 112 else (8, 5)
        rect = painter.fontMetrics().boundingRect(QRect(), Qt.AlignmentFlag.AlignCenter, text)
        rect.adjust(-10, -padding, 10, padding)
        rect.moveLeft(bounds.x() + (margin if corner.endswith("left") else bounds.width() - rect.width() - margin))
        rect.moveTop(bounds.y() + (margin if corner.startswith("Top") else bounds.height() - rect.height() - margin))
        painter.setPen(Qt.PenStyle.NoPen)
        painter.setBrush(QColor("#941c30") if alert else QColor(0, 0, 0, 170))
        painter.drawRoundedRect(rect, 7, 7)
        painter.setPen(Qt.GlobalColor.white)
        painter.drawText(rect, Qt.AlignmentFlag.AlignCenter, text)

    def mousePressEvent(self, event):
        if event.button() != Qt.MouseButton.LeftButton:
            return super().mousePressEvent(event)
        pos = event.position()
        edges = self._edges_at(pos)
        mods = event.modifiers()
        # Cmd (ControlModifier on macOS) or Option (AltModifier) always moves the window.
        force_move = bool(mods & (Qt.KeyboardModifier.ControlModifier | Qt.KeyboardModifier.AltModifier))
        win = self.window()
        if edges and not force_move:
            self._mode = "resize"
            self._resize_edges = edges
            self._drag_origin_global = event.globalPosition()
            self._drag_start_geo = win.geometry()
        elif not force_move and self._zoom > 1.0 and self.can_pan():
            self._mode = "pan"
            self._drag_last_pos = pos
            self.setCursor(Qt.CursorShape.ClosedHandCursor)
        else:
            self._mode = "move"
            self._drag_origin_global = event.globalPosition()
            self._drag_start_geo = win.geometry()
            self.setCursor(Qt.CursorShape.ClosedHandCursor)
        event.accept()

    def mouseMoveEvent(self, event):
        if self._mode == "pan":
            delta = event.position() - self._drag_last_pos
            self._drag_last_pos = event.position()
            self.pan_by_pixels(delta.x(), delta.y())
            event.accept()
            return
        if self._mode == "move":
            delta = (event.globalPosition() - self._drag_origin_global).toPoint()
            self.window().move(self._drag_start_geo.topLeft() + delta)
            event.accept()
            return
        if self._mode == "resize":
            delta = (event.globalPosition() - self._drag_origin_global).toPoint()
            self.window().setGeometry(resized_video_rect(self._drag_start_geo, self._resize_edges, delta))
            event.accept()
            return
        self._update_cursor(event.position())
        super().mouseMoveEvent(event)

    def mouseReleaseEvent(self, event):
        if event.button() == Qt.MouseButton.LeftButton and self._mode is not None:
            moved_or_resized = self._mode in ("move", "resize")
            self._mode = None
            self._resize_edges = Qt.Edge(0)
            self._update_cursor(event.position())
            if moved_or_resized:
                self.view_changed.emit()
            event.accept()
            return
        super().mouseReleaseEvent(event)

    def mouseDoubleClickEvent(self, event):
        if event.button() == Qt.MouseButton.LeftButton:
            if self._zoom > 1.0:
                self.reset_view()
            else:
                self.set_zoom(2.0, event.position())
            event.accept()
            return
        super().mouseDoubleClickEvent(event)

    def wheelEvent(self, event):
        mods = event.modifiers()
        zoom_mod = bool(mods & (Qt.KeyboardModifier.ControlModifier | Qt.KeyboardModifier.AltModifier | Qt.KeyboardModifier.MetaModifier))
        is_touchpad = (
            event.device().type() == QInputDevice.DeviceType.TouchPad
            or event.phase() != Qt.ScrollPhase.NoScrollPhase
        )
        if zoom_mod or not is_touchpad:
            dy = event.angleDelta().y()
            if dy == 0:
                dy = event.pixelDelta().y() * 2
            if dy != 0:
                self.zoom_by(1.0015 ** dy, event.position())
            event.accept()
            return
        if self.can_pan():
            pd = event.pixelDelta()
            if not pd.isNull():
                self.pan_by_pixels(pd.x(), pd.y())
            else:
                ad = event.angleDelta()
                self.pan_by_pixels(ad.x() * 0.5, ad.y() * 0.5)
        event.accept()

    def event(self, ev):
        if ev.type() == QEvent.Type.NativeGesture:
            if ev.gestureType() == Qt.NativeGestureType.ZoomNativeGesture:
                self.zoom_by(math.exp(ev.value()), ev.position())
                ev.accept()
                return True
        return super().event(ev)

    def keyPressEvent(self, event):
        key = event.key()
        if key in (Qt.Key.Key_Plus, Qt.Key.Key_Equal):
            self.zoom_by(1.25)
        elif key in (Qt.Key.Key_Minus, Qt.Key.Key_Underscore):
            self.zoom_by(1.0 / 1.25)
        elif key == Qt.Key.Key_0:
            self.reset_view()
        elif key == Qt.Key.Key_Left:
            self.pan_by_pixels(40, 0)
        elif key == Qt.Key.Key_Right:
            self.pan_by_pixels(-40, 0)
        elif key == Qt.Key.Key_Up:
            self.pan_by_pixels(0, 40)
        elif key == Qt.Key.Key_Down:
            self.pan_by_pixels(0, -40)
        else:
            return super().keyPressEvent(event)
        event.accept()

    def contextMenuEvent(self, event):
        self.context_menu_requested.emit(event.globalPos())
        event.accept()

    def resizeEvent(self, event):
        super().resizeEvent(event)
        self._clamp_pan()
        self.update()


class Viewer(QWidget):
    def __init__(self):
        super().__init__()
        self.setWindowTitle(APP_NAME)
        self.always_on_top = True
        self.frameless_mode = False
        self.settings = QSettings("ee.local", SERVICE)
        self.always_on_top = self.settings.value("always_on_top", True, type=bool)
        self.setWindowFlags(self._flags_for(frameless=False))
        self.resize(*DEFAULT_LOGIN_SIZE)
        self.work = self.config = self.challenge = None
        self.bridge = self.decoder = self.private_dir = None
        self.audio = QProcess(self)
        self.audio.setStandardErrorFile(os.devnull)
        self.audio.setStandardOutputFile(os.devnull)
        self.next_audio_attempt = 0
        self.last_frame = None
        self.last_pixels = None
        self.timing = VideoTiming()
        self.cameras = []
        self.current_camera_index = 0
        self.buffer = bytearray()

        self.status = QLabel()
        self.status.setWordWrap(True)
        self.status.setAccessibleName("Connection status")
        self.root_layout = QVBoxLayout(self)
        self.pages = QStackedWidget()
        self.root_layout.addWidget(self.pages, 1)
        self.root_layout.addWidget(self.status)

        login = QWidget()
        form = QFormLayout(login)
        title = QLabel("<h2>Connect your monitor</h2>")
        header = QHBoxLayout()
        logo = QLabel()
        logo.setPixmap(QApplication.windowIcon().pixmap(48, 48))
        header.addWidget(logo)
        header.addWidget(title, 1)
        form.addRow(header)
        form.addRow(QLabel("Sign in with the account you use in Philips Avent Baby Monitor+."))
        self.email, self.password, self.code = QLineEdit(), QLineEdit(), QLineEdit()
        self.password.setEchoMode(QLineEdit.EchoMode.Password)
        self.country = QComboBox()
        for iso in sorted(COUNTRY_ROUTING):
            territory = QLocale.codeToTerritory(iso)
            self.country.addItem(f"{QLocale.territoryToString(territory)} ({iso})", iso)
        self.country.setCurrentIndex(max(0, self.country.findData("EE")))
        form.addRow("Email", self.email)
        form.addRow("Password", self.password)
        form.addRow("Account country", self.country)
        self.code.setMaxLength(6)
        form.addRow("Email code", self.code)
        self.code_label = form.labelForField(self.code)
        self.remember = QCheckBox("Keep me signed in using Mac Keychain")
        form.addRow(self.remember)
        self.submit = QPushButton("Send email code")
        self.submit.clicked.connect(self.sign_in)
        self.code.returnPressed.connect(self.sign_in)
        self.password.returnPressed.connect(self.sign_in)
        self.reset = QPushButton("Start over")
        self.reset.clicked.connect(self.reset_login)
        row = QHBoxLayout()
        row.addWidget(self.submit)
        row.addWidget(self.reset)
        form.addRow(row)
        self.pages.addWidget(login)

        self.canvas = VideoCanvas()
        self.watchdog = ViewerWatchdog(self.canvas)
        self.canvas.setMinimumSize(MIN_WATCH_SIZE)
        self.canvas.context_menu_requested.connect(self.show_context_menu)
        self.canvas.view_changed.connect(self._schedule_save_state)
        self.pages.addWidget(self.canvas)

        self._save_timer = QTimer(self)
        self._save_timer.setSingleShot(True)
        self._save_timer.setInterval(300)
        self._save_timer.timeout.connect(self._save_watch_state)

        self.timer = QTimer(self)
        self.timer.setInterval(250)
        self.timer.timeout.connect(self.tick)
        self.stale_timer = QTimer(self)
        self.stale_timer.setSingleShot(True)
        self.stale_timer.setTimerType(Qt.TimerType.PreciseTimer)
        self.stale_timer.setInterval(STALE_SECONDS * 1000)
        self.stale_timer.timeout.connect(self.warn_stale)
        self.retry_count = 0
        self.retry_timer = QTimer(self)
        self.retry_timer.setSingleShot(True)
        self.retry_timer.timeout.connect(self.start_stream)

        self.temp_settings = QSettings("ee.local.nursery-view", SERVICE)
        self.temperature = self.temperature_job = None
        self.next_temperature = 0
        self._setup_menubar()
        self.update_temperature()
        self.reset_login()

    def update_temperature(self):
        text = ""
        if self.show_temperature.isChecked():
            unit = self.units.checkedAction().text()
            value = self.temperature
            if value is not None and unit == "°F":
                value = value * 1.8 + 32
            text = f"{value:.1f} {unit}" if value is not None else f"— {unit}"
        self.canvas.temperature_text = text
        self.canvas.temperature_corner = self.corner.checkedAction().text()
        self.canvas.update()

    def choice_menu(self, menu, name, choices):
        submenu = menu.addMenu(name)
        group = QActionGroup(submenu)
        selected = self.temp_settings.value(name, choices[0])
        if selected not in choices:
            selected = choices[0]
        for choice in choices:
            action = submenu.addAction(choice)
            action.setCheckable(True)
            group.addAction(action)
            action.setChecked(choice == selected)

        def changed(action):
            self.temp_settings.setValue(name, action.text())
            self.update_temperature()

        group.triggered.connect(changed)
        return group

    def toggle_temperature(self, enabled):
        self.temp_settings.setValue("visible", enabled)
        self.temperature = None
        self.next_temperature = 0
        self.update_temperature()

    def update_timing_visibility(self):
        # Hiding a reading must not change frame times or disable the watchdog.
        self.canvas.show_frame_time = self.show_frame_time.isChecked()
        self.canvas.show_route = self.show_route.isChecked()
        self.canvas.show_delay = self.show_delay.isChecked()
        self.canvas.update()

    def poll_temperature(self, now):
        if (not self.show_temperature.isChecked() or self.temperature_job
                or now < self.next_temperature):
            return
        self.next_temperature = now + 30
        job = Work(read_temperature, (self.config, self.cameras[self.current_camera_index]["camera_id"]), self)
        self.temperature_job = job
        job.done.connect(self.temperature_result)
        job.failed.connect(self.temperature_failed)
        job.finished.connect(job.deleteLater)
        job.start()

    def temperature_failed(self, _message):
        self.temperature_result(None)

    def temperature_result(self, value):
        if self.sender() is self.temperature_job:
            self.temperature_job = None
            self.temperature = value
            self.update_temperature()

    def _flags_for(self, frameless):
        flags = Qt.WindowType.Window
        if self.always_on_top:
            flags |= Qt.WindowType.WindowStaysOnTopHint
        if frameless:
            flags |= Qt.WindowType.FramelessWindowHint
        return flags

    def _setup_menubar(self):
        # Parentless QMenuBar populates the native macOS menu bar without adding window chrome.
        self.menubar = QMenuBar(None)
        view_menu = self.menubar.addMenu("View")

        self.act_audio = QAction("Camera Audio", self)
        self.act_audio.setCheckable(True)
        self.act_audio.setChecked(self.settings.value("camera_audio", True, type=bool))
        self.act_audio.toggled.connect(self.toggle_audio)
        view_menu.addAction(self.act_audio)

        self.hud = view_menu.addMenu("HUD")
        self.show_frame_time = self.hud.addAction("Time")
        self.show_delay = self.hud.addAction("Delay")
        self.show_route = self.hud.addAction("Stream route")
        for action, key in ((self.show_frame_time, "show_frame_time"), (self.show_delay, "show_delay"),
                            (self.show_route, "show_route")):
            action.setCheckable(True)
            action.setChecked(self.settings.value(key, True, type=bool))
            action.toggled.connect(lambda checked, key=key: self.settings.setValue(key, checked))
            action.toggled.connect(self.update_timing_visibility)
        self.update_timing_visibility()

        menu = view_menu.addMenu("Temperature")
        self.show_temperature = menu.addAction("Show on video")
        self.show_temperature.setCheckable(True)
        self.show_temperature.setChecked(self.temp_settings.value("visible", True, type=bool))
        self.show_temperature.toggled.connect(self.toggle_temperature)
        hud_temperature = self.hud.addAction("Temperature")
        hud_temperature.setCheckable(True)
        hud_temperature.setChecked(self.show_temperature.isChecked())
        hud_temperature.toggled.connect(self.show_temperature.setChecked)
        self.show_temperature.toggled.connect(hud_temperature.setChecked)
        self.units = self.choice_menu(menu, "Units", ["°C", "°F"])
        self.corner = self.choice_menu(menu, "Position", [
            "Top right", "Top left", "Bottom right", "Bottom left"])

        act_zoom_in = QAction("Zoom In", self)
        act_zoom_in.setShortcuts([QKeySequence.StandardKey.ZoomIn, QKeySequence("Ctrl+=")])
        act_zoom_in.triggered.connect(lambda: self.canvas.zoom_by(1.25))
        view_menu.addAction(act_zoom_in)

        act_zoom_out = QAction("Zoom Out", self)
        act_zoom_out.setShortcut(QKeySequence.StandardKey.ZoomOut)
        act_zoom_out.triggered.connect(lambda: self.canvas.zoom_by(1.0 / 1.25))
        view_menu.addAction(act_zoom_out)

        act_reset_zoom = QAction("Reset Zoom", self)
        act_reset_zoom.setShortcut(QKeySequence("Ctrl+0"))
        act_reset_zoom.triggered.connect(self.canvas.reset_view)
        view_menu.addAction(act_reset_zoom)

        self.act_full_video = view_menu.addAction("Show Full Video", self.show_full_video)

        view_menu.addSeparator()
        self.act_on_top = QAction("Always on Top", self)
        self.act_on_top.setCheckable(True)
        self.act_on_top.setChecked(self.always_on_top)
        self.act_on_top.toggled.connect(self.set_always_on_top)
        view_menu.addAction(self.act_on_top)

        cam_menu = self.menubar.addMenu("Camera")
        act_reconnect = QAction("Reconnect", self)
        act_reconnect.setShortcut(QKeySequence("Ctrl+R"))
        act_reconnect.triggered.connect(self.reconnect_if_watching)
        cam_menu.addAction(act_reconnect)

        act_sign_out = QAction("Sign Out…", self)
        act_sign_out.triggered.connect(self.sign_out_if_watching)
        cam_menu.addAction(act_sign_out)

    def _apply_window_mode(self, frameless):
        was_visible = self.isVisible()
        self.frameless_mode = frameless
        if frameless:
            self.root_layout.setContentsMargins(0, 0, 0, 0)
            self.root_layout.setSpacing(0)
            self.status.hide()
            self.setMinimumSize(MIN_WATCH_SIZE)
        else:
            self.root_layout.setContentsMargins(12, 12, 12, 12)
            self.root_layout.setSpacing(6)
            self.status.show()
            self.setMinimumSize(360, 260)
        self.setWindowFlags(self._flags_for(frameless))
        if frameless:
            self._restore_watch_state()
        else:
            self.resize(*DEFAULT_LOGIN_SIZE)
        if was_visible:
            self.show()
            self.raise_()
            self.activateWindow()
        if frameless:
            self.canvas.setFocus()

    def _restore_watch_state(self):
        saved_zoom = self.settings.value("watch_zoom", 1.0, type=float)
        saved_cx = self.settings.value("watch_cx", 0.5, type=float)
        saved_cy = self.settings.value("watch_cy", 0.5, type=float)
        self.canvas.set_view(saved_zoom, saved_cx, saved_cy)
        rect = self.settings.value("watch_rect", type=QRect)
        if isinstance(rect, QRect) and rect.isValid():
            rect.setSize(rect.size().expandedTo(MIN_WATCH_SIZE))
            on_screen = any(screen.availableGeometry().intersects(rect) for screen in QApplication.screens())
            if on_screen:
                self.setGeometry(rect)
                return
        self.resize(DEFAULT_WATCH_SIZE)

    def _schedule_save_state(self):
        if self.frameless_mode:
            self._save_timer.start()

    def _save_watch_state(self):
        if not self.frameless_mode:
            return
        self.settings.setValue("watch_rect", self.geometry())
        self.settings.setValue("watch_zoom", self.canvas.zoom)
        cx, cy = self.canvas.center
        self.settings.setValue("watch_cx", cx)
        self.settings.setValue("watch_cy", cy)
        self.settings.setValue("always_on_top", self.always_on_top)

    def set_always_on_top(self, enabled):
        enabled = bool(enabled)
        if enabled == self.always_on_top:
            return
        self.always_on_top = enabled
        self.act_on_top.setChecked(enabled)
        geo = self.geometry()
        was_visible = self.isVisible()
        self.setWindowFlags(self._flags_for(self.frameless_mode))
        self.setGeometry(geo)
        if was_visible:
            self.show()
            self.raise_()
            self.activateWindow()
        self.settings.setValue("always_on_top", self.always_on_top)

    def show_full_video(self):
        if not self.frameless_mode:
            return
        size = self.canvas.frame_size()
        fit = min(self.width() / size.width(), self.height() / size.height())
        minimum = max(self.minimumWidth() / size.width(), self.minimumHeight() / size.height())
        self.resize(size * max(fit, minimum))
        self.canvas.reset_view()

    def show_context_menu(self, global_pos):
        menu = QMenu(self)
        zoom_pct = round(self.canvas.zoom * 100)
        header = menu.addAction(f"Zoom: {zoom_pct}%")
        header.setEnabled(False)

        menu.addAction("Zoom In (+)", lambda: self.canvas.zoom_by(1.25))
        menu.addAction("Zoom Out (-)", lambda: self.canvas.zoom_by(1.0 / 1.25))
        act_reset = menu.addAction("Reset Zoom (100%)", self.canvas.reset_view)
        act_reset.setEnabled(self.canvas.zoom > 1.0)

        zoom_sub = menu.addMenu("Set Zoom Level")
        for level in ZOOM_PRESETS:
            act = zoom_sub.addAction(f"{int(level * 100)}%")
            act.setCheckable(True)
            act.setChecked(abs(self.canvas.zoom - level) < 0.05)
            act.triggered.connect(lambda _checked=False, z=level: self.canvas.set_zoom(z))

        menu.addAction(self.act_full_video)
        menu.addSeparator()
        menu.addAction(self.act_audio)
        menu.addMenu("HUD").addActions(self.hud.actions())

        temperature = menu.addMenu("Temperature")
        temperature.addAction(self.show_temperature)
        temperature.addMenu("Units").addActions(self.units.actions())
        temperature.addMenu("Position").addActions(self.corner.actions())

        if len(self.cameras) > 1:
            menu.addSeparator()
            cam_sub = menu.addMenu("Camera")
            for idx, cam in enumerate(self.cameras):
                act = cam_sub.addAction(cam["camera_name"])
                act.setCheckable(True)
                act.setChecked(idx == self.current_camera_index)
                act.triggered.connect(lambda _checked=False, i=idx: self.select_camera(i))

        menu.addSeparator()
        menu.addAction("Reconnect", self.connect_camera)
        act_top = menu.addAction("Always on Top")
        act_top.setCheckable(True)
        act_top.setChecked(self.always_on_top)
        act_top.toggled.connect(self.set_always_on_top)
        menu.addSeparator()
        menu.addAction("Sign Out…", self.sign_out)
        menu.addAction(f"Quit {APP_NAME}", self.close)
        menu.exec(global_pos)
        menu.deleteLater()

    def reset_login(self):
        self.challenge = None
        self.code.clear()
        for field in (self.code, self.code_label, self.reset):
            field.hide()
        for field in (self.email, self.password, self.country):
            field.setEnabled(True)
        self.submit.setText("Send email code")
        self.status.clear()

    def restore(self):
        try:
            saved = Keyring().get_password(SERVICE, ACCOUNT)
            if saved:
                self.load_cameras(json.loads(saved))
        except Exception:
            self.status.setText("Saved session unavailable. You can sign in again.")

    def sign_in(self):
        if self.work or not self.email.text().strip() or not self.password.text():
            return
        args = (self.email.text().strip(), self.password.text())
        if self.challenge:
            if len(self.code.text()) != 6 or not self.code.text().isdigit():
                self.status.setText("Enter the six-digit code from your email.")
                return
            fn, args = verify, (*args, self.code.text(), self.challenge)
            self.status.setText("Verifying and finding cameras…")
        else:
            fn, args = request_code, (*args, self.country.currentData())
            self.status.setText("Requesting an email code…")
        self.pages.widget(0).setEnabled(False)
        job = Work(fn, args, self)
        self.work = job
        job.done.connect(self.account_result)
        job.failed.connect(self.status.setText)
        job.finished.connect(self.job_finished)
        job.start()

    def job_finished(self):
        self.pages.widget(0).setEnabled(True)
        self.work.deleteLater()
        self.work = None

    def account_result(self, result):
        if isinstance(result, tuple):
            self.challenge = result
            for field in (self.email, self.password, self.country):
                field.setEnabled(False)
            for field in (self.code, self.code_label, self.reset):
                field.show()
            self.submit.setText("Verify and open camera")
            self.status.setText("Check your email for the verification code.")
            QTimer.singleShot(0, self.code.setFocus)
        else:
            self.password.clear()
            self.code.clear()
            self.challenge = None
            self.load_cameras(result)
            if self.remember.isChecked():
                try:
                    Keyring().set_password(SERVICE, ACCOUNT, json.dumps(result))
                except Exception:
                    pass

    def load_cameras(self, config):
        self.config = config
        self.cameras = list(config["cameras"])
        self.current_camera_index = 0
        self.pages.setCurrentIndex(1)
        self._apply_window_mode(frameless=True)
        self.connect_camera()

    def select_camera(self, index):
        if 0 <= index < len(self.cameras) and index != self.current_camera_index:
            self.last_pixels = None
            self.current_camera_index = index
            self.connect_camera()

    def reconnect_if_watching(self):
        if self.config and self.cameras:
            self.connect_camera()

    def sign_out_if_watching(self):
        if self.config:
            self.sign_out()

    def sign_out(self):
        self._save_watch_state()
        self.stop_stream()
        try:
            vault = Keyring()
            if vault.get_password(SERVICE, ACCOUNT):
                vault.delete_password(SERVICE, ACCOUNT)
        except Exception:
            self.canvas.clear_frame("Could not remove saved session from Keychain.\nRight-click to retry Sign Out.")
            return
        self.config = None
        self.cameras = []
        self.current_camera_index = 0
        self.pages.setCurrentIndex(0)
        self._apply_window_mode(frameless=False)
        self.reset_login()

    def connect_camera(self, *_):
        self.stop_stream(reconnecting=True)
        self.retry_count = 0
        self.last_error = ""
        self.start_stream()

    def start_stream(self):
        # Alternate a cloud relay attempt with normal WebRTC negotiation.
        # Some networks block TURN, and a direct route may have recovered.
        relay = self.retry_count % 2 == 1
        self.quality = "sd" if self.retry_count % 4 >= 2 else "hd"
        self.stage = "Checking account"
        self.timeout_reason = "Account service did not respond."
        self.show_progress(0)
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            self.port = sock.getsockname()[1]
        camera = dict(self.cameras[self.current_camera_index], camera_name="monitor")
        self.stream_url = f"rtsp://127.0.0.1:{self.port}/monitor/{self.quality}"
        config = dict(self.config, cameras=[camera], bridge_port=self.port, lan_streaming=False)
        self.private_dir = tempfile.TemporaryDirectory(prefix="mooncub-")
        self.bridge = QProcess(self)
        env = QProcessEnvironment.systemEnvironment()
        self.timing = VideoTiming()
        env.insert("MOONCUB_EPOCH_MS", str(self.timing.epoch_ms))
        env.insert("MOONCUB_RELAY", "1" if relay else "0")
        self.bridge.setProcessEnvironment(env)
        self.bridge.setWorkingDirectory(self.private_dir.name)
        self.bridge.setProcessChannelMode(QProcess.ProcessChannelMode.MergedChannels)
        self.bridge.start(str(RESOURCES / "bridge"), ["addon", "--config", "/dev/stdin",
                          "--bind", "127.0.0.1", "--talkback-mode", "on_demand"])
        self.bridge.write(json.dumps(config).encode())
        self.bridge.closeWriteChannel()
        self.started = time.monotonic()
        self.last_tick_time = time.time()
        self.timer.start()

    def start_decoder(self, input_args):
        self.decoder = QProcess(self)
        self.decoder.readyReadStandardError.connect(self.decoder_timing)
        self.decoder.readyReadStandardOutput.connect(self.frames)
        self.decoder.start(str(RESOURCES / "video-decoder"), [
            "-nostdin", "-loglevel", "error", "-copyts", "-threads:v", "2",
            "-analyzeduration", "300000", *input_args, "-an", "-sn", "-dn",
            # PPM carries the picture dimensions with each RGB frame. Leave
            # the full image available to pan without baking in black padding.
            "-vf", f"scale={WIDTH}:{HEIGHT}:force_original_aspect_ratio=decrease",
            "-enc_time_base:v", "1/90000", "-stats_mux_pre", "pipe:2",
            "-stats_mux_pre_fmt", "NV {n} {pts} {tb}",
            "-fps_mode", "passthrough", "-c:v", "ppm", "-f", "image2pipe", "-pix_fmt", "rgb24", "pipe:1"])

    def decoder_timing(self):
        if self.sender() is not self.decoder:
            return
        self.timing.feed(bytes(self.decoder.readAllStandardError()))
        if self.canvas.frame_time and self.canvas.frame_received is None and self.timing.received is not None:
            self.canvas.set_frame_time(self.timing.received)
            self.canvas.update()

    def toggle_audio(self, enabled):
        self.settings.setValue("camera_audio", enabled)
        self.next_audio_attempt = 0
        if not enabled:
            self.stop_audio()

    def start_audio(self, now):
        self.next_audio_attempt = now + 5
        # With UDP, the bridge forwards only the audio track this client sets up.
        self.audio.start(str(RESOURCES / "video-decoder"), [
            "-nostdin", "-loglevel", "error", "-rtsp_transport", "udp",
            "-allowed_media_types", "audio", "-timeout", "5000000",
            "-analyzeduration", "200000", "-i", self.stream_url,
            "-map", "0:a:0", "-ac", "2", "-ar", "48000", "-f", "audiotoolbox", "default"])

    def stop_audio(self):
        if self.audio.state() != QProcess.ProcessState.NotRunning:
            self.audio.kill()
            self.audio.waitForFinished(2000)

    def show_progress(self, elapsed):
        previous = f"\n{self.last_error}" if self.last_error else ""
        self.show_connection_status(f"{self.stage}… {self.quality.upper()} · {int(elapsed)}s{previous}")

    def show_connection_status(self, message):
        self.canvas.clear_frame(message, warning="Video unavailable" if self.last_pixels is not None else "")

    def connection_progress(self):
        # Bridge output can contain private account and network details.
        # Only use known markers. Never display or save the raw output.
        while self.bridge.canReadLine():
            line = bytes(self.bridge.readLine())
            if b"Mooncub route: " in line:
                for route in ("Local", "Relay", "Direct"):
                    if b"Mooncub route: " + route.encode() in line:
                        self.canvas.route = route
                        self.canvas.update()
                        break
                continue
            if self.last_frame is not None:
                continue
            if any(code in line for code in (b"SID_INVALID", b"USER_SESSION_LOSS", b"USER_SESSION_INVALID")):
                self.stop_stream()
                self.canvas.clear_frame("Session expired.\nRight-click to sign out, then sign in again.")
                return False
            if b"No TURN allocation" in line:
                self.disconnected("Cloud relay unavailable.")
                return False
            if b"the camera never answered" in line:
                self.disconnected("Camera did not answer.")
                return False
            if b"the connection to it never came up" in line:
                self.disconnected("Camera answered but video could not connect.")
                return False
            if b"Serving 1 cameras" in line:
                self.stage = "Connecting to cloud"
                self.timeout_reason = "Cloud messaging unavailable."
            elif b"MQTT connected for device" in line:
                self.stage = "Requesting video"
                self.timeout_reason = "Could not start camera session."
            elif b"Requesting TURN relay" in line:
                self.stage = "Requesting relay"
                self.timeout_reason = "Cloud relay did not respond."
            elif b"TURN allocation ready" in line and self.stage == "Requesting relay":
                self.stage = "Relay ready, waiting for camera"
                self.timeout_reason = "Camera did not answer."
            elif b"Offer to monitor:" in line and self.stage == "Requesting video":
                self.stage = "Waiting for camera"
                self.timeout_reason = "Camera did not answer."
            elif b"Answer from monitor:" in line:
                self.stage = "Connecting video"
                self.timeout_reason = "Camera answered but video could not connect."
            elif b"WebRTC connection established" in line:
                self.stage = "Waiting for video"
                self.timeout_reason = "Connected but no video received."
        return True

    def viewer_paused(self):
        # Wall time also advances during Mac sleep. After a long gap, even
        # changing frames in the decoder's queues could be old.
        return self.decoder is not None and time.time() - self.last_tick_time >= STALE_SECONDS

    def tick(self):
        if self.viewer_paused():
            return self.disconnected("Viewer paused. Restarting video.")
        self.last_tick_time = time.time()
        now = time.monotonic()
        stopped = QProcess.ProcessState.NotRunning
        if not self.connection_progress():
            return
        if self.last_frame is None:
            elapsed = now - self.started
            if elapsed >= START_TIMEOUT:
                return self.disconnected(self.timeout_reason)
            self.show_progress(elapsed)
        if self.bridge.state() == stopped:
            return self.disconnected("Camera connection closed." if self.last_frame is not None else self.timeout_reason)
        if self.decoder is None:
            try:
                with socket.create_connection(("127.0.0.1", self.port), timeout=0.05):
                    pass
            except OSError:
                pass
            else:
                self.start_decoder(["-rtsp_transport", "tcp", "-timeout", "25000000", "-i",
                                    self.stream_url])
        if self.decoder and self.decoder.state() == stopped:
            return self.disconnected("Video stopped." if self.last_frame is not None else self.timeout_reason)

        if self.last_frame is not None:
            if now - self.last_frame >= RECONNECT_SECONDS:
                return self.disconnected("No fresh video received.")
            if now - self.last_frame >= STALE_SECONDS:
                self.warn_stale()
            else:
                self.watchdog.pulse()
                # The displayed frame ages even between updates. Repainting
                # does not reset the frame timestamp or the freeze timer.
                self.canvas.update()
            if (self.act_audio.isChecked() and self.audio.state() == stopped
                    and now >= self.next_audio_attempt):
                self.start_audio(now)
            self.poll_temperature(now)

    def warn_stale(self):
        if self.canvas.frame_time:
            self.stale_timer.stop()
            self.canvas.clear_frame(
                f"Last change {self.canvas.frame_time}\nCheck on your baby.",
                warning="Video may be frozen")
            self.watchdog.disarm()

    def frames(self):
        # On resume, readyRead can arrive before the first timer tick.
        if self.sender() is not self.decoder or self.viewer_paused():
            return
        self.buffer.extend(self.decoder.readAllStandardOutput().data())
        try:
            frame = take_latest_frame(self.buffer)
        except ValueError:
            return self.disconnected("Invalid video frame.")
        if frame:
            count, pixels, width, height = frame
            self.timing.index += count
            self.receive_frame(pixels, width, height)

    def receive_frame(self, pixels, width=WIDTH, height=HEIGHT):
        # Compare the entire decoded image before painting the clock or temperature.
        # A duplicate must never refresh either timer or clear a warning.
        if pixels == self.last_pixels:
            return
        pixmap = QPixmap.fromImage(QImage(pixels, width, height, width * 3, QImage.Format.Format_RGB888))
        if pixmap.isNull():
            return
        self.last_pixels = pixels
        self.retry_count = 0
        self.last_error = ""
        self.last_frame = time.monotonic()
        if not self.stale_timer.isActive():
            self.watchdog.pulse()
        self.stale_timer.start()
        self.timing.displayed = self.timing.index
        self.canvas.set_frame(pixmap, self.timing.received)

    def disconnected(self, message):
        self.stop_stream(reconnecting=True)
        self.last_error = message
        delay = RETRY_DELAYS[min(self.retry_count, len(RETRY_DELAYS) - 1)]
        self.retry_count += 1
        self.show_connection_status(f"{message}\nReconnecting in {delay}s…")
        self.retry_timer.start(delay * 1000)

    def stop_stream(self, *, reconnecting=False):
        self.retry_timer.stop()
        self.timer.stop()
        self.stale_timer.stop()
        self.canvas.route = ""
        self.canvas.clear_frame()
        self.watchdog.disarm()
        if not reconnecting:
            self.last_pixels = None
            self.watchdog.close()
            self.watchdog.next_attempt = 0
        self.stop_audio()
        self.next_audio_attempt = 0
        self.temperature = self.temperature_job = None
        self.next_temperature = 0
        self.update_temperature()
        decoder, bridge = self.decoder, self.bridge
        self.decoder = self.bridge = None
        for proc in (decoder, bridge):
            if proc:
                proc.kill()
                proc.waitForFinished(2000)
                proc.deleteLater()
        if self.private_dir:
            self.private_dir.cleanup()
            self.private_dir = None
        self.buffer.clear()
        self.last_frame = None

    def hideEvent(self, event):
        self.watchdog.disarm()
        super().hideEvent(event)

    def closeEvent(self, event):
        if self.work and self.work.isRunning():
            self.status.setText("Finishing the account request…")
            event.ignore()
            return
        self._save_watch_state()
        self.stop_stream()
        for job in self.findChildren(Work):
            job.wait()
        event.accept()


if __name__ == "__main__":
    os.umask(0o077)
    app = QApplication(sys.argv)
    app.setApplicationName(APP_NAME)
    app.setWindowIcon(QIcon(str(Path(__file__).parent / "assets" / "mooncub.png")))
    viewer = Viewer()
    viewer.show()
    QTimer.singleShot(0, viewer.restore)
    sys.exit(app.exec())
