#!/usr/bin/env python3
"""
Sportsurge setup script — installs all dependencies and downloads camoufox browser.
Works on macOS, Linux, and Windows.

Run: python setup.py
"""

import subprocess
import sys
import platform

def run(cmd, **kwargs):
    print(f"  > {' '.join(cmd)}")
    result = subprocess.run(cmd, **kwargs)
    if result.returncode != 0:
        print(f"[ERROR] Command failed: {' '.join(cmd)}")
        sys.exit(1)

def main():
    os_name = platform.system()
    py = sys.executable

    print(f"\nSportsurge Setup")
    print(f"Platform : {os_name} ({platform.machine()})")
    print(f"Python   : {sys.version.split()[0]} at {py}")
    print()

    # Check Python version
    if sys.version_info < (3, 8):
        print("[ERROR] Python 3.8+ required.")
        sys.exit(1)

    # Install pip packages
    print("[1/2] Installing Python packages...")
    run([py, "-m", "pip", "install", "-r", "requirements.txt", "--quiet"])
    print("      Done.\n")

    # Download camoufox browser binary
    print("[2/2] Downloading camoufox browser (one-time, ~300 MB)...")
    run([py, "-m", "camoufox", "fetch"])
    print("      Done.\n")

    print("=" * 50)
    print("Setup complete!")
    print()
    if os_name == "Windows":
        print("  Start app: run.bat")
    else:
        print("  Start app: ./run.sh   or   python app.py")
    print("  Opens at : http://localhost:5000")
    print("=" * 50)

if __name__ == "__main__":
    main()
