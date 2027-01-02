"""Independent business 5xx check. No credentials, network or gate writes."""
import argparse
import json
import math
import time
from collections import Counter
from pathlib import Path

ROUTES = {"watch_image", "drama_part", "api_other", "media_other", "apk"}


def evaluate(lines, now, window=300):
    totals, errors = Counter(), Counter()
    invalid = 0
    for line in lines:
        try:
            row = json.loads(line)
            at, status, route = row["at"], row["status"], row["route"]
            if (type(at) not in (int, float) or not math.isfinite(at) or at > now + 5
                    or type(status) is not int or not 100 <= status <= 599 or route not in ROUTES):
                raise ValueError
        except (TypeError, ValueError, KeyError, OverflowError, RecursionError):
            invalid += 1
            continue
        if at < now - window:
            continue
        totals[route] += 1
        if status >= 500:
            errors[route] += 1
    state = "ALERT" if errors else "UNKNOWN" if invalid or not totals else "OK"
    return {"state": state, "requests": totals, "errors_5xx": errors, "malformed": invalid}


def recent(row, cutoff):
    try:
        return json.loads(row)["at"] >= cutoff
    except (TypeError, ValueError, KeyError, RecursionError):
        return False


def tail(f, now, limit=8 << 20, window=300):
    # The file is append-only in completion order. Keep the newest bad lines
    # until a known old record bounds them outside the active window.
    end = f.seek(0, 2)
    start = max(0, end - limit)
    f.seek(start)
    rows = f.read(limit).splitlines()
    if start and rows:
        rows.pop(0)
    covered = not start
    for i in range(len(rows) - 1, -1, -1):
        try:
            at = json.loads(rows[i])["at"]
            if type(at) in (float, int) and 0 < at < now - window:
                # Never hide a recent error if writers appended out of order.
                rows = [r for r in rows[:i] if recent(r, now - window)] + rows[i + 1:]
                covered = True
                break
        except (ValueError, TypeError, KeyError, RecursionError):
            continue
    result = evaluate(rows, now, window)
    if not covered:
        result["truncated"] = True
        if result["state"] == "OK":
            result["state"] = "UNKNOWN"
    return result


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("path", type=Path)
    args = ap.parse_args()
    try:
        with args.path.open("rb") as f:
            result = tail(f, time.time())
    except OSError:
        result = {"state": "UNKNOWN", "reason": "unreadable"}
    print(json.dumps(result, sort_keys=True))
    return {"OK": 0, "ALERT": 1, "UNKNOWN": 2}[result["state"]]


if __name__ == "__main__":
    raise SystemExit(main())
