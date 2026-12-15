"""Exercise Facet's rendered startup command without a GPU or real credentials."""

import json
import os
import sys
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import Mock, patch

docs = {doc["kind"]: doc for doc in map(json.loads, sys.stdin)}
app = docs["Deployment"]["spec"]["template"]["spec"]["containers"][0]
env = {var["name"]: var["value"] for var in app["env"]}
assert app["command"] == ["python", "-c"] and "-cuda@sha256:" in app["image"]
assert app["resources"]["limits"]["nvidia.com/gpu"] == 1
assert env["FACET_VRAM_PROFILE"] == "8gb"

# Use the JSON inside the ExternalSecret's nonempty-password guard.
template = docs["ExternalSecret"]["spec"]["target"]["template"]["data"]["scoring_config.json"]
fixture = "\n".join(template.splitlines()[1:-1])
for key in ("password", "edition_password"):
    fixture = fixture.replace("{{ ." + key + " | toJson }}", json.dumps(key))

for device, enabled in [("NVIDIA GeForce RTX 3060", True), ("NVIDIA GeForce GT 1030", False), (None, False)]:
    with TemporaryDirectory() as tmp:
        source, target = Path(tmp) / "settings", Path(tmp) / "config"
        source.write_text(fixture)
        launcher = app["args"][0].replace("/run/facet/scoring_config.json", str(source))
        torch = Mock()
        torch.cuda.is_available.return_value = device is not None
        torch.cuda.get_device_name.return_value = device
        with patch.dict(sys.modules, torch=torch), patch.dict(os.environ, env, clear=True), \
                patch("os.execv") as launch, patch("sys.stderr"):
            os.environ["FACET_CONFIG"] = str(target)
            exec(launcher, {})
            launch.assert_called_once_with(sys.executable, [sys.executable, "viewer.py", "--production"])
            assert os.environ["FACET_VRAM_PROFILE"] == ("8gb" if enabled else "legacy")
            if not enabled:
                assert os.environ["CUDA_VISIBLE_DEVICES"] == ""
        expected = json.loads(fixture)
        assert expected["viewer"]["features"]["show_scan_button"] is True
        expected["viewer"]["features"]["show_scan_button"] = enabled
        assert json.loads(target.read_text()) == expected and target.stat().st_mode & 0o777 == 0o600

print("PASS: Facet scan settings on RTX 3060, GT 1030 and missing CUDA")
