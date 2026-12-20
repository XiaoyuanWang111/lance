// Ad hoc checks for LT1; not part of the commit.
#![allow(clippy::print_stdout)]
use std::sync::Arc;

use arrow_ord::sort::{SortColumn, lexsort_to_indices};
use arrow_select::take::take_record_batch;
use arrow_array::types::Int32Type;
use arrow_array::cast::AsArray;
use arrow_array::{ArrayRef, Int32Array, RecordBatch, RecordBatchIterator, StringArray};
use lance_arrow::RecordBatchExt;
use lance_core::datatypes::BlobHandling;
use lance_file::version::LanceFileVersion;

use lance::blob::{BlobArrayBuilder, blob_field};
use lance::dataset::scanner::{ColumnOrdering, MaterializationStyle};
use lance::dataset::{Dataset, WriteParams};

async fn blob_dataset() -> Dataset {
    let mut blobs = BlobArrayBuilder::new(6);
    for payload in [b"two".as_slice(), b"one", b"four", b"three", b"six", b"five"] {
        blobs.push_bytes(payload).unwrap();
    }
    let batch = arrow_array::record_batch!(("id", Int32, [2, 1, 4, 3, 6, 5]))
        .unwrap()
        .try_with_column(blob_field("blob", true), blobs.finish().unwrap())
        .unwrap();
    let schema = batch.schema();
    Dataset::write(
        RecordBatchIterator::new([Ok(batch)], schema),
        "memory://",
        Some(WriteParams {
            data_storage_version: Some(LanceFileVersion::Stable),
            max_rows_per_file: 2,
            ..Default::default()
        }),
    )
    .await
    .unwrap()
}

fn blob_bytes(id: i32) -> &'static [u8] {
    match id {
        1 => b"one",
        2 => b"two",
        3 => b"three",
        4 => b"four",
        5 => b"five",
        6 => b"six",
        _ => unreachable!(),
    }
}

#[tokio::test]
async fn lt1_adhoc_blob_all_binary_top_k() {
    let dataset = blob_dataset().await;
    for (ascending, scoped) in [(true, false), (false, false), (true, true), (false, true)] {
        let mut scan = dataset.scan();
        if scoped {
            scan.with_fragments(vec![dataset.get_fragments()[1].metadata().clone()]);
        }
        scan.project(&["id", "blob"])
            .unwrap()
            .blob_handling(BlobHandling::AllBinary)
            .order_by(Some(vec![ColumnOrdering {
                column_name: "id".into(),
                ascending,
                nulls_first: false,
            }]))
            .unwrap()
            .limit(Some(2), Some(1))
            .unwrap();
        let plan = scan.explain_plan(true).await.unwrap();
        println!("blob all_binary ascending={ascending} scoped={scoped}\n{plan}");
        let result = scan.try_into_batch().await.unwrap();
        let ids = result["id"].as_primitive::<Int32Type>().values().to_vec();
        let expected_ids = match (ascending, scoped) {
            (true, false) => vec![2, 3],
            (false, false) => vec![5, 4],
            (true, true) => vec![4],
            (false, true) => vec![3],
        };
        assert_eq!(ids, expected_ids, "ascending={ascending} scoped={scoped}");
        let blob = result["blob"].as_binary::<i64>();
        for (row, id) in ids.iter().enumerate() {
            assert_eq!(blob.value(row), blob_bytes(*id), "row {row}");
        }
    }
}

#[tokio::test]
async fn lt1_adhoc_blob_descriptions_top_k_matches_full_sort() {
    let dataset = blob_dataset().await;
    let mut full = dataset.scan();
    full.project(&["id", "blob"])
        .unwrap()
        .order_by(Some(vec![ColumnOrdering::asc_nulls_first("id".into())]))
        .unwrap();
    let full = full.try_into_batch().await.unwrap();
    let mut scan = dataset.scan();
    scan.project(&["id", "blob"])
        .unwrap()
        .order_by(Some(vec![ColumnOrdering::asc_nulls_first("id".into())]))
        .unwrap()
        .limit(Some(3), Some(2))
        .unwrap();
    let plan = scan.explain_plan(true).await.unwrap();
    println!("{plan}");
    // Blob descriptions are read early; nothing is deferred, so no row id is added.
    assert!(plan.contains("projection=[id, blob]") && plan.contains("row_id=false"), "{plan}");
    assert!(!plan.contains("source=stream"), "{plan}");
    assert_eq!(scan.try_into_batch().await.unwrap(), full.slice(2, 3));
}

#[tokio::test]
async fn lt1_adhoc_wide_string_sort_key_stays_in_read() {
    let ids = Int32Array::from_iter_values(0..200);
    let keys = StringArray::from_iter_values((0..200).map(|i| format!("{:04}{}", (i * 37) % 200, "k".repeat(64))));
    let payload = StringArray::from_iter_values((0..200).map(|i| format!("{i}{}", "p".repeat(200))));
    let batch = RecordBatch::try_from_iter([
        ("id", Arc::new(ids) as ArrayRef),
        ("key", Arc::new(keys) as ArrayRef),
        ("payload", Arc::new(payload) as ArrayRef),
    ])
    .unwrap();
    let dataset = Dataset::write(
        RecordBatchIterator::new([Ok(batch.clone())], batch.schema()),
        "memory://",
        Some(WriteParams {
            max_rows_per_file: 64,
            ..Default::default()
        }),
    )
    .await
    .unwrap();
    for (projection, style) in [
        (vec!["id", "payload"], MaterializationStyle::Heuristic),
        (vec!["id", "key", "payload"], MaterializationStyle::AllLate),
    ] {
        let mut scan = dataset.scan();
        scan.project(&projection)
            .unwrap()
            .materialization_style(style)
            .order_by(Some(vec![ColumnOrdering::asc_nulls_first("key".into())]))
            .unwrap()
            .limit(Some(4), None)
            .unwrap();
        let plan = scan.explain_plan(true).await.unwrap();
        println!("{plan}");
        // The sort key is read by the scan; only `payload` is taken, after the limit.
        assert_eq!(plan.matches("source=stream").count(), 1, "{plan}");
        let result = scan.try_into_batch().await.unwrap();
        let mut all = dataset.scan();
        all.project(&projection).unwrap();
        let all = all.try_into_batch().await.unwrap();
        let mut keyed = dataset.scan();
        keyed.project(&["key"]).unwrap();
        let keyed = keyed.try_into_batch().await.unwrap();
        let order = lexsort_to_indices(
            &[SortColumn {
                values: keyed["key"].clone(),
                options: None,
            }],
            None,
        )
        .unwrap();
        let expected = take_record_batch(&all, &order).unwrap().slice(0, 4);
        assert_eq!(result, expected);
    }
}

#[tokio::test]
async fn lt1_adhoc_deleted_rows_and_legacy_keep_one_pass() {
    for version in [LanceFileVersion::Stable, LanceFileVersion::Legacy] {
        let data = lance_datagen::gen_batch()
            .col("i", lance_datagen::array::step::<Int32Type>())
            .col(
                "vector",
                lance_datagen::array::rand_vec::<arrow_array::types::Float32Type>(
                    lance_datagen::Dimension::from(16),
                ),
            )
            .into_reader_rows(
                lance_datagen::RowCount::from(100),
                lance_datagen::BatchCount::from(1),
            );
        let mut dataset = Dataset::write(
            data,
            "memory://",
            Some(WriteParams {
                data_storage_version: Some(version),
                ..Default::default()
            }),
        )
        .await
        .unwrap();
        dataset.delete("i = 5").await.unwrap();
        for (include_deleted, style) in [
            (false, MaterializationStyle::Heuristic),
            (true, MaterializationStyle::AllLate),
            (true, MaterializationStyle::Heuristic),
        ] {
            if include_deleted && version == LanceFileVersion::Legacy {
                continue;
            }
            let mut scan = dataset.scan();
            scan.order_by(Some(vec![ColumnOrdering::desc_nulls_last("i".into())]))
                .unwrap()
                .limit(Some(3), None)
                .unwrap()
                .materialization_style(style);
            if include_deleted {
                scan.with_row_id().include_deleted_rows();
            }
            let plan = scan.explain_plan(true).await.unwrap();
            println!("{version:?} include_deleted={include_deleted}\n{plan}");
            let takes = plan.contains("source=stream") || plan.contains("Take");
            assert_eq!(
                takes,
                version != LanceFileVersion::Legacy && !include_deleted,
                "{plan}"
            );
            let result = scan.try_into_batch().await.unwrap();
            assert_eq!(result.num_rows(), 3);
        }
    }
}

#[tokio::test]
async fn lt1_adhoc_row_address_key() {
    let data = lance_datagen::gen_batch()
        .col("i", lance_datagen::array::step::<Int32Type>())
        .col(
            "vector",
            lance_datagen::array::rand_vec::<arrow_array::types::Float32Type>(
                lance_datagen::Dimension::from(16),
            ),
        )
        .into_reader_rows(
            lance_datagen::RowCount::from(100),
            lance_datagen::BatchCount::from(2),
        );
    let dataset = Dataset::write(
        data,
        "memory://",
        Some(WriteParams {
            max_rows_per_file: 64,
            enable_stable_row_ids: true,
            ..Default::default()
        }),
    )
    .await
    .unwrap();
    let mut full = dataset.scan();
    full.with_row_address()
        .order_by(Some(vec![ColumnOrdering::desc_nulls_last("i".into())]))
        .unwrap();
    let full = full.try_into_batch().await.unwrap();
    let mut scan = dataset.scan();
    scan.with_row_address()
        .order_by(Some(vec![ColumnOrdering::desc_nulls_last("i".into())]))
        .unwrap()
        .limit(Some(5), Some(7))
        .unwrap();
    let plan = scan.explain_plan(true).await.unwrap();
    println!("{plan}");
    assert!(plan.contains("source=stream(_rowaddr)"), "{plan}");
    assert_eq!(scan.try_into_batch().await.unwrap(), full.slice(7, 5));
}
