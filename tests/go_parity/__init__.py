"""Isolated black-box API parity suite (Go migration: read-only endpoints).

Design summary (details: docs/go-contracts.md):

* ``--baseline`` starts the real Python baseline (``app.main:app``) on a random
  loopback port against a throw-away data directory and checks the baseline
  itself with hard assertions.
* ``--candidate`` starts a Go executable (``LISTEN_ADDR=127.0.0.1:0``) and
  additionally runs the identical scenario against a Python instance prepared
  from the same synthetic data (SQLite ``backup()`` snapshot) and compares
  status codes, JSON types, values, ordering, errors and meaningful headers.
* ``--benchmark`` measures fixed-size requests (with warm-up) and reports
  samples, p50/p95, error rate and response bytes.
* ``--self-test-mutants`` proves the comparator catches deliberate defects.

Only loopback sockets and throw-away directories are used, and all child
processes / directories are cleaned up in ``finally`` blocks.
"""
from __future__ import annotations

__version__ = "1.0.0"
