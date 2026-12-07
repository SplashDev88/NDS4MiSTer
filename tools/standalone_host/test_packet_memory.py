# SPDX-License-Identifier: GPL-3.0-only
"""Driver ownership/recovery failure cases; never touches the host kernel."""
import copy
import hashlib
import os
from pathlib import Path
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch
import packet_memory as pm


class Fake:
    def __init__(self, kernel="6.18.38-MiSTer"):
        self.release = kernel
        self.present = False
        self.device = True
        self.error = None
        self.events = []

    def verify(self, kit):
        self.events.append("verify")
        if self.error == "verify":
            raise RuntimeError("bad artifact")
        return "module.ko"

    def loaded(self): return self.present
    def kernel(self): return self.release
    def boot_id(self): return "this-boot"
    def ready(self): return self.device

    def load(self, path):
        self.events.append("load")
        if self.error == "load": raise RuntimeError("kernel rejected module")
        self.present = True

    def unload(self):
        self.events.append("unload")
        if self.error == "unload": raise RuntimeError("live VMA")
        self.present = False


class PacketMemoryTests(unittest.TestCase):
    def test_real_artifact_validation_rejects_hash_kernel_and_symlink(self):
        for kernel in pm.MODULE_SHA256:
            with self.subTest(kernel=kernel), tempfile.TemporaryDirectory() as directory:
                kit = Path(directory)
                path = kit / "support/modules" / kernel / (pm.NAME + ".ko")
                path.parent.mkdir(parents=True)
                blob = b"fixture\0vermagic=" + kernel.encode() + b" SMP\0"
                path.write_bytes(blob)
                with patch.object(pm.os, "uname", return_value=SimpleNamespace(release=kernel)):
                    with self.assertRaisesRegex(RuntimeError, "checksum"): pm.System().verify(kit)
                    with patch.dict(pm.MODULE_SHA256, {kernel: hashlib.sha256(blob).hexdigest()}):
                        self.assertEqual(pm.System().verify(kit), path)
                        path.rename(path.with_suffix(".real"))
                        path.symlink_to(path.with_suffix(".real"))
                        with self.assertRaisesRegex(RuntimeError, "Missing"): pm.System().verify(kit)
                with patch.object(pm.os, "uname", return_value=SimpleNamespace(release="other")):
                    with self.assertRaisesRegex(RuntimeError, "no included driver"): pm.System().verify(kit)

    def test_wrong_vermagic_rejected_even_with_matching_hash(self):
        for kernel in pm.MODULE_SHA256:
            with self.subTest(kernel=kernel), tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "support/modules" / kernel / (pm.NAME + ".ko")
                path.parent.mkdir(parents=True)
                blob = b"fixture\0vermagic=other-kernel SMP\0"
                path.write_bytes(blob)
                with patch.object(pm.os, "uname", return_value=SimpleNamespace(release=kernel)), \
                        patch.dict(pm.MODULE_SHA256, {kernel: hashlib.sha256(blob).hexdigest()}):
                    with self.assertRaisesRegex(RuntimeError, "kernel mismatch"):
                        pm.System().verify(directory)

    def test_public_launcher_keeps_packet_optimization_on_for_both_kernels(self):
        # Execute the real entry point. A Python stub captures the choice before
        # auto_movies.py would take over; no device or kernel action is possible.
        with tempfile.TemporaryDirectory() as directory:
            stub = Path(directory) / "python3"
            stub.write_text('#!/bin/sh\nprintf "%s\\n" "$NDS4MISTER_PACKET_NC"\n')
            stub.chmod(0o755)
            environment = dict(os.environ, PATH=directory + os.pathsep + os.environ['PATH'])
            environment.pop("NDS4MISTER_PACKET_NC", None)
            launcher = Path(__file__).with_name("NDS.sh")
            enabled = subprocess.check_output(["sh", str(launcher)], env=environment, text=True).strip()
            self.assertEqual(enabled, "1")
            for kernel in pm.MODULE_SHA256:
                with self.subTest(kernel=kernel):
                    ops, state = Fake(kernel), {}
                    pm.preflight(directory, enabled == "1", ops)
                    pm.acquire(directory, state, lambda: None, enabled == "1", ops)
                    self.assertEqual(state[pm.KEY]["kernel"], kernel)
                    self.assertEqual(state[pm.KEY]["sha256"], pm.MODULE_SHA256[kernel])
                    self.assertTrue(ops.loaded())
                    pm.release(state, ops)
                    self.assertFalse(ops.loaded())
            environment["NDS4MISTER_PACKET_NC"] = "0"
            self.assertEqual(subprocess.check_output(["sh", str(launcher)], env=environment, text=True).strip(), "0")

    def test_choices_and_disabled_path(self):
        self.assertEqual(pm.choice({}), "0")
        self.assertEqual(pm.choice({"NDS4MISTER_PACKET_NC": "1"}), "1")
        for value in ("", "auto", "2", "true"):
            with self.assertRaises(RuntimeError): pm.choice({"NDS4MISTER_PACKET_NC": value})
        ops = Fake()
        pm.preflight("kit", False, ops)
        pm.acquire("kit", {}, lambda: self.fail("disabled journal"), False, ops)
        pm.release({}, ops)
        self.assertEqual(ops.events, [])

    def test_preflight_never_loads_and_refuses_foreign_driver(self):
        ops = Fake()
        pm.preflight("kit", True, ops)
        ops.present = True
        with self.assertRaises(RuntimeError): pm.preflight("kit", True, ops)
        with self.assertRaises(RuntimeError): pm.acquire("kit", {}, lambda: None, True, ops)
        pm.release({}, ops)
        self.assertTrue(ops.present)
        self.assertNotIn("unload", ops.events)

    def test_journal_precedes_load_and_normal_exit_is_idempotent(self):
        ops, state, receipts = Fake(), {}, []
        def write():
            receipts.append(copy.deepcopy(state))
            ops.events.append("journal")
        pm.acquire("kit", state, write, True, ops)
        self.assertEqual(ops.events, ["verify", "journal", "load", "journal"])
        self.assertEqual(receipts[0][pm.KEY]["phase"], "loading")
        pm.release(state, ops)
        pm.release(state, ops)
        self.assertEqual(ops.events.count("unload"), 1)
        self.assertFalse(state[pm.KEY]["owned"])

    def test_guard_handles_interruption_after_intent_or_after_load(self):
        for present in (False, True):
            ops, state, receipts = Fake(), {}, []
            pm.acquire("kit", state, lambda: receipts.append(copy.deepcopy(state)), True, ops)
            ops.present = present
            interrupted = receipts[0]
            pm.release(interrupted, ops)
            self.assertFalse(ops.present)
            self.assertFalse(interrupted[pm.KEY]["owned"])

    def test_failed_load_or_bad_device_is_recoverable(self):
        for error in ("load", "device"):
            ops, state = Fake(), {}
            ops.error = error
            ops.device = error != "device"
            with self.assertRaises(RuntimeError): pm.acquire("kit", state, lambda: None, True, ops)
            pm.release(state, ops)
            self.assertFalse(ops.present)

    def test_invalid_artifact_and_failed_journal_do_not_load(self):
        ops, state = Fake(), {}
        ops.error = "verify"
        with self.assertRaises(RuntimeError): pm.acquire("kit", state, lambda: None, True, ops)
        self.assertNotIn(pm.KEY, state)
        ops.error = None
        with self.assertRaises(OSError): pm.acquire("kit", state, lambda: (_ for _ in ()).throw(OSError()), True, ops)
        self.assertNotIn("load", ops.events)

    def test_busy_module_retains_ownership_for_diagnosis(self):
        ops, state = Fake(), {}
        pm.acquire("kit", state, lambda: None, True, ops)
        ops.error = "unload"
        with self.assertRaises(RuntimeError): pm.release(state, ops)
        self.assertTrue(state[pm.KEY]["owned"])
        self.assertTrue(ops.present)

    def test_stale_or_foreign_receipt_never_unloads(self):
        for key, value in (("boot_id", "old-boot"), ("sha256", "other"), ("name", "other"),
                           ("kernel", "other")):
            ops, state = Fake(), {}
            pm.acquire("kit", state, lambda: None, True, ops)
            state[pm.KEY][key] = value
            with self.assertRaises(RuntimeError): pm.release(state, ops)
            self.assertNotIn("unload", ops.events)

    def test_other_kernel_receipt_cannot_release_current_module(self):
        ops, state = Fake(), {}
        pm.acquire("kit", state, lambda: None, True, ops)
        ops.release = "5.15.1-MiSTer"
        with self.assertRaises(RuntimeError): pm.release(state, ops)
        self.assertNotIn("unload", ops.events)
        # Removing the new kernel field must not permit cross-kernel recovery.
        del state[pm.KEY]["kernel"]
        with self.assertRaises(RuntimeError): pm.release(state, ops)
        self.assertNotIn("unload", ops.events)

    def test_previous_release_receipt_remains_recoverable(self):
        ops, state = Fake(), {}
        pm.acquire("kit", state, lambda: None, True, ops)
        del state[pm.KEY]["kernel"]
        pm.release(state, ops)
        self.assertFalse(ops.loaded())


if __name__ == "__main__": unittest.main()
