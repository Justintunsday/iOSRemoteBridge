"""Dynamic jailbreak root and state-directory resolution for RootHide and Rootless."""
from pathlib import Path
import re
import shutil
import subprocess

PRIMARY_STATE_DIR = Path("/var/mobile/Library/iOSRemoteBridgeOpenCode")
LAUNCHD_LABEL = "io.github.justintunsday.iosremotebridge.opencode"
_JBROOT_DIR_RE = re.compile(r"^\.jbroot-[0-9a-fA-F]+$")
_ROOTHIDE_APPS_DIR = Path("/var/containers/Bundle/Application")


def _normalize_root(raw):
    text = str(raw).strip()
    if not text:
        return None
    while len(text) > 1 and text.endswith("/"):
        text = text[:-1]
    return text if len(text) > 1 else None


def _scheme_for_root(root):
    if ".jbroot-" in root:
        return "roothide"
    if root == "/var/jb":
        return "rootless"
    return "custom"


def resolve_jbroot(*, anchor=None, apps_dir=_ROOTHIDE_APPS_DIR, fallback_rootless=Path("/var/jb"), run_cli=True):
    """Resolve the active jailbreak root via `jbroot /`, `.jbroot` symlink, `.jbroot-<hex>` scan, or `/var/jb` fallback."""
    if run_cli:
        jbroot_exe = shutil.which("jbroot")
        if jbroot_exe:
            try:
                proc = subprocess.run(
                    [jbroot_exe, "/"],
                    capture_output=True,
                    text=True,
                    timeout=3,
                    check=False,
                )
                if proc.returncode == 0:
                    normalized = _normalize_root(proc.stdout)
                    if normalized:
                        return {
                            "jbroot": normalized,
                            "scheme": _scheme_for_root(normalized),
                            "source": "jbroot_cli",
                        }
            except OSError:
                pass

    search_base = Path(anchor).resolve() if anchor is not None else Path(__file__).resolve()
    candidates = [search_base] if search_base.is_dir() else [search_base.parent]
    candidates.extend(candidates[0].parents)
    for directory in candidates:
        link = directory / ".jbroot"
        if link.exists() or link.is_symlink():
            try:
                resolved = _normalize_root(link.resolve(strict=True))
            except OSError:
                resolved = None
            if resolved:
                return {
                    "jbroot": resolved,
                    "scheme": _scheme_for_root(resolved),
                    "source": ".jbroot_symlink",
                }

    try:
        if apps_dir.is_dir():
            for entry in sorted(apps_dir.iterdir(), key=lambda p: p.name):
                if _JBROOT_DIR_RE.fullmatch(entry.name) and entry.is_dir():
                    normalized = _normalize_root(entry)
                    if normalized:
                        return {
                            "jbroot": normalized,
                            "scheme": "roothide",
                            "source": "jbroot_scan",
                        }
    except OSError:
        pass

    try:
        if fallback_rootless.is_dir():
            normalized = _normalize_root(fallback_rootless)
            if normalized:
                return {
                    "jbroot": normalized,
                    "scheme": "rootless",
                    "source": "var_jb_fallback",
                }
    except OSError:
        pass

    return {"jbroot": "", "scheme": "host", "source": "none"}


def state_directory(*, jbroot_info=None, primary=PRIMARY_STATE_DIR):
    """Return canonical `/var/mobile/Library/iOSRemoteBridgeOpenCode`, falling back only to legacy Rootless configs."""
    primary = Path(primary)
    if (primary / "device-config.json").is_file():
        return primary
    info = jbroot_info if jbroot_info is not None else resolve_jbroot()
    root = info.get("jbroot") or ""
    if info.get("scheme") == "rootless" and root:
        legacy = Path(root) / "var/mobile/Library/iOSRemoteBridgeOpenCode"
        if (legacy / "device-config.json").is_file():
            return legacy
    return primary


def package_lib_directory(*, jbroot_info=None):
    """Return installed `usr/lib/iosremotebridge-opencode` when present, else the source tree root."""
    info = jbroot_info if jbroot_info is not None else resolve_jbroot()
    root = info.get("jbroot") or ""
    if root:
        candidate = Path(root) / "usr/lib/iosremotebridge-opencode"
        if candidate.is_dir():
            return candidate
    return Path(__file__).resolve().parent.parent


def launch_daemon_plist(*, jbroot_info=None):
    """Return the LaunchDaemon plist path under the resolved jailbreak root."""
    info = jbroot_info if jbroot_info is not None else resolve_jbroot()
    root = info.get("jbroot") or ""
    rel = f"Library/LaunchDaemons/{LAUNCHD_LABEL}.plist"
    return Path(root) / rel if root else Path("/") / rel
