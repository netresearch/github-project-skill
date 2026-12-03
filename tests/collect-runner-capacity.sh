#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: Lufox Digital GmbH
set -euo pipefail
PYTHONDONTWRITEBYTECODE=1 uv run "$(dirname "$0")/collect-runner-capacity.py"
