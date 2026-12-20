"""Rebuild the rows of lance's Wikipedia FTS benchmark dataset from one local parquet shard.

lance `python/python/ci_benchmarks/datagen/wikipedia.py` streams wikimedia/wikipedia 20231101.en
(train split) in file order, skips rows with empty text, keeps `url` as `id` and
`re.sub("[^a-zA-Z]+", " ", text.lower())` as `text`, and stops after 100,000 rows.
The first shard, train-00000-of-00041.parquet, holds more than 100,000 rows, so it alone
gives the same rows.

Usage: python make_wiki100k.py <shard.parquet> <out.parquet> [num_rows]
"""

import re
import sys

import pyarrow as pa
import pyarrow.parquet as pq

PTN = re.compile("[^a-zA-Z]+")


def main():
    src, out = sys.argv[1], sys.argv[2]
    num_rows = int(sys.argv[3]) if len(sys.argv) > 3 else 100_000
    pf = pq.ParquetFile(src)
    ids, texts = [], []
    for batch in pf.iter_batches(batch_size=5000, columns=["url", "text"]):
        for url, text in zip(batch.column("url").to_pylist(), batch.column("text").to_pylist()):
            if not text or text.strip() == "":
                continue
            ids.append(url)
            texts.append(PTN.sub(" ", text.lower()))
            if len(ids) >= num_rows:
                break
        if len(ids) >= num_rows:
            break
    table = pa.table(
        {"id": pa.array(ids, type=pa.string()), "text": pa.array(texts, type=pa.large_string())}
    )
    pq.write_table(table, out)
    nbytes = sum(len(t) for t in texts)
    words = sum(t.count(" ") for t in texts)
    print(f"rows={table.num_rows} text_bytes={nbytes} approx_words={words} first_id={ids[0]} last_id={ids[-1]}")


if __name__ == "__main__":
    main()
