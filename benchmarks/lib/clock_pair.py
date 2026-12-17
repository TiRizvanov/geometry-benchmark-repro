#!/usr/bin/env python3
"""Print the wall clock and the sleep-excluding monotonic clock, in seconds.

macOS advances the wall clock while the system sleeps and stops
`time.monotonic()` (CLOCK_UPTIME_RAW). The difference between two readings of
the pair therefore measures how long a measurement window spent asleep, which
`caffeinate` cannot prevent on battery power. Callers that cannot afford a
sleep inside a timed phase read the pair before and after the phase and redo
the measurement when the gap exceeds their tolerance.

Usage: python3 benchmarks/lib/clock_pair.py   ->  "<wall_epoch> <monotonic>"
"""
import time

print(f'{time.time():.6f} {time.monotonic():.6f}')
