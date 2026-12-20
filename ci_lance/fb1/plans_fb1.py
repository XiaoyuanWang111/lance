"""Print the physical plan of each phrase query on one dataset, to diff two builds.

Usage: python -I plans_fb1.py <uri> <phrase>[:slop] ...
"""

import sys

import lance
from lance.query import PhraseQuery


def main():
    ds = lance.dataset(sys.argv[1])
    for arg in sys.argv[2:]:
        text, _, slop = arg.partition(":")
        query = PhraseQuery(text, "text", slop=int(slop) if slop else 0)
        for limit in [10, 100, None]:
            plan = ds.scanner(
                columns=["_score"], with_row_id=True, full_text_query=query, limit=limit
            ).explain_plan(verbose=True)
            print(f"== {arg} limit={limit}")
            print(plan.strip())


if __name__ == "__main__":
    main()
