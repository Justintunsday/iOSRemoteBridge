"""Unit tests for dynamic RootHide/Rootless path resolution."""
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from automation import paths


class PathResolutionTests(unittest.TestCase):
    def test_resolves_roothide_from_jbroot_cli(self):
        class FakeProc:
            returncode = 0
            stdout = "/var/containers/Bundle/Application/.jbroot-A1B2C3D4/\n"

        with patch("shutil.which", return_value="/usr/bin/jbroot"), \
             patch("subprocess.run", return_value=FakeProc()):
            info = paths.resolve_jbroot(anchor=Path("/nonexistent"), apps_dir=Path("/nonexistent"),
                                        fallback_rootless=Path("/nonexistent"))
        self.assertEqual(info["scheme"], "roothide")
        self.assertEqual(info["source"], "jbroot_cli")
        self.assertEqual(info["jbroot"], "/var/containers/Bundle/Application/.jbroot-A1B2C3D4")

    def test_resolves_roothide_from_dot_jbroot_symlink(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp) / ".jbroot-deadbeef"
            sub = root / "usr/lib/iosremotebridge-opencode/automation"
            sub.mkdir(parents=True)
            (sub / ".jbroot").symlink_to(root)
            info = paths.resolve_jbroot(anchor=sub / "paths.py", apps_dir=Path(tmp) / "absent",
                                        fallback_rootless=Path(tmp) / "absent-jb", run_cli=False)
            self.assertEqual(info["scheme"], "roothide")
            self.assertEqual(info["source"], ".jbroot_symlink")
            self.assertEqual(Path(info["jbroot"]).resolve(), root.resolve())

    def test_resolves_roothide_from_apps_scan(self):
        with tempfile.TemporaryDirectory() as tmp:
            apps = Path(tmp) / "Application"
            jb = apps / ".jbroot-0123456789ABCDEF"
            jb.mkdir(parents=True)
            (apps / ".jbroot-nothex!").mkdir()
            info = paths.resolve_jbroot(anchor=Path(tmp), apps_dir=apps,
                                        fallback_rootless=Path(tmp) / "absent-jb", run_cli=False)
            self.assertEqual(info["scheme"], "roothide")
            self.assertEqual(info["source"], "jbroot_scan")
            self.assertEqual(Path(info["jbroot"]).resolve(), jb.resolve())

    def test_falls_back_to_rootless_var_jb(self):
        with tempfile.TemporaryDirectory() as tmp:
            var_jb = Path(tmp) / "jb"
            var_jb.mkdir()
            info = paths.resolve_jbroot(anchor=Path(tmp), apps_dir=Path(tmp) / "absent",
                                        fallback_rootless=var_jb, run_cli=False)
            self.assertEqual(info["scheme"], "rootless")
            self.assertEqual(info["source"], "var_jb_fallback")
            self.assertEqual(Path(info["jbroot"]).resolve(), var_jb.resolve())

    def test_state_directory_prefers_canonical_and_supports_rootless_legacy_only(self):
        with tempfile.TemporaryDirectory() as tmp:
            primary = Path(tmp) / "mobile-state"
            legacy_jb = Path(tmp) / "var-jb"
            legacy_state = legacy_jb / "var/mobile/Library/iOSRemoteBridgeOpenCode"
            legacy_state.mkdir(parents=True)
            (legacy_state / "device-config.json").write_text("{}", encoding="utf-8")

            rootless_info = {"jbroot": str(legacy_jb), "scheme": "rootless", "source": "var_jb_fallback"}
            roothide_info = {"jbroot": str(legacy_jb), "scheme": "roothide", "source": "jbroot_cli"}

            # Legacy rootless fallback works when canonical config does not yet exist.
            self.assertEqual(paths.state_directory(jbroot_info=rootless_info, primary=primary), legacy_state)
            # RootHide never falls back to legacy /var/jb/var/mobile path.
            self.assertEqual(paths.state_directory(jbroot_info=roothide_info, primary=primary), primary)

            # Once canonical device-config.json exists, canonical path always wins.
            primary.mkdir(parents=True)
            (primary / "device-config.json").write_text("{}", encoding="utf-8")
            self.assertEqual(paths.state_directory(jbroot_info=rootless_info, primary=primary), primary)

    def test_launch_daemon_plist_uses_resolved_jbroot(self):
        info = {"jbroot": "/var/containers/Bundle/Application/.jbroot-1234", "scheme": "roothide", "source": "jbroot_cli"}
        expected = Path("/var/containers/Bundle/Application/.jbroot-1234/Library/LaunchDaemons/io.github.justintunsday.iosremotebridge.opencode.plist")
        self.assertEqual(paths.launch_daemon_plist(jbroot_info=info), expected)


if __name__ == "__main__":
    unittest.main()
