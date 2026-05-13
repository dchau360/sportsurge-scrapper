#!/usr/bin/env bash
set -e
cd "$(dirname "$0")"

# Check Python
if ! command -v python3 &>/dev/null; then
    echo "Python 3 not found. Install from https://python.org"
    exit 1
fi

# Run setup if camoufox not installed
if ! python3 -c "import camoufox" 2>/dev/null; then
    echo "Dependencies missing. Running setup..."
    python3 setup.py
fi

python3 app.py
