import sys
import pytest
from pybmap.errors import BmapConnectionError, BmapTimeoutError
from pybmap.protocol import bmap_packet
from pybmap.transport import RfcommTransport

@pytest.mark.skipif(sys.platform != "darwin", reason="Only runs on macOS")
def test_macos_transport_invalid_mac():
    with pytest.raises(BmapConnectionError) as exc_info:
        transport = RfcommTransport("00:11:22:33:44:55")
        transport.connect()
    # Check that a connection error containing a failure explanation was raised
    error_msg = str(exc_info.value)
    assert any(word in error_msg for word in ["Failed", "Device not found", "connection"])


@pytest.mark.skipif(sys.platform != "darwin", reason="Only runs on macOS")
class TestSendRecv:
    """send_recv against a fake channel that answers with canned chunks."""

    def exchange(self, request, *chunks, drain=False):
        from pybmap.transport import MacOsRfcommDelegate

        class Channel:
            def writeSync_length_(self, packet, length):
                for chunk in chunks:
                    transport.delegate.received_queue.put(chunk)
                return 0

        transport = RfcommTransport("00:11:22:33:44:55", timeout=0.1)
        transport.delegate = MacOsRfcommDelegate.alloc().init()
        transport.channel = Channel()
        return transport.send_recv(request, drain=drain)

    def test_action_acknowledged_with_processing(self):
        # QuietComfort Headphones (prince) send PROCESSING, then a STATUS.
        ack = bmap_packet(31, 3, 7)
        reply = self.exchange(bmap_packet(31, 3, 5, b"\x01\x00"), ack, bmap_packet(31, 3, 3, b"\x01"))
        assert reply == ack

    def test_notification_before_reply_is_skipped(self):
        reply = bmap_packet(2, 2, 3, b"\x50")
        assert self.exchange(bmap_packet(2, 2, 1), bmap_packet(31, 3, 3, b"\x00") + reply[:2], reply[2:]) == reply

    def test_drain_continues_past_processing_to_result(self):
        chunks = [bmap_packet(31, 1, 7), bmap_packet(31, 6, 3, b"\x00"), bmap_packet(31, 1, 6)]
        assert self.exchange(bmap_packet(31, 1, 5), *chunks, drain=True) == b"".join(chunks)

    def test_unrelated_traffic_is_not_a_reply(self):
        with pytest.raises(BmapTimeoutError):
            self.exchange(bmap_packet(2, 2, 1), bmap_packet(31, 3, 3, b"\x00"))
