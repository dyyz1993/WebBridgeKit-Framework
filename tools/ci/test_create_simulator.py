"""Exercise device-specific runtimes and simctl failures without a simulator."""

from pathlib import Path
import runpy
import subprocess
import unittest
from unittest.mock import Mock, patch


CREATE = runpy.run_path(str(Path(__file__).with_name("create-simulator.py")))["create"]
UDID = "ABCDEF12-1234-1234-1234-123456789012"
DEVICE = {"isAvailable": True, "deviceTypeIdentifier": "type.iPhone-17"}
RUNTIME = "runtime.iOS-27-2"
SPECIFIC = RUNTIME + "-iPhone19-4"
DEVICES = {RUNTIME: [DEVICE], SPECIFIC: [DEVICE], "runtime.tvOS-27-2": [DEVICE]}
CREATED = {RUNTIME: [{**DEVICE, "udid": UDID}]}


class CreateSimulatorTests(unittest.TestCase):
    def test_incompatible_runtime_falls_back(self):
        for response in ("Incompatible device", subprocess.CalledProcessError(1, "simctl")):
            command = Mock(side_effect=[response, UDID])
            with self.subTest(response=response), patch.dict(
                CREATE.__globals__, available=lambda: {**DEVICES, **CREATED}, simctl=command,
            ):
                self.assertEqual(CREATE(), UDID)
                self.assertEqual([c.args[-1] for c in command.call_args_list], [SPECIFIC, RUNTIME])

    def test_missing_device_is_not_a_pass(self):
        with patch.dict(CREATE.__globals__, available=lambda: {RUNTIME: [DEVICE]}, simctl=lambda *args: UDID):
            with patch.object(subprocess, "run") as cleanup, self.assertRaises(SystemExit):
                CREATE()
            self.assertEqual(cleanup.call_args.args[0], ["xcrun", "simctl", "delete", UDID])


if __name__ == "__main__":
    unittest.main()
