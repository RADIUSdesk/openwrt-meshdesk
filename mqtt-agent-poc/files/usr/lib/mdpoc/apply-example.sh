#!/bin/sh
# SPDX-FileCopyrightText: 2026 Dirk van der Walt <dirkvanderwalt@gmail.com>
#
# SPDX-License-Identifier: GPL-3.0-or-later
#
# Example apply hook for the proof of concept. Called with the path of the
# config document that has just been swapped in. It only logs the dummy
# settings; a real agent would write UCI and reload services here.
# Exit non-zero to report the apply as failed (the agent then rolls back).

CFG="$1"
logger -t mdpoc "applying $(cat "$CFG")" 2>/dev/null
mkdir -p /tmp/mdpoc && cp "$CFG" /tmp/mdpoc/applied.json
exit 0
