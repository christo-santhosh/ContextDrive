import json
import socket
import struct
import threading
import time
import unittest
from unittest import mock

import manual_driving_rig
from manual_driving_rig import VirtualCameraStreamer


def _recv_exact(conn, n):
    buf = bytearray()
    while len(buf) < n:
        chunk = conn.recv(n - len(buf))
        if not chunk:
            return None
        buf.extend(chunk)
    return bytes(buf)


class TestVirtualCameraStreamer(unittest.TestCase):
    def test_one_slot_mailbox_drops_intermediate_frames_under_backpressure(self):
        streamer = VirtualCameraStreamer(
            ego_vehicle=None,
            world=None,
            run_id="test_backpressure",
            host="127.0.0.1",
            port=18088,
            fps=15,
            attach_sensor=False,
        )
        try:
            # Enqueue 10 frames before consumer reads: mailbox must keep ONLY frame #10
            for i in range(1, 11):
                streamer.enqueue_latest_frame(
                    sim_time=i * 0.066,
                    sim_frame=100 + i,
                    width=640,
                    height=480,
                    jpeg_bytes=f"frame-{i}".encode("ascii"),
                )

            self.assertEqual(streamer.frames_dropped, 9)
            latest = streamer.take_latest_frame(timeout=0.05)
            self.assertIsNotNone(latest)
            seq, _, sim_frame, w, h, payload = latest
            self.assertEqual(seq, 10)
            self.assertEqual(sim_frame, 110)
            self.assertEqual((w, h), (640, 480))
            self.assertEqual(payload, b"frame-10")
            # Mailbox must now be empty
            self.assertIsNone(streamer.take_latest_frame(timeout=0.01))
        finally:
            streamer.active = False

    def test_cdvf_tcp_transmission_under_slow_reader(self):
        server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        server.bind(("127.0.0.1", 0))
        port = server.getsockname()[1]
        server.listen(1)

        received = []
        stop_flag = threading.Event()
        got_latest = threading.Event()

        def accept_and_read():
            conn, _ = server.accept()
            with conn:
                while not stop_flag.is_set():
                    hdr = _recv_exact(conn, 14)
                    if hdr is None:
                        break
                    magic, ver, meta_len, img_len = struct.unpack(">4sHII", hdr)
                    self.assertEqual(magic, b"CDVF")
                    self.assertEqual(ver, 1)
                    meta = json.loads(_recv_exact(conn, meta_len).decode("utf-8"))
                    img = _recv_exact(conn, img_len)
                    received.append((meta["sequenceNumber"], img))
                    if meta["sequenceNumber"] == 12:
                        got_latest.set()
                        break
                    # Simulate slow phone receiver before reading next packet
                    time.sleep(0.06)

        reader_thread = threading.Thread(target=accept_and_read, daemon=True)
        reader_thread.start()

        with mock.patch.object(manual_driving_rig, "ensure_adb_forward", return_value=True):
            streamer = VirtualCameraStreamer(
                ego_vehicle=None,
                world=None,
                run_id="run_cdvf_test",
                host="127.0.0.1",
                port=port,
                fps=15,
                attach_sensor=False,
            )
            orig_build = streamer.build_packet

            def slow_sender_build(item):
                # Simulate TCP backpressure / slow USB send taking longer than capture interval
                time.sleep(0.05)
                return orig_build(item)

            streamer.build_packet = slow_sender_build
            worker = threading.Thread(target=streamer._worker, daemon=True)
            worker.start()

            try:
                # Blast 12 frames at 10ms intervals while sender path takes 50ms/frame
                for i in range(1, 13):
                    streamer.enqueue_latest_frame(
                        sim_time=i * 0.01,
                        sim_frame=i,
                        width=640,
                        height=480,
                        jpeg_bytes=b"\xff\xd8\xff\xe0" + bytes([i]),
                    )
                    time.sleep(0.01)

                got_latest.wait(timeout=2.0)
            finally:
                stop_flag.set()
                streamer.destroy()
                server.close()

        self.assertGreaterEqual(len(received), 1)
        self.assertEqual(received[-1][0], 12)
        self.assertLess(len(received), 12)
        self.assertGreater(streamer.frames_dropped, 0)
        self.assertEqual(streamer.frames_superseded, streamer.frames_dropped)

    def test_raw_bgra_frame_encoding_off_callback(self):
        with mock.patch.object(manual_driving_rig, "ensure_adb_forward", return_value=True):
            streamer = VirtualCameraStreamer(
                ego_vehicle=None,
                world=None,
                run_id="run_raw_bgra",
                host="127.0.0.1",
                port=18089,
                width=64,
                height=48,
                quality=60,
                attach_sensor=False,
            )
            try:
                raw_bgra = bytes([120, 140, 160, 255] * (64 * 48))
                streamer.enqueue_raw_frame(
                    sim_time=0.1,
                    sim_frame=1,
                    width=64,
                    height=48,
                    raw_bgra=raw_bgra,
                )
                streamer.enqueue_raw_frame(
                    sim_time=0.2,
                    sim_frame=2,
                    width=64,
                    height=48,
                    raw_bgra=raw_bgra,
                )
                self.assertEqual(streamer.frames_superseded, 1)
                frame = streamer.take_latest_frame(timeout=0.05)
                self.assertIsNotNone(frame)
                seq, _, sim_frame, w, h, jpeg_bytes = frame
                self.assertEqual(seq, 2)
                self.assertEqual(sim_frame, 2)
                self.assertEqual((w, h), (64, 48))
                # JPEG SOI header bytes
                self.assertEqual(jpeg_bytes[:2], b"\xff\xd8")
            finally:
                streamer.destroy()


if __name__ == "__main__":
    unittest.main()
