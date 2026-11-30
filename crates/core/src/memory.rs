//! The process-wide memory limit (memory-management spec, memory-limit design
//! D3–D6): a DataFusion memory pool whose limit can change at runtime, shared
//! by table data and queries, plus parsing and formatting of sizes.

use std::collections::HashMap;
use std::fmt;
use std::sync::{Arc, Mutex, MutexGuard};

use datafusion::arrow::array::{Array, ArrayData, ArrayRef, Int64Array};
use datafusion::arrow::buffer::Buffer;
use datafusion::arrow::datatypes::{DataType, Field, Schema};
use datafusion::arrow::record_batch::RecordBatch;
use datafusion::catalog::{TableFunctionArgs, TableFunctionImpl, TableProvider};
use datafusion::common::plan_err;
use datafusion::datasource::MemTable;
use datafusion::error::DataFusionError;
use datafusion::execution::memory_pool::{
    MemoryConsumer, MemoryLimit, MemoryPool, MemoryReservation,
};

use crate::error::{Error, ErrorCategory, Result};

/// Name of the global setting.
pub(crate) const MEMORY_LIMIT: &str = "memory_limit";
/// Consumer names of table data start with this prefix; the pool counts
/// their bytes as held by tables.
pub(crate) const TABLE_CONSUMER_PREFIX: &str = "table:";
/// Smallest accepted limit.
const MIN_LIMIT: usize = 1 << 20;
/// Default limit when total memory cannot be determined (design D6).
const FALLBACK_LIMIT: usize = 4 << 30;
/// Default limit as a percentage of total memory.
const DEFAULT_PERCENT: f64 = 80.0;

/// Total memory available to the process: physical memory, or the cgroup
/// (container) memory limit if lower. `None` if it cannot be determined.
pub(crate) fn total_memory() -> Option<u64> {
    let Ok(mut system) = sysinfo::System::new() else {
        return None;
    };
    system.refresh_memory();
    let physical = system.total_memory();
    let total = match system.cgroup_limits() {
        Some(cgroup) if cgroup.total_memory > 0 => physical.min(cgroup.total_memory),
        _ => physical,
    };
    (total > 0).then_some(total)
}

/// The default limit: 80% of total memory, or 4 GiB if it is unknown.
pub(crate) fn default_limit(total: Option<u64>) -> usize {
    total.map_or(FALLBACK_LIMIT, |t| percent_of(t, DEFAULT_PERCENT))
}

fn percent_of(total: u64, percent: f64) -> usize {
    (total as f64 * (percent / 100.0)).floor() as usize
}

/// Parse a size (memory-management spec, "Memory sizes"). `display` is the
/// value as written, used in error messages.
pub(crate) fn parse_size(text: &str, display: &str, total: Option<u64>) -> Result<usize> {
    let invalid = |reason: &str| {
        Error::new(
            ErrorCategory::Type,
            format!("invalid {MEMORY_LIMIT} {display}: {reason}"),
        )
    };
    let text = text.trim();
    let split = text
        .find(|c: char| !(c.is_ascii_digit() || c == '.'))
        .unwrap_or(text.len());
    let (number, unit) = text.split_at(split);
    let valid_number = {
        let mut parts = number.split('.');
        let int = parts.next().unwrap_or_default();
        let frac = parts.next();
        !int.is_empty()
            && int.bytes().all(|b| b.is_ascii_digit())
            && frac.is_none_or(|f| !f.is_empty() && f.bytes().all(|b| b.is_ascii_digit()))
            && parts.next().is_none()
    };
    if !valid_number {
        return Err(invalid(
            "expected a number of bytes, optionally followed by a unit (e.g. '4GiB', '512MB', '80%')",
        ));
    }
    let value: f64 = number.parse().map_err(|_| invalid("not a number"))?;
    let unit = unit.trim().to_ascii_lowercase();
    let multiplier: f64 = match unit.as_str() {
        "" | "b" => 1.0,
        "kb" => 1e3,
        "mb" => 1e6,
        "gb" => 1e9,
        "tb" => 1e12,
        "kib" => 1024.0,
        "mib" => 1024.0 * 1024.0,
        "gib" => 1024.0 * 1024.0 * 1024.0,
        "tib" => 1024.0 * 1024.0 * 1024.0 * 1024.0,
        "%" => {
            if !(value > 0.0 && value <= 100.0) {
                return Err(invalid(
                    "a percentage must be greater than 0 and at most 100",
                ));
            }
            let Some(total) = total else {
                return Err(invalid(
                    "total memory is unknown, so a percentage cannot be used",
                ));
            };
            return check_min(percent_of(total, value), invalid);
        }
        _ => {
            return Err(invalid(
                "unknown unit; use B, KB, MB, GB, TB, KiB, MiB, GiB, TiB or %",
            ));
        }
    };
    let bytes = (value * multiplier).floor();
    if bytes >= usize::MAX as f64 {
        return Err(invalid("too large"));
    }
    check_min(bytes as usize, invalid)
}

fn check_min(bytes: usize, invalid: impl Fn(&str) -> Error) -> Result<usize> {
    if bytes < MIN_LIMIT {
        Err(invalid("the memory limit must be at least 1 MiB"))
    } else {
        Ok(bytes)
    }
}

/// Format bytes in the largest binary unit in which the value is at least 1,
/// with one decimal place (`953.7 MiB`).
pub(crate) fn format_size(bytes: usize) -> String {
    const UNITS: [&str; 5] = ["B", "KiB", "MiB", "GiB", "TiB"];
    let mut value = bytes as f64;
    let mut unit = 0;
    while unit + 1 < UNITS.len() && value >= 1024.0 {
        value /= 1024.0;
        unit += 1;
    }
    // Rounding to one decimal may reach 1024.0: show the next unit instead.
    if unit + 1 < UNITS.len() && (value * 10.0).round() / 10.0 >= 1024.0 {
        value /= 1024.0;
        unit += 1;
    }
    format!("{value:.1} {}", UNITS[unit])
}

#[derive(Debug, Default)]
struct PoolState {
    limit: usize,
    /// Number of registered consumers that can spill.
    num_spill: usize,
    /// Bytes reserved by consumers that can spill.
    spillable: usize,
    /// Bytes reserved by consumers that cannot spill (including tables).
    unspillable: usize,
    /// Bytes reserved by table data (part of `unspillable`).
    tables: usize,
}

/// A memory pool with the policy of DataFusion's `FairSpillPool` and a limit
/// that can change at runtime (design D3). Consumers that cannot spill (table
/// data first among them) take memory first come, first served; consumers that
/// can spill share the rest evenly.
#[derive(Debug)]
pub(crate) struct ScratchMemoryPool {
    state: Mutex<PoolState>,
    total: Option<u64>,
}

/// A snapshot of the pool's counters, in bytes.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct MemoryUsage {
    pub(crate) limit: usize,
    pub(crate) used: usize,
    pub(crate) used_by_tables: usize,
}

fn is_table(reservation: &MemoryReservation) -> bool {
    reservation
        .consumer()
        .name()
        .starts_with(TABLE_CONSUMER_PREFIX)
}

impl ScratchMemoryPool {
    /// A pool with the default limit for the given total memory.
    pub(crate) fn new(total: Option<u64>) -> Self {
        Self {
            state: Mutex::new(PoolState {
                limit: default_limit(total),
                ..PoolState::default()
            }),
            total,
        }
    }

    fn state(&self) -> MutexGuard<'_, PoolState> {
        self.state.lock().unwrap_or_else(|p| p.into_inner())
    }

    /// Total memory available to the process, as used for percentages.
    pub(crate) fn total_memory(&self) -> Option<u64> {
        self.total
    }

    pub(crate) fn limit(&self) -> usize {
        self.state().limit
    }

    pub(crate) fn usage(&self) -> MemoryUsage {
        let state = self.state();
        MemoryUsage {
            limit: state.limit,
            used: state.spillable + state.unspillable,
            used_by_tables: state.tables,
        }
    }

    /// Change the limit. Fails if table data alone exceeds `limit` (design
    /// D5); memory held by running queries is not considered.
    pub(crate) fn set_limit(&self, limit: usize) -> std::result::Result<(), DataFusionError> {
        let mut state = self.state();
        if limit < state.tables {
            return Err(DataFusionError::ResourcesExhausted(format!(
                "memory limit of {} is below the {} held by tables",
                format_size(limit),
                format_size(state.tables)
            )));
        }
        state.limit = limit;
        Ok(())
    }

    fn exceeded(
        state: &PoolState,
        reservation: &MemoryReservation,
        additional: usize,
    ) -> DataFusionError {
        DataFusionError::ResourcesExhausted(format!(
            "memory limit of {} exceeded: cannot reserve {} more for {} ({} used, {} held by tables)",
            format_size(state.limit),
            format_size(additional),
            reservation.consumer().name(),
            format_size(state.spillable + state.unspillable),
            format_size(state.tables)
        ))
    }
}

impl fmt::Display for ScratchMemoryPool {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "scratchdb(limit: {})", format_size(self.limit()))
    }
}

impl MemoryPool for ScratchMemoryPool {
    fn name(&self) -> &str {
        "scratchdb"
    }

    fn register(&self, consumer: &MemoryConsumer) {
        if consumer.can_spill() {
            self.state().num_spill += 1;
        }
    }

    fn unregister(&self, consumer: &MemoryConsumer) {
        if consumer.can_spill() {
            let mut state = self.state();
            state.num_spill = state.num_spill.saturating_sub(1);
        }
    }

    fn grow(&self, reservation: &MemoryReservation, additional: usize) {
        let mut state = self.state();
        if reservation.consumer().can_spill() {
            state.spillable += additional;
        } else {
            state.unspillable += additional;
            if is_table(reservation) {
                state.tables += additional;
            }
        }
    }

    fn shrink(&self, reservation: &MemoryReservation, shrink: usize) {
        let mut state = self.state();
        if reservation.consumer().can_spill() {
            state.spillable = state.spillable.saturating_sub(shrink);
        } else {
            state.unspillable = state.unspillable.saturating_sub(shrink);
            if is_table(reservation) {
                state.tables = state.tables.saturating_sub(shrink);
            }
        }
    }

    fn try_grow(
        &self,
        reservation: &MemoryReservation,
        additional: usize,
    ) -> datafusion::error::Result<()> {
        let mut state = self.state();
        if reservation.consumer().can_spill() {
            // Spillable consumers share what unspillable ones leave, evenly.
            let spill_available = state.limit.saturating_sub(state.unspillable);
            let share = spill_available
                .checked_div(state.num_spill)
                .unwrap_or(spill_available);
            let total_after = state.spillable + state.unspillable + additional;
            if reservation.size() + additional > share || total_after > state.limit {
                return Err(Self::exceeded(&state, reservation, additional));
            }
            state.spillable += additional;
        } else {
            let available = state
                .limit
                .saturating_sub(state.unspillable + state.spillable);
            if additional > available {
                return Err(Self::exceeded(&state, reservation, additional));
            }
            state.unspillable += additional;
            if is_table(reservation) {
                state.tables += additional;
            }
        }
        Ok(())
    }

    fn reserved(&self) -> usize {
        let state = self.state();
        state.spillable + state.unspillable
    }

    fn memory_limit(&self) -> MemoryLimit {
        MemoryLimit::Finite(self.limit())
    }
}

/// Register a reservation for the data of table `name` (design D7).
pub(crate) fn table_reservation(pool: &Arc<dyn MemoryPool>, name: &str) -> MemoryReservation {
    MemoryConsumer::new(format!("{TABLE_CONSUMER_PREFIX}{name}")).register(pool)
}

/// Memory held by record batches, counting each underlying allocation once.
///
/// `RecordBatch::get_array_memory_size` reports the whole allocation behind
/// every array, so batches that are slices of one large batch (as a scan
/// re-slices stored data to the session's batch size) would each count the
/// full buffer. The counter remembers allocations by their start address and
/// counts only what a batch adds.
#[derive(Debug, Default)]
pub(crate) struct BufferCounter {
    /// Bytes counted so far per allocation (keyed by its start address).
    seen: HashMap<usize, usize>,
}

impl BufferCounter {
    /// Bytes `batch` holds that earlier batches did not.
    pub(crate) fn add(&mut self, batch: &RecordBatch) -> usize {
        let mut added = 0;
        for column in batch.columns() {
            self.visit(&column.to_data(), &mut added);
        }
        added
    }

    /// Bytes held by `batches`, each allocation counted once.
    pub(crate) fn size_of(batches: &[RecordBatch]) -> usize {
        let mut counter = Self::default();
        batches.iter().map(|b| counter.add(b)).sum()
    }

    fn visit(&mut self, data: &ArrayData, added: &mut usize) {
        for buffer in data.buffers() {
            self.count(buffer, added);
        }
        if let Some(nulls) = data.nulls() {
            self.count(nulls.buffer(), added);
        }
        for child in data.child_data() {
            self.visit(child, added);
        }
    }

    fn count(&mut self, buffer: &Buffer, added: &mut usize) {
        // The allocation's capacity; buffers owned elsewhere (e.g. decoded
        // IPC messages) report none, so use the extent this slice proves.
        let size = buffer.capacity().max(buffer.ptr_offset() + buffer.len());
        let counted = self
            .seen
            .entry(buffer.data_ptr().as_ptr() as usize)
            .or_insert(0);
        if size > *counted {
            *added += size - *counted;
            *counted = size;
        }
    }
}

/// Name of the table function reporting memory usage.
pub(crate) const SCRATCHDB_MEMORY: &str = "scratchdb_memory";

/// `scratchdb_memory()`: one row with the limit and current usage in bytes
/// (memory-management spec, "Memory usage through SQL"; design D8). The
/// values are read when the query is planned.
#[derive(Debug)]
pub(crate) struct ScratchdbMemory {
    pub(crate) pool: Arc<ScratchMemoryPool>,
}

impl TableFunctionImpl for ScratchdbMemory {
    fn call_with_args(
        &self,
        args: TableFunctionArgs,
    ) -> datafusion::error::Result<Arc<dyn TableProvider>> {
        if !args.exprs().is_empty() {
            return plan_err!("{SCRATCHDB_MEMORY} takes no arguments");
        }
        let usage = self.pool.usage();
        let as_i64 = |v: usize| i64::try_from(v).unwrap_or(i64::MAX);
        let schema = Arc::new(Schema::new(vec![
            Field::new("memory_limit", DataType::Int64, false),
            Field::new("used", DataType::Int64, false),
            Field::new("used_by_tables", DataType::Int64, false),
            Field::new("available", DataType::Int64, false),
        ]));
        let columns: Vec<ArrayRef> = [
            usage.limit,
            usage.used,
            usage.used_by_tables,
            usage.limit.saturating_sub(usage.used),
        ]
        .into_iter()
        .map(|v| Arc::new(Int64Array::from(vec![as_i64(v)])) as ArrayRef)
        .collect();
        let batch = RecordBatch::try_new(Arc::clone(&schema), columns)?;
        Ok(Arc::new(MemTable::try_new(schema, vec![vec![batch]])?))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const MIB: usize = 1 << 20;
    const GIB: usize = 1 << 30;

    fn parse(text: &str) -> Result<usize> {
        parse_size(text, &format!("'{text}'"), Some(16 * GIB as u64))
    }

    fn ok(text: &str) -> usize {
        parse(text).unwrap_or_else(|e| panic!("{text}: {e}"))
    }

    fn type_error(text: &str) -> String {
        match parse(text) {
            Ok(v) => panic!("{text}: expected an error, got {v}"),
            Err(e) => {
                assert_eq!(e.category, ErrorCategory::Type, "{e}");
                e.message
            }
        }
    }

    #[test]
    fn parses_every_unit_case_insensitively() {
        assert_eq!(ok("1048576"), MIB);
        assert_eq!(ok("1048576b"), MIB);
        assert_eq!(ok("1024 KiB"), MIB);
        assert_eq!(ok("2000kb"), 2_000_000);
        assert_eq!(ok("4MiB"), 4 * MIB);
        assert_eq!(ok("2 mb"), 2_000_000);
        assert_eq!(ok("4GiB"), 4 * GIB);
        assert_eq!(ok("1gb"), 1_000_000_000);
        assert_eq!(ok("1TiB"), 1024 * GIB);
        assert_eq!(ok("1Tb"), 1_000_000_000_000);
        assert_eq!(ok("  8 GIB  "), 8 * GIB);
    }

    #[test]
    fn decimals_round_down() {
        assert_eq!(ok("1.5 GiB"), 1_610_612_736);
        assert_eq!(ok("953.7 MiB"), 1_000_026_931);
        assert_eq!(ok("2.0000001 MB"), 2_000_000);
    }

    #[test]
    fn percentages_of_total_memory() {
        assert_eq!(ok("50%"), 8 * GIB);
        assert_eq!(ok("100%"), 16 * GIB);
        assert_eq!(ok("12.5 %"), 2 * GIB);
        assert!(type_error("0%").contains("'0%'"));
        assert!(type_error("101%").contains("'101%'"));
        let unknown = parse_size("50%", "'50%'", None);
        assert!(unknown.is_err_and(|e| e.category == ErrorCategory::Type));
    }

    #[test]
    fn rejects_invalid_sizes() {
        for text in [
            "lots", "4XB", "-1GB", "", "GiB", "1.GiB", ".5GiB", "1.2.3GiB", "1e9",
        ] {
            assert!(type_error(text).contains(&format!("'{text}'")), "{text}");
        }
    }

    #[test]
    fn minimum_is_one_mib() {
        assert!(type_error("0").contains("1 MiB"));
        assert!(type_error("512KiB").contains("1 MiB"));
        assert!(type_error("1048575").contains("1 MiB"));
        assert_eq!(ok("1MiB"), MIB);
    }

    #[test]
    fn formats_in_the_largest_binary_unit() {
        assert_eq!(format_size(0), "0.0 B");
        assert_eq!(format_size(1023), "1023.0 B");
        assert_eq!(format_size(1024), "1.0 KiB");
        assert_eq!(format_size(MIB - 1), "1.0 MiB");
        assert_eq!(format_size(MIB - 100 * 1024), "924.0 KiB");
        assert_eq!(format_size(1_000_000_000), "953.7 MiB");
        assert_eq!(format_size(4 * GIB), "4.0 GiB");
        assert_eq!(format_size(1024 * GIB), "1.0 TiB");
        assert_eq!(format_size(4096 * 1024 * GIB), "4096.0 TiB");
    }

    #[test]
    fn show_then_set_is_stable() {
        for bytes in [
            MIB,
            1_000_000_000,
            1_610_612_736,
            3 * GIB + 12345,
            1024 * GIB - 1,
        ] {
            let shown = format_size(bytes);
            assert_eq!(format_size(ok(&shown)), shown, "{bytes}");
        }
    }

    #[test]
    fn default_is_80_percent() {
        assert_eq!(default_limit(Some(10 * GIB as u64)), 8 * GIB);
        assert_eq!(default_limit(None), 4 * GIB);
    }

    fn pool(limit: usize) -> Arc<dyn MemoryPool> {
        let pool = ScratchMemoryPool::new(Some(16 * GIB as u64));
        pool.set_limit(limit).unwrap_or_else(|e| panic!("{e}"));
        Arc::new(pool)
    }

    fn usage(pool: &Arc<dyn MemoryPool>) -> MemoryUsage {
        pool.downcast_ref::<ScratchMemoryPool>()
            .unwrap_or_else(|| panic!("not a ScratchMemoryPool"))
            .usage()
    }

    #[test]
    fn spillable_consumers_share_fairly() {
        let pool = pool(100);
        let a = MemoryConsumer::new("a")
            .with_can_spill(true)
            .register(&pool);
        let b = MemoryConsumer::new("b")
            .with_can_spill(true)
            .register(&pool);
        assert!(a.try_grow(50).is_ok());
        assert!(a.try_grow(1).is_err(), "a may not exceed its half");
        assert!(b.try_grow(50).is_ok());
        drop(b);
        assert!(a.try_grow(50).is_ok(), "alone, a may use everything");
        assert_eq!(usage(&pool).used, 100);
    }

    #[test]
    fn unspillable_first_and_tables_counted() {
        let pool = pool(100);
        let table = table_reservation(&pool, "t");
        let spiller = MemoryConsumer::new("sort")
            .with_can_spill(true)
            .register(&pool);
        assert!(table.try_grow(60).is_ok());
        assert!(spiller.try_grow(41).is_err());
        assert!(spiller.try_grow(40).is_ok());
        assert!(table.try_grow(1).is_err());
        let err = table
            .try_grow(1)
            .err()
            .map(|e| e.to_string())
            .unwrap_or_default();
        assert!(err.contains("memory limit"), "{err}");
        assert_eq!(
            usage(&pool),
            MemoryUsage {
                limit: 100,
                used: 100,
                used_by_tables: 60
            }
        );
        table.shrink(10);
        drop(spiller);
        assert_eq!(
            usage(&pool),
            MemoryUsage {
                limit: 100,
                used: 50,
                used_by_tables: 50
            }
        );
        drop(table);
        assert_eq!(
            usage(&pool),
            MemoryUsage {
                limit: 100,
                used: 0,
                used_by_tables: 0
            }
        );
    }

    #[test]
    fn limit_cannot_drop_below_table_data() {
        let pool = pool(4 * MIB);
        let scratch = pool
            .downcast_ref::<ScratchMemoryPool>()
            .unwrap_or_else(|| panic!("not a ScratchMemoryPool"));
        let table = table_reservation(&pool, "t");
        let query = MemoryConsumer::new("q").register(&pool);
        table.grow(2 * MIB);
        query.grow(MIB);
        let err = scratch.set_limit(2 * MIB - 1).err().map(|e| e.to_string());
        assert!(err.is_some_and(|e| e.contains("memory limit")));
        assert_eq!(scratch.limit(), 4 * MIB);
        // Query memory does not count: 2 MiB of tables + 1 MiB of query > 2 MiB.
        assert!(scratch.set_limit(2 * MIB).is_ok());
        assert_eq!(scratch.limit(), 2 * MIB);
    }

    #[test]
    fn concurrent_reservations_never_exceed_the_limit() {
        let pool = pool(1000);
        let handles: Vec<_> = (0..8)
            .map(|i| {
                let pool = Arc::clone(&pool);
                std::thread::spawn(move || {
                    let r = MemoryConsumer::new(format!("c{i}")).register(&pool);
                    for _ in 0..1000 {
                        let _ = r.try_grow(7);
                    }
                    r
                })
            })
            .collect();
        // Keep every reservation alive while summing.
        let reservations: Vec<MemoryReservation> = handles
            .into_iter()
            .map(|h| h.join().unwrap_or_else(|_| panic!("thread panicked")))
            .collect();
        let sizes: usize = reservations.iter().map(MemoryReservation::size).sum();
        assert!(sizes <= 1000 && sizes > 1000 - 7, "{sizes}");
        assert_eq!(usage(&pool).used, sizes);
    }
}

#[cfg(test)]
mod buffer_counter_tests {
    use super::*;

    fn batch(values: Vec<i64>) -> RecordBatch {
        let column: ArrayRef = Arc::new(Int64Array::from(values));
        RecordBatch::try_from_iter([("v", column)]).unwrap_or_else(|e| panic!("{e}"))
    }

    #[test]
    fn slices_of_one_batch_count_once() {
        let whole = batch((0..100_000).collect());
        let full = BufferCounter::size_of(std::slice::from_ref(&whole));
        assert!(full >= 800_000, "{full}");
        let slices: Vec<RecordBatch> = (0..10).map(|i| whole.slice(i * 10_000, 10_000)).collect();
        assert_eq!(BufferCounter::size_of(&slices), full);
        assert!(
            slices
                .iter()
                .map(RecordBatch::get_array_memory_size)
                .sum::<usize>()
                > 5 * full
        );
    }

    #[test]
    fn separate_batches_add_up() {
        let a = batch((0..1000).collect());
        let b = batch((0..1000).collect());
        let one = BufferCounter::size_of(std::slice::from_ref(&a));
        assert_eq!(BufferCounter::size_of(&[a, b]), 2 * one);
    }

    #[test]
    fn null_buffers_count() {
        let with_nulls: ArrayRef = Arc::new(Int64Array::from(vec![Some(1), None]));
        let without: ArrayRef = Arc::new(Int64Array::from(vec![1, 2]));
        let size = |a: ArrayRef| {
            let b = RecordBatch::try_from_iter([("v", a)]).unwrap_or_else(|e| panic!("{e}"));
            BufferCounter::size_of(&[b])
        };
        assert!(size(with_nulls) > size(without));
    }
}
