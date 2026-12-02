"""Generate a project-level OpenCode v2 configuration for mobile-use."""
import argparse
import json
from pathlib import Path
import sys

from .client import BridgeClient


def configuration(pairing, *, control=False):
    pairing = Path(pairing).resolve()
    BridgeClient(pairing, mobile_use=True)
    root = Path(__file__).resolve().parent.parent
    command = [sys.executable, "-S", "-m", "automation.mcp_stdio",
               "--mobile-use", "--config", str(pairing)]
    if control:
        command.append("--control")
    return {
        "$schema": "https://opencode.ai/config.json",
        "skills": [str(root / "skills")],
        "mcp": {
            "servers": {
                "iosremote": {
                    "type": "local",
                    "command": command,
                    "cwd": str(root),
                    "protocol": "legacy",
                    "disabled": False,
                    "codemode": False,
                    "timeout": {"execution": 80000},
                },
            },
        },
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", type=Path, required=True, help="private OpenCode pairing JSON")
    parser.add_argument("--project", type=Path, default=Path.cwd(), help="OpenCode project directory")
    parser.add_argument("--control", action="store_true", help="request input on the paired phone")
    parser.add_argument("--apply", action="store_true", help="create opencode.jsonc in the project")
    args = parser.parse_args()
    try:
        content = json.dumps(configuration(args.config, control=args.control), indent=2) + "\n"
        if args.apply:
            target = args.project.resolve() / "opencode.jsonc"
            if target.with_suffix(".json").exists() or target.exists():
                raise ValueError("an OpenCode project config already exists; merge the generated settings")
            with target.open("x", encoding="utf-8") as output:
                output.write(content)
            print(target)
        else:
            print(content, end="")
    except (OSError, ValueError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
