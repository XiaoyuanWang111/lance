"""Write a Lance dataset from a parquet file and build an INVERTED index on one column.

Mirrors lance `python/python/ci_benchmarks/datagen/wikipedia.py`: 5,000-row batches,
data_storage_version="stable", one INVERTED index named text_fts_idx. Prints the build
times and the size of every index file.

Usage: python build_fts_ds.py <in.parquet> <out_uri> <with_position: 0|1> [extra index kwargs as JSON]
"""

import json
import os
import resource
import sys
import time

import lance
import pyarrow as pa
import pyarrow.parquet as pq


def dir_size(path):
    total = 0
    for root, _, files in os.walk(path):
        for f in files:
            total += os.path.getsize(os.path.join(root, f))
    return total


def main():
    src, uri, with_position = sys.argv[1], sys.argv[2], sys.argv[3] == "1"
    extra = json.loads(sys.argv[4]) if len(sys.argv) > 4 else {}
    table = pq.read_table(src)
    schema = table.schema
    batches = table.to_batches(max_chunksize=5000)
    t0 = time.perf_counter()
    if not os.path.exists(uri):
        ds = lance.write_dataset(
            pa.RecordBatchReader.from_batches(schema, batches),
            uri,
            schema=schema,
            mode="create",
            data_storage_version="stable",
        )
    ds = lance.dataset(uri)
    t1 = time.perf_counter()
    col = "text" if "text" in schema.names else schema.names[-1]
    ds.create_scalar_index(
        col, index_type="INVERTED", with_position=with_position, name="text_fts_idx", **extra
    )
    t2 = time.perf_counter()
    ds = lance.dataset(uri)
    idx_dir = os.path.join(uri, "_indices")
    files = []
    for root, _, fs in os.walk(idx_dir):
        for f in fs:
            p = os.path.join(root, f)
            files.append((os.path.relpath(p, idx_dir), os.path.getsize(p)))
    print(json.dumps({
        "lance": lance.__version__,
        "rows": ds.count_rows(),
        "fragments": len(ds.get_fragments()),
        "data_storage_version": getattr(ds, "data_storage_version", None),
        "with_position": with_position,
        "extra": extra,
        "write_s": round(t1 - t0, 2),
        "index_s": round(t2 - t1, 2),
        "data_bytes": dir_size(os.path.join(uri, "data")),
        "index_bytes": dir_size(idx_dir),
        "peak_rss_mb": resource.getrusage(resource.RUSAGE_SELF).ru_maxrss // 1024,
        "index_files": sorted(files),
    }, indent=1))


if __name__ == "__main__":
    main()
