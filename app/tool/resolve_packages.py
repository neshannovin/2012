"""Restore exactly the committed Flutter packages on Linux and Windows runners."""
from pathlib import Path
import re
import shutil
import subprocess
import sys
import time


def main():
    app = Path(__file__).resolve().parent.parent
    flutter = shutil.which("flutter")
    if not flutter:
        sys.exit("Flutter SDK is missing from PATH")
    lock = app / "pubspec.lock"
    original = lock.read_text(encoding="utf-8")
    temporary = re.compile(
        r"\b(?:408|429|500|502|503|504)\b|timed out|connection (?:reset|closed)|"
        r"temporary failure|socketexception|failed host lookup|too many requests",
        re.I,
    )
    for delay in (0, 15, 45):
        if delay:
            print(f"Retrying temporary pub server error in {delay}s", flush=True)
            time.sleep(delay)
        result = subprocess.run(
            [flutter, "pub", "get", "--enforce-lockfile"], cwd=app,
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
        )
        sys.stdout.buffer.write(result.stdout)
        sys.stdout.buffer.flush()
        if lock.read_text(encoding="utf-8") != original:
            sys.exit("Unexpected change to pubspec.lock during restore")
        if result.returncode == 0:
            return
        if not temporary.search(result.stdout.decode("utf-8", errors="replace")):
            break
    sys.exit(result.returncode)


if __name__ == "__main__":
    main()
