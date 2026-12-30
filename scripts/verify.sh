#!/bin/bash
# All external credentials, input devices and OS event taps stay out of tests.
set -euo pipefail
cd "$(dirname "$0")/.."
export UV_PROJECT_ENVIRONMENT="$PWD/Transport/.venv"
unset OPENAI_API_KEY ELEVENLABS_API_KEY SIGHTLINE_TEST_BUNDLE
if [[ "$(uname -s)" == Darwin ]]; then
    ./scripts/build-app.sh
    export SIGHTLINE_TEST_BUNDLE="$PWD/dist/Sightline.app"
else
    uv sync --project Transport --managed-python --python 3.12 --locked
    swift build -c release -Xswiftc -warnings-as-errors
fi
shellcheck scripts/*.sh
./scripts/test-packaging.sh
uvx --from ruff==0.17.8 ruff check --isolated --target-version py312 Transport/*.py Transport/tests/*.py Tests/Distribution/*.py scripts/*.py Design/*.py
uvx --from ruff==0.17.8 ruff format --isolated --target-version py312 --check Transport/*.py Transport/tests/*.py Tests/Distribution/*.py scripts/*.py Design/*.py
Transport/.venv/bin/python -s -E -B -m unittest discover -s Transport/tests -v
swift test -Xswiftc -warnings-as-errors
if [[ "$(uname -s)" == Darwin ]]; then
    swiftc -parse-as-library -swift-version 5 -warnings-as-errors -typecheck scripts/update-feed.swift
    Transport/.venv/bin/python -I -B Tests/Distribution/test_updates.py
    ./scripts/proof.sh
fi
