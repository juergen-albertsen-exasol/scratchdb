//! Copy-on-write commit: replace some data files of a table with others in
//! one snapshot.
//!
//! iceberg-rust (rev 90e454aa) commits only appends. Overwrite and
//! rewrite-files actions are open pull requests (#3564, #3585, #3300). This
//! module builds the snapshot from public API only and is meant to be
//! replaced by upstream `RewriteFiles`/overwrite once they merge; callers
//! depend on [`replace_files`] alone.
//!
//! Supports format v2, unpartitioned or partitioned, data manifests only (no
//! delete files: scratchdb never writes them).

use std::collections::{HashMap, HashSet};

use iceberg::spec::{
    DataFile, FormatVersion, MAIN_BRANCH, ManifestContentType, ManifestFile, ManifestListWriter,
    ManifestWriterBuilder, Operation, Snapshot, SnapshotReference,
    SnapshotRetention, SnapshotSummaryCollector, Summary,
};
use iceberg::table::Table;
use iceberg::{Error, ErrorKind, Result, TableRequirement, TableUpdate};
use uuid::Uuid;

use crate::catalog::FileCatalog;

/// Commits a snapshot in which `removed` are no longer part of the table and
/// `added` are. Fails with `CatalogCommitConflicts` if the table changed
/// since `table` was loaded, and with `DataInvalid` if a removed file is not
/// live in `table`.
pub async fn replace_files(
    catalog: &FileCatalog,
    table: &Table,
    removed: &[DataFile],
    added: Vec<DataFile>,
) -> Result<Table> {
    let metadata = table.metadata();
    let v3 = match metadata.format_version() {
        FormatVersion::V2 => false,
        FormatVersion::V3 => true,
        FormatVersion::V1 => {
            return Err(Error::new(ErrorKind::FeatureUnsupported, "format v1"));
        }
    };
    let snapshot_id = new_snapshot_id(table);
    let sequence_number = metadata.next_sequence_number();
    let parent = metadata.current_snapshot();
    let commit_uuid = Uuid::now_v7();
    let metadata_dir = format!("{}/metadata", metadata.location());
    let schema = metadata.current_schema().clone();
    let mut manifest_counter = 0;
    let mut next_manifest_path = || {
        manifest_counter += 1;
        format!("{metadata_dir}/{commit_uuid}-m{manifest_counter}.avro")
    };

    // Carry over manifests that hold none of the removed files; rewrite the
    // others, marking removed files Deleted and keeping the rest Existing.
    let mut to_remove: HashSet<&str> = removed.iter().map(|f| f.file_path()).collect();
    let mut manifests: Vec<ManifestFile> = vec![];
    if let Some(parent) = parent {
        let list = table.manifest_list_reader(parent).load().await?;
        for manifest_file in list.entries() {
            if manifest_file.content != ManifestContentType::Data {
                return Err(Error::new(ErrorKind::FeatureUnsupported, "delete manifests"));
            }
            let manifest = table.manifest_reader().read(manifest_file).await?;
            let hits = manifest
                .entries()
                .iter()
                .any(|e| e.is_alive() && to_remove.contains(e.file_path()));
            if !hits {
                manifests.push(manifest_file.clone());
                continue;
            }
            let spec = metadata
                .partition_spec_by_id(manifest_file.partition_spec_id)
                .ok_or_else(|| Error::new(ErrorKind::DataInvalid, "unknown partition spec"))?;
            let output = table.file_io().new_output(next_manifest_path())?;
            let writer = ManifestWriterBuilder::new(
                output,
                Some(snapshot_id),
                schema.clone(),
                spec.as_ref().clone(),
            );
            let mut writer = if v3 { writer.build_v3_data() } else { writer.build_v2_data() };
            for entry in manifest.entries().iter().filter(|e| e.is_alive()) {
                let data_file = entry.data_file().clone();
                let seq = entry.sequence_number().unwrap_or(0);
                if to_remove.remove(entry.file_path()) {
                    writer.add_delete_file(data_file, seq, entry.file_sequence_number)?;
                } else {
                    let added_by = entry.snapshot_id().unwrap_or(manifest_file.added_snapshot_id);
                    writer.add_existing_file(data_file, added_by, seq, entry.file_sequence_number)?;
                }
            }
            manifests.push(writer.write_manifest_file().await?);
        }
    }
    if !to_remove.is_empty() {
        return Err(Error::new(
            ErrorKind::DataInvalid,
            format!("files to remove are not live in the table: {to_remove:?}"),
        ));
    }

    // One manifest for the added files (default spec; the spike writes
    // unpartitioned files only).
    if !added.is_empty() {
        let output = table.file_io().new_output(next_manifest_path())?;
        let writer = ManifestWriterBuilder::new(
            output,
            Some(snapshot_id),
            schema.clone(),
            metadata.default_partition_spec().as_ref().clone(),
        );
        let mut writer = if v3 { writer.build_v3_data() } else { writer.build_v2_data() };
        for file in &added {
            writer.add_file(file.clone(), sequence_number)?;
        }
        manifests.push(writer.write_manifest_file().await?);
    }

    let manifest_list_path = format!("{metadata_dir}/snap-{snapshot_id}-1-{commit_uuid}.avro");
    let output = table.file_io().new_output(&manifest_list_path)?.writer().await?;
    let parent_id = parent.map(|p| p.snapshot_id());
    // v3 row lineage: new rows get ids from the table's next row id on.
    let first_row_id = metadata.next_row_id();
    let mut list_writer = if v3 {
        ManifestListWriter::v3(output, snapshot_id, parent_id, sequence_number, Some(first_row_id))
    } else {
        ManifestListWriter::v2(output, snapshot_id, parent_id, sequence_number)
    };
    list_writer.add_manifests(manifests.into_iter())?;
    let next_row_id = list_writer.next_row_id();
    list_writer.close().await?;

    let operation = match (removed.is_empty(), added.is_empty()) {
        (true, _) => Operation::Append,
        (false, true) => Operation::Delete,
        (false, false) => Operation::Overwrite,
    };
    let summary = summary(table, operation, removed, &added);
    let snapshot = Snapshot::builder()
        .with_snapshot_id(snapshot_id)
        .with_parent_snapshot_id(parent.map(|p| p.snapshot_id()))
        .with_sequence_number(sequence_number)
        .with_timestamp_ms(now_ms())
        .with_manifest_list(manifest_list_path)
        .with_summary(summary)
        .with_schema_id(metadata.current_schema_id());
    let snapshot = match next_row_id {
        Some(next) => snapshot.with_row_range(first_row_id, next - first_row_id).build(),
        None => snapshot.build(),
    };
    // iceberg keeps `main`'s retention when it commits; the refs are not
    // public, so this resets it to the default. scratchdb never sets one.
    let retention = SnapshotRetention::branch(None, None, None);
    let updates = vec![
        TableUpdate::AddSnapshot { snapshot },
        TableUpdate::SetSnapshotRef {
            ref_name: MAIN_BRANCH.to_string(),
            reference: SnapshotReference::new(snapshot_id, retention),
        },
    ];
    let requirements = vec![
        TableRequirement::UuidMatch { uuid: metadata.uuid() },
        TableRequirement::RefSnapshotIdMatch {
            r#ref: MAIN_BRANCH.to_string(),
            snapshot_id: parent.map(|p| p.snapshot_id()),
        },
    ];
    catalog.commit(table.identifier(), requirements, updates).await
}

/// Snapshot summary with change counts and table totals. iceberg-rust
/// computes totals in a crate-private function, so this does it by hand.
fn summary(table: &Table, operation: Operation, removed: &[DataFile], added: &[DataFile]) -> Summary {
    let metadata = table.metadata();
    let schema = metadata.current_schema().clone();
    let spec = metadata.default_partition_spec().clone();
    let mut collector = SnapshotSummaryCollector::default();
    for f in added {
        collector.add_file(f, schema.clone(), spec.clone());
    }
    for f in removed {
        collector.remove_file(f, schema.clone(), spec.clone());
    }
    let mut props = collector.build();
    let previous = metadata.current_snapshot().map(|s| &s.summary().additional_properties);
    let total = |key: &str, plus: u64, minus: u64| {
        let before: u64 = previous
            .and_then(|p| p.get(key))
            .and_then(|v| v.parse().ok())
            .unwrap_or(0);
        (before + plus).saturating_sub(minus).to_string()
    };
    let rows = |files: &[DataFile]| files.iter().map(|f| f.record_count()).sum::<u64>();
    let bytes = |files: &[DataFile]| files.iter().map(|f| f.file_size_in_bytes()).sum::<u64>();
    let totals: HashMap<String, String> = [
        ("total-data-files", total("total-data-files", added.len() as u64, removed.len() as u64)),
        ("total-records", total("total-records", rows(added), rows(removed))),
        ("total-files-size", total("total-files-size", bytes(added), bytes(removed))),
        ("total-delete-files", "0".to_string()),
        ("total-position-deletes", "0".to_string()),
        ("total-equality-deletes", "0".to_string()),
    ]
    .into_iter()
    .map(|(k, v)| (k.to_string(), v))
    .collect();
    props.extend(totals);
    Summary { operation, additional_properties: props }
}

fn new_snapshot_id(table: &Table) -> i64 {
    loop {
        let (a, b) = Uuid::new_v4().as_u64_pair();
        let id = (a ^ b) as i64 & i64::MAX;
        if table.metadata().snapshot_by_id(id).is_none() {
            return id;
        }
    }
}

fn now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}
