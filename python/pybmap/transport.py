"""RFCOMM Bluetooth socket transport for BMAP devices."""

import sys
import time
from .constants import OP_ERROR, OP_PROCESSING, OP_RESULT, OP_START, OP_STATUS
from .errors import BmapConnectionError, BmapTimeoutError, BmapUnreachableError
from .protocol import bmap_packet, find_reply

RFCOMM_CHANNEL = 2  # BMAP protocol is always on RFCOMM channel 2


if sys.platform == "darwin":
    import objc
    from IOBluetooth import (
        IOBluetoothDevice,
        IOBluetoothRFCOMMChannel,
        NSObject,
    )
    from Foundation import NSRunLoop, NSDate, NSDefaultRunLoopMode
    from queue import Queue
    from threading import Event

    # Register metadata for openRFCOMMChannelSync to make sure out parameters are handled correctly
    objc.registerMetaDataForSelector(
        b"IOBluetoothDevice",
        b"openRFCOMMChannelSync:withChannelID:delegate:",
        dict(
            arguments={
                2: dict(type=objc._C_PTR + objc._C_ID, type_modifier=objc._C_OUT),
                3: dict(type=objc._C_USHT), # Channel ID
                4: dict(type=objc._C_ID)    # Delegate
            }
        )
    )

    class MacOsRfcommDelegate(NSObject):
        def init(self):
            self = objc.super(MacOsRfcommDelegate, self).init()
            if self is None:
                return None
            self.baseband_connected = False
            self.baseband_status = -1
            self.baseband_event = Event()

            self.channel_connected = False
            self.channel_status = -1
            self.channel_event = Event()

            self.received_queue = Queue()
            self.closed_event = Event()
            return self

        def connectionComplete_status_(self, device, status):
            self.baseband_status = status
            self.baseband_connected = (status == 0)
            self.baseband_event.set()

        def rfcommChannelOpenComplete_status_(self, channel, status):
            self.channel_status = status
            self.channel_connected = (status == 0)
            self.channel_event.set()

        @objc.typedSelector(b"v@:@^vQ")
        def rfcommChannelData_data_length_(self, channel, data_ptr, length):
            try:
                # Convert objc.varlist to python bytes
                chunk = bytes(data_ptr.as_buffer(length))
                self.received_queue.put(chunk)
            except Exception:
                try:
                    chunk = bytes(data_ptr[:length])
                    self.received_queue.put(chunk)
                except Exception:
                    pass

        def rfcommChannelClosed_(self, channel):
            self.closed_event.set()


    class MacOsRfcommTransport:
        """Raw RFCOMM Bluetooth IOBluetooth transport for macOS."""

        def __init__(self, mac, channel=RFCOMM_CHANNEL, timeout=3.0):
            self.mac = mac
            self.channel_id = channel
            self.timeout = timeout
            self.device = None
            self.channel = None
            self.delegate = None

        def connect(self):
            """Open the RFCOMM channel using native IOBluetooth."""
            try:
                self.device = IOBluetoothDevice.deviceWithAddressString_(self.mac)
                if not self.device:
                    raise BmapConnectionError("Device not found: %s" % self.mac)

                # The baseband step is bounded; opening a channel to an
                # unreachable device would block for much longer.
                self._open_baseband()
                try:
                    self._open_channel()
                except BmapConnectionError:
                    # macOS may need to register the device's services first.
                    self.device.performSDPQuery_(None)
                    self._wait(lambda: False, 1.5)
                    self._open_channel()
            except Exception as e:
                self.close()
                if isinstance(e, BmapConnectionError):
                    raise
                raise BmapConnectionError("Failed to connect to %s: %s" % (self.mac, e)) from e

        def _wait(self, condition, timeout):
            """Run the run loop until condition() is true or timeout expires."""
            run_loop = NSRunLoop.currentRunLoop()
            deadline = time.monotonic() + timeout
            while not condition():
                if time.monotonic() >= deadline:
                    return False
                run_loop.runMode_beforeDate_(
                    NSDefaultRunLoopMode, NSDate.dateWithTimeIntervalSinceNow_(0.01))
            return True

        def _open_baseband(self):
            self.delegate = MacOsRfcommDelegate.alloc().init()
            status = self.device.openConnection_(self.delegate)
            if status != 0:
                raise BmapConnectionError("Failed to issue openConnection (status %d)" % status)
            self._wait(self.delegate.baseband_event.is_set, 5.0)
            if not self.delegate.baseband_connected:
                raise BmapUnreachableError(
                    "Failed to establish baseband connection (status %d)" % self.delegate.baseband_status
                )

        def _open_channel(self):
            self.delegate = MacOsRfcommDelegate.alloc().init()
            status, channel = self.device.openRFCOMMChannelSync_withChannelID_delegate_(
                None, self.channel_id, self.delegate
            )
            if status != 0:
                raise BmapConnectionError("Failed to open RFCOMM channel %d (status %d)" % (self.channel_id, status))
            self._wait(self.delegate.channel_event.is_set, 3.0)
            if not self.delegate.channel_connected:
                channel.closeChannel()
                raise BmapConnectionError("RFCOMM channel open failed (status %d)" % self.delegate.channel_status)
            self.channel = channel

        def close(self):
            """Close the channel."""
            if self.channel:
                try:
                    self.channel.closeChannel()
                except Exception:
                    pass
                self.channel = None
            self.device = None
            self.delegate = None

        def send_recv(self, packet, drain=False):
            """Send a BMAP packet and receive the response using NSRunLoop."""
            if not self.channel:
                raise BmapConnectionError("Not connected")

            queue, closed = self.delegate.received_queue, self.delegate.closed_event
            # Deliver anything that arrived while idle, then discard it.
            NSRunLoop.currentRunLoop().runMode_beforeDate_(NSDefaultRunLoopMode, NSDate.date())
            while not queue.empty():
                queue.get_nowait()
            if closed.is_set():
                raise BmapConnectionError("Connection closed by peer")

            status = self.channel.writeSync_length_(packet, len(packet))
            if status != 0:
                raise BmapConnectionError("Write failed with status %d" % status)

            if drain:
                complete = (OP_RESULT, OP_ERROR)
            elif packet[2] & 0x0F == OP_START:
                # Some firmware only acknowledges an action with PROCESSING.
                complete = (OP_RESULT, OP_ERROR, OP_PROCESSING)
            else:
                complete = (OP_STATUS, OP_RESULT, OP_ERROR)

            data = b""
            deadline = time.monotonic() + self.timeout
            while True:
                # Once a drain has data, 0.5 s of silence also ends it.
                remaining = 0.5 if drain and data else deadline - time.monotonic()
                received = self._wait(lambda: not queue.empty() or closed.is_set(), remaining)
                while not queue.empty():
                    data += queue.get_nowait()
                reply = find_reply(data, packet, complete)
                if reply:
                    return data if drain else bmap_packet(*reply)
                if closed.is_set() or not received:
                    break

            if drain and data:
                return data
            if closed.is_set():
                raise BmapConnectionError("Connection closed by peer")
            raise BmapTimeoutError("No response from device")

        def __enter__(self):
            self.connect()
            return self

        def __exit__(self, *exc):
            self.close()

else:
    import socket

    class LinuxRfcommTransport:
        """Raw RFCOMM Bluetooth socket transport for Linux."""

        def __init__(self, mac, channel=RFCOMM_CHANNEL, timeout=3.0):
            self.mac = mac
            self.channel = channel
            self.timeout = timeout
            self._sock = None

        def connect(self):
            """Open the RFCOMM socket to the device."""
            if not hasattr(socket, "AF_BLUETOOTH"):
                # Some Python builds (uv, pyenv, python-build-standalone)
                # are compiled without BlueZ headers and lack the constant.
                raise BmapConnectionError(
                    "This Python (%s) was built without Bluetooth socket "
                    "support. Use a Python built against BlueZ, such as "
                    "the distribution's python3." % sys.executable
                )
            try:
                self._sock = socket.socket(
                    socket.AF_BLUETOOTH, socket.SOCK_STREAM, socket.BTPROTO_RFCOMM
                )
                self._sock.settimeout(self.timeout)
                self._sock.connect((self.mac, self.channel))
            except (OSError, socket.error) as e:
                self._sock = None
                raise BmapConnectionError(
                    "Failed to connect to %s: %s" % (self.mac, e),
                    errno=getattr(e, "errno", None),
                ) from e

        def close(self):
            """Close the socket."""
            if self._sock:
                try:
                    self._sock.close()
                except OSError:
                    pass
                self._sock = None

        # Upper bound on chunks discarded before a send, so a device that
        # streams notifications cannot stall the request.
        _MAX_STALE_CHUNKS = 64

        def _discard_pending(self):
            """Drop bytes already waiting on the socket before a new request.

            Late replies and unsolicited STATUS notifications would otherwise
            be read as the answer to the next request. Mirrors the queue
            clear in the macOS transport.
            """
            try:
                self._sock.settimeout(0)
                for _ in range(self._MAX_STALE_CHUNKS):
                    if not self._sock.recv(4096):
                        break  # peer closed; the send will report it
            except (BlockingIOError, InterruptedError, socket.timeout):
                pass
            except OSError:
                pass  # a dead socket fails the send with a clear error
            finally:
                self._sock.settimeout(self.timeout)

        def send_recv(self, packet, drain=False):
            if not self._sock:
                raise BmapConnectionError("Not connected")
            self._discard_pending()
            try:
                self._sock.send(packet)
                time.sleep(0.2)
                data = self._sock.recv(4096)
            except socket.timeout:
                raise BmapTimeoutError("No response from device")
            except OSError as e:
                raise BmapConnectionError("Communication error: %s" % e) from e

            if drain:
                self._sock.settimeout(0.5)
                try:
                    while True:
                        more = self._sock.recv(4096)
                        if not more:
                            break
                        data += more
                except (socket.timeout, BlockingIOError):
                    pass
                self._sock.settimeout(self.timeout)

            return data

        def __enter__(self):
            self.connect()
            return self

        def __exit__(self, *exc):
            self.close()


# Dynamically map RfcommTransport based on OS
RfcommTransport = MacOsRfcommTransport if sys.platform == "darwin" else LinuxRfcommTransport
