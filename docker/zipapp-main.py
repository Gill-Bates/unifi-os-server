#!/usr/bin/env python3
#
# docker/zipapp-main.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

# Becomes __main__.py of diagnostics.pyz (docker/lib/diagnostics-pyz.sh). Not a package module.
import sys

# zipapp's generated __main__ would drop the return value, so the exit code is set here.
from uos_diagnostics.cli import run

sys.exit(run())
