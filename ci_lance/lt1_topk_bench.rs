// Scratch measurement for LT1 (not part of the commit). Copied into
// rust/lance/examples/ by ci_lance/job.sh and built with the same profile on
// `main` and on the branch:
//   lt1_topk_bench create <dir>
//   lt1_topk_bench warm <dir> <runs>            warm medians, every case
//   lt1_topk_bench plans <dir> [k...]           explain + analyze, every case or these k
//   lt1_topk_bench once <dir> <name> <k> [analyze]   one run in a fresh process
// The dataset: 1M rows, `id` int64, `x` float64 (pseudo-random), `vector`
// FixedSizeList<float32, 256>. `<dir>/plain.lance` uses default row ids,
// `<dir>/stable.lance` has stable row ids enabled.

#![allow(clippy::print_stdout)]

use std::sync::Arc;
use std::time::Instant;

use arrow_array::{
    ArrayRef, FixedSizeListArray, Float32Array, Float64Array, Int64Array, RecordBatch,
    RecordBatchIterator,
};
use arrow_schema::{DataType, Field, Schema as ArrowSchema};
use lance::dataset::scanner::{ColumnOrdering, Scanner};
use lance::dataset::{Dataset, WriteParams};
use lance_arrow::FixedSizeListArrayExt;

const ROWS: u64 = 1_000_000;
const BATCH: u64 = 10_000;
const DIM: i32 = 256;
const KS: [i64; 7] = [10, 1_000, 10_000, 30_000, 100_000, 300_000, 1_000_000];

fn mix(mut z: u64) -> u64 {
    z = z.wrapping_add(0x9E37_79B9_7F4A_7C15);
    z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    z ^ (z >> 31)
}

fn schema() -> Arc<ArrowSchema> {
    Arc::new(ArrowSchema::new(vec![
        Field::new("id", DataType::Int64, false),
        Field::new("x", DataType::Float64, false),
        Field::new(
            "vector",
            DataType::FixedSizeList(Arc::new(Field::new("item", DataType::Float32, true)), DIM),
            false,
        ),
    ]))
}

fn batch(start: u64) -> RecordBatch {
    let ids = (start..start + BATCH).map(|i| i as i64).collect::<Vec<_>>();
    let xs = (start..start + BATCH)
        .map(|i| (mix(i) >> 11) as f64 / (1u64 << 53) as f64)
        .collect::<Vec<_>>();
    let values = (start * DIM as u64..(start + BATCH) * DIM as u64)
        .map(|i| (mix(i ^ 0xABCD) >> 40) as f32 / (1u32 << 24) as f32)
        .collect::<Vec<_>>();
    let vectors =
        FixedSizeListArray::try_new_from_values(Float32Array::from(values), DIM).unwrap();
    RecordBatch::try_new(
        schema(),
        vec![
            Arc::new(Int64Array::from(ids)) as ArrayRef,
            Arc::new(Float64Array::from(xs)) as ArrayRef,
            Arc::new(vectors) as ArrayRef,
        ],
    )
    .unwrap()
}

async fn create(dir: &str) {
    for (name, stable) in [("plain", false), ("stable", true)] {
        let reader = RecordBatchIterator::new(
            (0..ROWS / BATCH).map(|b| Ok(batch(b * BATCH))),
            schema(),
        );
        let params = WriteParams {
            enable_stable_row_ids: stable,
            ..Default::default()
        };
        let ds = Dataset::write(reader, format!("{dir}/{name}.lance").as_str(), Some(params))
            .await
            .unwrap();
        println!(
            "{name}: rows={} fragments={} stable_row_ids={}",
            ds.count_rows(None).await.unwrap(),
            ds.get_fragments().len(),
            ds.manifest().uses_stable_row_ids()
        );
    }
}

fn scanner(ds: &Dataset, columns: &[&str], limit: i64) -> Scanner {
    let mut scan = ds.scan();
    scan.project(columns)
        .unwrap()
        .order_by(Some(vec![ColumnOrdering::asc_nulls_first("x".to_string())]))
        .unwrap()
        .limit(Some(limit), None)
        .unwrap();
    scan
}

/// Time one query; return the time, the row count, the first ids and an
/// order-sensitive hash of every id (to compare results across builds).
async fn run_once(ds: &Dataset, columns: &[&str], limit: i64) -> (f64, usize, Vec<i64>, u64) {
    let scan = scanner(ds, columns, limit);
    let start = Instant::now();
    let batch = scan.try_into_batch().await.unwrap();
    let ms = start.elapsed().as_secs_f64() * 1000.0;
    let ids = batch["id"]
        .as_any()
        .downcast_ref::<Int64Array>()
        .unwrap()
        .values();
    let mut hash = 0xcbf2_9ce4_8422_2325_u64;
    for id in ids.iter() {
        hash = (hash ^ (*id as u64)).wrapping_mul(0x0100_0000_01b3);
    }
    (
        ms,
        batch.num_rows(),
        ids.iter().take(5).copied().collect(),
        hash,
    )
}

fn cases(name: &str) -> Vec<(String, Vec<&'static str>, i64)> {
    let mut cases = KS
        .iter()
        .map(|k| (format!("k={k} id,x,vector"), vec!["id", "x", "vector"], *k))
        .collect::<Vec<_>>();
    if name == "plain" {
        cases.insert(1, ("k=10 id,x".to_string(), vec!["id", "x"], 10));
    }
    cases
}

async fn open(dir: &str, name: &str) -> Dataset {
    Dataset::open(format!("{dir}/{name}.lance").as_str())
        .await
        .unwrap()
}

async fn warm(dir: &str, runs: usize) {
    for name in ["plain", "stable"] {
        let ds = open(dir, name).await;
        for (label, columns, limit) in cases(name) {
            // Warm the page cache and the dataset's caches.
            run_once(&ds, &columns, limit).await;
            let mut times = Vec::with_capacity(runs);
            let mut last = (0, Vec::new(), 0);
            for _ in 0..runs {
                let (ms, rows, ids, hash) = run_once(&ds, &columns, limit).await;
                times.push(ms);
                last = (rows, ids, hash);
            }
            let mut sorted = times.clone();
            sorted.sort_by(|a, b| a.partial_cmp(b).unwrap());
            println!(
                "WARM | {name} | {label} | runs={runs} | median_ms={:.1} | min_ms={:.1} | max_ms={:.1} | rows={} | first_ids={:?} | ids_hash={:016x} | all_ms={:?}",
                sorted[sorted.len() / 2],
                sorted[0],
                sorted[sorted.len() - 1],
                last.0,
                last.1,
                last.2,
                times.iter().map(|t| (t * 10.0).round() / 10.0).collect::<Vec<_>>()
            );
        }
    }
}

async fn plans(dir: &str, only: &[i64]) {
    for name in ["plain", "stable"] {
        let ds = open(dir, name).await;
        for (label, columns, limit) in cases(name) {
            if !only.is_empty() && (!only.contains(&limit) || columns.len() != 3) {
                continue;
            }
            let scan = scanner(&ds, &columns, limit);
            println!("==== {name} {label} explain_plan(verbose)");
            println!("{}", scan.explain_plan(true).await.unwrap());
            println!("==== {name} {label} analyze_plan (warm)");
            println!("{}", scan.analyze_plan().await.unwrap());
        }
    }
}

async fn once(dir: &str, name: &str, limit: i64, analyze: bool) {
    let ds = open(dir, name).await;
    let columns = ["id", "x", "vector"];
    if analyze {
        let scan = scanner(&ds, &columns, limit);
        let start = Instant::now();
        let plan = scan.analyze_plan().await.unwrap();
        let ms = start.elapsed().as_secs_f64() * 1000.0;
        println!("COLD_ANALYZE | {name} | k={limit} | ms={ms:.1}\n{plan}");
    } else {
        let (ms, rows, ids, hash) = run_once(&ds, &columns, limit).await;
        println!(
            "COLD | {name} | k={limit} | ms={ms:.1} | rows={rows} | first_ids={ids:?} | ids_hash={hash:016x}"
        );
    }
}

#[tokio::main]
async fn main() {
    let args = std::env::args().collect::<Vec<_>>();
    match args[1].as_str() {
        "create" => create(&args[2]).await,
        "warm" => warm(&args[2], args[3].parse().unwrap()).await,
        "plans" => {
            let only = args[3..]
                .iter()
                .map(|k| k.parse().unwrap())
                .collect::<Vec<i64>>();
            plans(&args[2], &only).await
        }
        "once" => {
            once(
                &args[2],
                &args[3],
                args[4].parse().unwrap(),
                args.get(5).is_some_and(|mode| mode == "analyze"),
            )
            .await
        }
        other => panic!("unknown mode {other}"),
    }
}
