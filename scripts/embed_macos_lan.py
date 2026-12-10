"""Build or copy the arm64 bt_lan helper and sign it inside the app bundle."""

import os
import shutil
import subprocess
import tempfile
from pathlib import Path


def embed():
    project = Path(os.environ["PROJECT_DIR"]).parent
    contents = Path(os.environ["TARGET_BUILD_DIR"]) / os.environ["CONTENTS_FOLDER_PATH"]
    helpers = contents / "Helpers"
    helpers.mkdir(parents=True, exist_ok=True)
    supplied = os.environ.get("BT_LAN_EXECUTABLE")
    with tempfile.TemporaryDirectory(prefix=".bt-lan-", dir=helpers) as staging:
        binary = Path(staging) / "bt_lan"
        if supplied:
            source = Path(supplied)
            if not source.is_absolute():
                source = project / source
            shutil.copy2(source, binary)
        else:
            go = shutil.which("go")
            if not go:
                # Xcode's PATH often omits the standard Go installation.
                candidate = Path("/usr/local/go/bin/go")
                if candidate.is_file():
                    go = str(candidate)
            if not go:
                raise ValueError("Install Go 1.23+ or set BT_LAN_EXECUTABLE")
            environment = dict(os.environ, CGO_ENABLED="0", GOOS="darwin", GOARCH="arm64")
            subprocess.run(
                [go, "build", "-trimpath", "-o", str(binary), "./cmd/bt_lan"],
                cwd=project / "repos/bt_lan", env=environment, check=True,
            )
        architecture = subprocess.check_output(
            ["/usr/bin/lipo", "-archs", str(binary)], text=True,
        ).strip()
        if architecture != "arm64":
            raise ValueError("bt_lan must be a thin arm64 executable")
        binary.chmod(binary.stat().st_mode | 0o111)
        identity = os.environ.get("EXPANDED_CODE_SIGN_IDENTITY")
        if identity and os.environ.get("CODE_SIGNING_ALLOWED") != "NO":
            command = ["/usr/bin/codesign", "--force", "--sign", identity]
            if os.environ.get("ENABLE_HARDENED_RUNTIME") == "YES":
                command += ["--options", "runtime"]
            if identity != "-":
                command.append("--timestamp")
            subprocess.run(command + [str(binary)], check=True)
        os.replace(binary, helpers / "bt_lan")
    print("Embedded arm64 bt_lan service")


if __name__ == "__main__":
    try:
        embed()
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        raise SystemExit(f"error: Cannot embed bt_lan: {error}") from error
