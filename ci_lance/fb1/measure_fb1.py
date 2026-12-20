"""Phrase queries on an FTS index without positions against the same data indexed with
positions: exactness, warm and cold latency, read volume and text re-checks.

Usage:
  python -I measure_fb1.py <positional_uri> <no_position_uri> <label> <warm_rounds> <cold_rounds> \
      <phrase>[:slop] ...

For every phrase and limit (10, 100, none) it prints one JSON line:
  exact        the no-position result equals the positional one: the same (_rowid, _score)
               pairs (rows tied on score included);
  same_order   and in the same order;
  tie_exact    the same except which rows tied at the last score were cut (lance cuts such a
               tie either way without stable row ids): equal row count, the rows scored above
               the positional result's last score equal, and no row scored below it;
  rows         result rows;
  rechecks     rows whose text the fallback re-read (phrase_text_rechecks in analyze_plan);
  warm_*_ms    median wall time over warm_rounds queries on an open dataset;
  cold_*_ms    median wall time over cold_rounds queries, each after posix_fadvise(DONTNEED)
               on every file of the dataset (the method of lance
               python/python/ci_benchmarks/utils.py::wipe_os_cache), and with FB1_DROP_CACHES=1
               also `sync; echo 3 > /proc/sys/vm/drop_caches`, on a fresh lance.dataset() handle;
  cold_*_rchar_kb, cold_*_read_kb   median /proc/self/io rchar and read_bytes per cold query.
The positional URI may be empty ("-") to time one index only (the no-position side is then
the only one run; used to compare two builds on the same positional index).
"""

import json
import os
import re
import statistics
import subprocess
import sys
import time
from pathlib import Path

import lance
from lance.query import PhraseQuery

LIMITS = [10, 100, None]


def wipe_os_cache(path):
    for filepath in Path(path).rglob("*"):
        if filepath.is_file():
            with open(filepath, "rb") as f:
                os.posix_fadvise(f.fileno(), 0, 0, os.POSIX_FADV_DONTNEED)
    if os.environ.get("FB1_DROP_CACHES") == "1":
        subprocess.run(
            ["sudo", "sh", "-c", "sync; echo 3 > /proc/sys/vm/drop_caches"], check=True
        )


def proc_io():
    out = {}
    with open("/proc/self/io") as f:
        for line in f:
            key, value = line.split(":")
            out[key] = int(value)
    return out


def run(ds, query, limit):
    return ds.to_table(
        columns=["_score"], with_row_id=True, full_text_query=query, limit=limit
    )


def hits(table):
    return list(zip(table["_rowid"].to_pylist(), table["_score"].to_pylist()))


def warm_ms(ds, query, limit, rounds):
    run(ds, query, limit)
    times = []
    for _ in range(rounds):
        t0 = time.perf_counter()
        run(ds, query, limit)
        times.append((time.perf_counter() - t0) * 1000)
    return round(statistics.median(times), 2)


def cold(uri, query, limit, rounds):
    times, rchar, read_bytes = [], [], []
    for _ in range(rounds):
        wipe_os_cache(uri)
        before = proc_io()
        t0 = time.perf_counter()
        run(lance.dataset(uri), query, limit)
        times.append((time.perf_counter() - t0) * 1000)
        after = proc_io()
        rchar.append(after["rchar"] - before["rchar"])
        read_bytes.append(after["read_bytes"] - before["read_bytes"])
    return (
        round(statistics.median(times), 2),
        round(statistics.median(rchar) / 1024, 1),
        round(statistics.median(read_bytes) / 1024, 1),
    )


def rechecks(ds, query, limit):
    plan = ds.scanner(
        columns=["_score"], with_row_id=True, full_text_query=query, limit=limit
    ).analyze_plan()
    # Counts print as "512" or, from a thousand, as "2.01 K" (three digits).
    found = re.findall(r"phrase_text_rechecks=([\d.]+) ?([KM]?)", plan)
    scales = {"": 1, "K": 1e3, "M": 1e6}
    return round(sum(float(value) * scales[scale] for value, scale in found))


def tie_exact(actual, expected, bounded):
    if sorted(actual) == sorted(expected):
        return True
    if not bounded or not expected or len(actual) != len(expected):
        return False
    cut = min(score for _, score in expected)

    def above(hits):
        return sorted(hit for hit in hits if hit[1] > cut)

    return above(actual) == above(expected) and all(s >= cut for _, s in actual)


def parse_phrase(arg):
    text, _, slop = arg.partition(":")
    return text, int(slop) if slop else 0


def main():
    positional_uri, fallback_uri, label = sys.argv[1], sys.argv[2], sys.argv[3]
    warm_rounds, cold_rounds = int(sys.argv[4]), int(sys.argv[5])
    phrases = [parse_phrase(arg) for arg in sys.argv[6:]]
    positional = None if positional_uri == "-" else lance.dataset(positional_uri)
    fallback = lance.dataset(fallback_uri)
    for text, slop in phrases:
        query = PhraseQuery(text, "text", slop=slop)
        for limit in LIMITS:
            rounds = warm_rounds if limit is not None else max(3, warm_rounds // 3)
            crounds = cold_rounds if limit is not None else max(3, cold_rounds // 2)
            record = {
                "label": label,
                "lance": lance.__version__,
                "phrase": text,
                "slop": slop,
                "limit": limit,
            }
            fallback_hits = hits(run(fallback, query, limit))
            record["rows"] = len(fallback_hits)
            record["rechecks"] = rechecks(fallback, query, limit)
            if positional is not None:
                positional_hits = hits(run(positional, query, limit))
                record["exact"] = sorted(fallback_hits) == sorted(positional_hits)
                record["same_order"] = fallback_hits == positional_hits
                record["tie_exact"] = tie_exact(
                    fallback_hits, positional_hits, limit is not None
                )
                record["positional_rows"] = len(positional_hits)
                record["warm_positional_ms"] = warm_ms(positional, query, limit, rounds)
            record["warm_ms"] = warm_ms(fallback, query, limit, rounds)
            if positional is not None:
                ms, rchar, read_kb = cold(positional_uri, query, limit, crounds)
                record["cold_positional_ms"] = ms
                record["cold_positional_rchar_kb"] = rchar
                record["cold_positional_read_kb"] = read_kb
            ms, rchar, read_kb = cold(fallback_uri, query, limit, crounds)
            record["cold_ms"] = ms
            record["cold_rchar_kb"] = rchar
            record["cold_read_kb"] = read_kb
            if positional is not None:
                record["warm_ratio"] = round(
                    record["warm_ms"] / max(record["warm_positional_ms"], 1e-3), 2
                )
            print(json.dumps(record), flush=True)


if __name__ == "__main__":
    main()
