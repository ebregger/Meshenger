"""Summarize the fake BLE burst transcript using the phone receipt tracker."""

import argparse
import json
from collections import defaultdict
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from tools import stress_console
from tools.stress_summary import _percentile, path_latency_stats


def summarize(transcript):
    ports = {1: "A", 2: "B"}
    snapshots = {port: [] for port in ports}
    matrix = defaultdict(lambda: defaultdict(set))
    complete, receipts, absent = {}, {}, {}
    sent, sent_at = [], {}
    ages = []
    early_count = 48
    burst_round = transcript["burst_rounds"]

    def record(message_id, time):
        sent_at[message_id] = time
        sent.append({
            "message_id": message_id,
            "tag": message_id,
            "sender_device": message_id.split("-")[1],
            "sent_at": time,
        })

    for actor in ports.values():
        for index in range(early_count // len(ports)):
            record(f"early-{actor}-{index:02}", 0)

    def request(port, route):
        assert route == "/messages"
        return {"messages": snapshots[port]}

    for row in transcript["rounds"]:
        tick = row["round"]
        for message_id in row["sent"]:
            record(message_id, tick)
        for port, actor in ports.items():
            snapshots[port].extend(
                {"msgId": message_id, "textContent": "identical text"}
                for message_id in row[f"received_{actor.lower()}"]
            )
        # Poll/merge time is a fixed part of the simulation, with no wall-clock jitter.
        now = tick + 0.25
        with patch.object(stress_console, "time", SimpleNamespace(monotonic=lambda: now)):
            stress_console.poll_receipt_status(
                request, ports, ports, sent, matrix, complete, 0,
                receipt_at=receipts, last_absent_at=absent,
            )
        oldest = min((time for key, time in sent_at.items() if key not in complete), default=None)
        ages.append(None if oldest is None else now - oldest)
        if tick == burst_round:
            at_burst_end = {
                "early": sum(key.startswith("early-") for key in complete),
                "live": sum(key.startswith("live-") for key in complete),
            }

    live = [row for row in sent if row["tag"].startswith("live-")]
    latencies = sorted(complete[row["tag"]] - row["sent_at"] for row in live if row["tag"] in complete)
    directions = path_latency_stats(live, receipts)
    early_times = [time for key, time in complete.items() if key.startswith("early-")]
    return {
        "expected_exact_receipts": len(sent),
        "observed_exact_receipts": len(complete),
        "at_burst_end": at_burst_end,
        "first_early_receipt_s": min(early_times, default=None),
        "last_early_receipt_s": max(early_times) if len(early_times) == early_count else None,
        "full_recovery_from_gap_s": max(complete.values()) if len(complete) == len(sent) else None,
        "full_recovery_from_reconnect_s": max(complete.values()) - transcript["reconnect_round"] if len(complete) == len(sent) else None,
        "live_p95_s": _percentile(latencies, 0.95) if latencies else None,
        "live_p95_s_by_direction": {
            f"{path['sender']}->{path['receiver']}": path["p95"] for path in directions
        },
        "connections": transcript["connections"],
        "interrupted_transfers": transcript["interrupted_transfers"],
        "oldest_pending_age_s_by_round": ages,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("transcript", type=Path, help="flutter test -r expanded log")
    args = parser.parse_args()
    for line in args.transcript.read_text(encoding="utf-8-sig").splitlines():
        if line.startswith("CATCHUP_TRANSCRIPT "):
            print(json.dumps(summarize(json.loads(line.split(" ", 1)[1])), indent=2))
            return
    parser.error("no CATCHUP_TRANSCRIPT line found")


if __name__ == "__main__":
    main()
