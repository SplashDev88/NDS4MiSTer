"""File-backed recorder checks. All output is explicitly synthetic/fixture."""
import csv
import mmap
from pathlib import Path
import shutil
import struct
import subprocess
import tempfile
import time
import unittest


class ScanoutCollectorTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        compiler = shutil.which("clang++") or shutil.which("g++")
        if not compiler:
            raise unittest.SkipTest("C++ compiler unavailable")
        cls.directory = tempfile.TemporaryDirectory(prefix="nds-scanout-test-")
        cls.binary = Path(cls.directory.name) / "collector"
        source = Path(__file__).resolve().parents[1] / "ScanoutCollector.cpp"
        subprocess.run([compiler, "-std=c++17", "-O2", "-Wall", "-Wextra", "-Werror",
                        "-pthread", str(source), "-o", str(cls.binary)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.directory.cleanup()

    def run_fixture(self, gap):
        with tempfile.TemporaryDirectory(prefix="nds-scanout-memory-") as tmp:
            path = Path(tmp)
            memory = path / "memory"
            memory.write_bytes(bytes(0x9000))
            with memory.open("r+b") as handle, mmap.mmap(handle.fileno(), 0x9000) as mapped:
                struct.pack_into("<IIII", mapped, 0, 0x31443348, 0x00800001, 17, 0)
                struct.pack_into("<II", mapped, 40, 2, 17)
                struct.pack_into("<II", mapped, 112, 17, 0)

                def publish(sequence):
                    offset = 0x1000 + (sequence % 512) * 64
                    struct.pack_into("<Q", mapped, offset + 56, 0)
                    struct.pack_into("<7Q", mapped, offset,
                                     (0xc301 << 48) | sequence,
                                     sequence * 1000000, 0, 0,
                                     (49152 << 32) | 49152, 0, 0)
                    struct.pack_into("<Q", mapped, offset + 56, (17 << 32) | sequence)

                publish(1)
                output = path / "scanout.csv"
                child = subprocess.Popen([str(self.binary), "1", str(output), "--fixture", str(memory)],
                                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                try:
                    deadline = time.monotonic() + 2
                    while not output.exists():
                        if child.poll() is not None or time.monotonic() > deadline:
                            self.fail("collector did not open output")
                        time.sleep(0.01)
                    # Allow the collector's initial anchor scan to finish.
                    time.sleep(0.15)
                    for sequence in ([2, 4, 5, 6] if gap else [2, 3, 4, 5]):
                        publish(sequence)
                        time.sleep(0.15)
                    _, stderr = child.communicate(timeout=3)
                finally:
                    if child.poll() is None:
                        child.kill()
                        child.communicate()
                self.assertEqual(child.returncode, 2 if gap else 0, stderr)
                self.assertIn("native_fps_qualified=0", stderr)
                with output.open() as stream:
                    rows = list(csv.DictReader(stream))
                self.assertEqual(len(rows), 4)
                self.assertTrue(all(row["origin"] == "fixture" for row in rows))
                # Identical black pictures must all remain in the raw stream.
                self.assertTrue(all(row["top_crc64"] == "0000000000000000" for row in rows))
                self.assertEqual(sum(int(row["sequence_gap"]) for row in rows), int(gap))
                original = output.read_bytes()
                retry = subprocess.run([str(self.binary), "1", str(output), "--fixture", str(memory)],
                                       capture_output=True, text=True, timeout=3)
                self.assertEqual(retry.returncode, 1)
                self.assertEqual(output.read_bytes(), original)

    def test_contiguous_held_images_are_recorded_without_fps_claim(self):
        self.run_fixture(False)

    def test_missing_vblank_is_explicit_and_fails_collection(self):
        self.run_fixture(True)
