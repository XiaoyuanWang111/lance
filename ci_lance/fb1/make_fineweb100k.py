"""Take the first rows of one FineWeb parquet shard as an FTS corpus.

Reads HuggingFaceFW/fineweb sample/10BT/000_00000.parquet in file order and keeps the
first num_rows rows with non-empty text: `id` (the shard's `id` column) and `text`
(unchanged; the index lower-cases it).

Usage: python make_fineweb100k.py <shard.parquet> <out.parquet> [num_rows]
"""

import sys

import pyarrow as pa
import pyarrow.parquet as pq


def main():
    src, out = sys.argv[1], sys.argv[2]
    num_rows = int(sys.argv[3]) if len(sys.argv) > 3 else 100_000
    pf = pq.ParquetFile(src)
    ids, texts = [], []
    for batch in pf.iter_batches(batch_size=5000, columns=["id", "text"]):
        for doc_id, text in zip(batch.column("id").to_pylist(), batch.column("text").to_pylist()):
            if not text or text.strip() == "":
                continue
            ids.append(doc_id)
            texts.append(text)
            if len(ids) >= num_rows:
                break
        if len(ids) >= num_rows:
            break
    table = pa.table(
        {"id": pa.array(ids, type=pa.string()), "text": pa.array(texts, type=pa.large_string())}
    )
    pq.write_table(table, out)
    nbytes = sum(len(t) for t in texts)
    print(f"rows={table.num_rows} text_bytes={nbytes} first_id={ids[0]} last_id={ids[-1]}")


if __name__ == "__main__":
    main()
