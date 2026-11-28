#!/usr/bin/env python3
"""Sample one Linux service process and the benchmark TCP ports."""
import argparse
import csv
import os
from pathlib import Path
import re
import time


def process_stat(proc):
    name, _, values = (proc / "stat").read_text().rpartition(")")
    fields = values.split()
    if fields[0] == "Z":
        raise ProcessLookupError(str(proc))
    return int(fields[11]) + int(fields[12]), int(fields[21]), int(fields[19]), name.split("(", 1)[1]


def thread_stats(proc):
    threads = {}
    for task in (proc / "task").iterdir():
        try:
            ticks, _, started, name = process_stat(task)
            threads[task.name] = (ticks, started, name)
        except (FileNotFoundError, ProcessLookupError):
            continue
    return threads


def tcp_counts(proc, listen_port, upstream_port):
    downstream = upstream = time_wait = 0
    for filename in ("tcp", "tcp6"):
        table = proc / "net" / filename
        if not table.exists():
            continue
        with table.open() as connections:
            next(connections, None)
            for line in connections:
                _, local, remote, state, *_ = line.split()
                local_port = int(local.rsplit(":", 1)[1], 16)
                remote_port = int(remote.rsplit(":", 1)[1], 16)
                if local_port == listen_port and state == "01":
                    downstream += 1
                if upstream_port is not None and remote_port == upstream_port:
                    upstream += state == "01"
                    time_wait += state == "06"
    return downstream, upstream, time_wait


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--pid", type=int, required=True)
    parser.add_argument("--role", choices=("gateway", "upstream"), required=True)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--out-root", type=Path, required=True)
    parser.add_argument("--listen-port", type=int, required=True)
    parser.add_argument("--upstream-port", type=int)
    parser.add_argument("--seconds", type=int, default=0, help="0 means until Ctrl+C or process exit")
    args = parser.parse_args()
    if args.pid <= 0 or args.seconds < 0 or not re.fullmatch(r"[\w-]+", args.run_id, re.ASCII):
        parser.error("require positive PID, nonnegative duration, and an alphanumeric run ID with - or _")
    proc = Path("/proc") / str(args.pid)
    previous_ticks, _, process_start, _ = process_stat(proc)
    previous_threads = thread_stats(proc)
    previous_time = started = time.monotonic()
    tick_rate = os.sysconf("SC_CLK_TCK")
    page_size = os.sysconf("SC_PAGE_SIZE")
    run_dir = args.out_root / args.run_id
    run_dir.mkdir(parents=True, exist_ok=True)
    destination = run_dir / f"{args.role}-process.csv"
    thread_destination = run_dir / f"{args.role}-threads.csv"
    if thread_destination.exists():
        raise FileExistsError(thread_destination)
    with (destination.open("x", encoding="utf-8", newline="", buffering=1) as sink,
          thread_destination.open("x", encoding="utf-8", newline="", buffering=1) as thread_sink):
        writer = csv.writer(sink)
        thread_writer = csv.writer(thread_sink)
        thread_writer.writerow(("run_id", "ts_ms", "tid", "thread_name", "is_main", "cpu_pct"))
        writer.writerow(("run_id", "ts_ms", "cpu_pct", "rss_bytes", "fd_count",
                         "listen_established", "upstream_established", "upstream_time_wait"))
        print(f"Sampling PID {args.pid} in {destination}", flush=True)
        sample = 0
        try:
            while args.seconds == 0 or previous_time - started < args.seconds:
                time.sleep(max(0, previous_time + 1 - time.monotonic()))
                now = time.monotonic()
                ticks, rss_pages, start_ticks, _ = process_stat(proc)
                if start_ticks != process_start:
                    break
                threads = thread_stats(proc)
                factor = 100 / tick_rate / (now - previous_time)
                cpu = (ticks - previous_ticks) * factor
                timestamp = time.time_ns() // 1_000_000
                for tid, (used, begin, name) in threads.items():
                    old = previous_threads.get(tid)
                    thread_cpu = "" if old is None or old[1] != begin else f"{(used - old[0]) * factor:.2f}"
                    thread_writer.writerow((args.run_id, timestamp, tid, name, int(tid) == args.pid, thread_cpu))
                network = ("", "", "", "")
                if sample % 5 == 0:
                    network = (len(os.listdir(proc / "fd")), *tcp_counts(proc, args.listen_port, args.upstream_port))
                writer.writerow((args.run_id, timestamp, f"{cpu:.2f}", max(0, rss_pages) * page_size, *network))
                previous_ticks, previous_time, previous_threads = ticks, now, threads
                sample += 1
        except (FileNotFoundError, ProcessLookupError, KeyboardInterrupt):
            pass


if __name__ == "__main__":
    main()
