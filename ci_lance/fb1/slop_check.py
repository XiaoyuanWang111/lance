"""Sloppy phrase semantics: the positional index against lance's flat phrase path.

The same rows are written twice: the first copy is indexed with positions, the second
is appended as an unindexed fragment, so one query runs both paths. Row ids >= N are
the flat path's answers for the same text.
"""

import shutil
import sys
import tempfile

import lance
import pyarrow as pa
from lance.query import PhraseQuery

ROWS = [
    # alpha@1 beta@2,4 gamma@7: relative positions alpha 1, beta 1 and 3, gamma 5.
    # alpha->beta(3) is within slop 2 and beta(3)->gamma(5) is within slop 2.
    "zeta alpha beta zeta beta zeta zeta gamma",
    "alpha beta gamma",
    "alpha zeta beta zeta gamma",
    "alpha zeta zeta zeta beta gamma",
]


def main():
    root = tempfile.mkdtemp()
    try:
        n = len(ROWS)
        first = pa.table({"id": list(range(n)), "text": ROWS})
        second = pa.table({"id": list(range(n, 2 * n)), "text": ROWS})
        ds = lance.write_dataset(first, f"{root}/b")
        ds.create_scalar_index("text", "INVERTED", with_position=True)
        ds = lance.write_dataset(second, f"{root}/b", mode="append")
        print("lance", lance.__version__)
        for slop in (0, 1, 2, 3):
            tbl = ds.to_table(
                full_text_query=PhraseQuery("alpha beta gamma", "text", slop=slop),
                columns=["id"],
            )
            ids = sorted(tbl.column("id").to_pylist())
            indexed = [i for i in ids if i < n]
            flat = [i - n for i in ids if i >= n]
            print(f"slop={slop} indexed={indexed} flat={flat}")
    finally:
        shutil.rmtree(root)


if __name__ == "__main__":
    sys.exit(main())
