//! Arrow → Postgres result types and value encoding, text and binary
//! (pg-wire spec "Result types", design D7).

use std::error::Error as StdError;
use std::sync::Arc;

use bytes::{BufMut, BytesMut};
use chrono::{DateTime, NaiveDate, NaiveDateTime, NaiveTime, Utc};
use datafusion::arrow::array::{Array, ArrayRef, AsArray, BinaryArray, BooleanArray, StringArray};
use datafusion::arrow::compute::cast;
use datafusion::arrow::datatypes::{
    DataType, Date32Type, Field, Float32Type, Float64Type, Int16Type, Int32Type, Int64Type,
    IntervalMonthDayNanoType, IntervalUnit, Time64MicrosecondType, TimeUnit,
    TimestampMicrosecondType,
};
use datafusion::arrow::util::display::{ArrayFormatter, FormatOptions as ArrowFormat};
use pgwire::api::Type;
use pgwire::types::ToSqlText;
use pgwire::types::format::FormatOptions;
use postgres_types::{IsNull, ToSql, to_sql_checked};

type BoxError = Box<dyn StdError + Sync + Send>;

/// The Postgres type a column of `data_type` is sent as.
pub(crate) fn pg_type(data_type: &DataType) -> Type {
    if let Some(scalar) = scalar_type(data_type) {
        return scalar;
    }
    match data_type {
        DataType::List(f)
        | DataType::LargeList(f)
        | DataType::ListView(f)
        | DataType::LargeListView(f)
        | DataType::FixedSizeList(f, _) => scalar_type(f.data_type())
            .and_then(|t| array_of(&t))
            .unwrap_or(Type::TEXT),
        _ => Type::TEXT,
    }
}

/// Postgres type for a scalar Arrow type; `None` for nested and unmapped types.
fn scalar_type(data_type: &DataType) -> Option<Type> {
    use DataType as D;
    Some(match data_type {
        D::Boolean => Type::BOOL,
        D::Int8 | D::Int16 | D::UInt8 => Type::INT2,
        D::Int32 | D::UInt16 => Type::INT4,
        D::Int64 | D::UInt32 => Type::INT8,
        D::UInt64 | D::Decimal32(..) | D::Decimal64(..) | D::Decimal128(..) | D::Decimal256(..) => {
            Type::NUMERIC
        }
        D::Float16 | D::Float32 => Type::FLOAT4,
        D::Float64 => Type::FLOAT8,
        D::Utf8 | D::LargeUtf8 | D::Utf8View => Type::VARCHAR,
        D::Binary | D::LargeBinary | D::BinaryView | D::FixedSizeBinary(_) => Type::BYTEA,
        D::Date32 | D::Date64 => Type::DATE,
        D::Time32(_) | D::Time64(_) => Type::TIME,
        D::Timestamp(_, None) => Type::TIMESTAMP,
        D::Timestamp(_, Some(_)) => Type::TIMESTAMPTZ,
        D::Interval(_) => Type::INTERVAL,
        D::Dictionary(_, value) => return scalar_type(value),
        D::RunEndEncoded(_, value) => return scalar_type(value.data_type()),
        _ => return None,
    })
}

fn array_of(element: &Type) -> Option<Type> {
    Some(match *element {
        Type::BOOL => Type::BOOL_ARRAY,
        Type::INT2 => Type::INT2_ARRAY,
        Type::INT4 => Type::INT4_ARRAY,
        Type::INT8 => Type::INT8_ARRAY,
        Type::NUMERIC => Type::NUMERIC_ARRAY,
        Type::FLOAT4 => Type::FLOAT4_ARRAY,
        Type::FLOAT8 => Type::FLOAT8_ARRAY,
        Type::VARCHAR => Type::VARCHAR_ARRAY,
        Type::BYTEA => Type::BYTEA_ARRAY,
        Type::DATE => Type::DATE_ARRAY,
        Type::TIME => Type::TIME_ARRAY,
        Type::TIMESTAMP => Type::TIMESTAMP_ARRAY,
        Type::TIMESTAMPTZ => Type::TIMESTAMPTZ_ARRAY,
        Type::INTERVAL => Type::INTERVAL_ARRAY,
        _ => return None,
    })
}

/// The Arrow type a parameter of Postgres type `ty` is read as, for client-
/// declared parameter types the query does not imply.
pub(crate) fn arrow_type(ty: &Type) -> Option<DataType> {
    Some(match *ty {
        Type::BOOL => DataType::Boolean,
        Type::INT2 => DataType::Int16,
        Type::INT4 => DataType::Int32,
        Type::INT8 => DataType::Int64,
        Type::FLOAT4 => DataType::Float32,
        Type::FLOAT8 => DataType::Float64,
        Type::NUMERIC => DataType::Decimal128(38, 10),
        Type::TEXT | Type::VARCHAR | Type::BPCHAR | Type::NAME => DataType::Utf8,
        Type::BYTEA => DataType::Binary,
        Type::DATE => DataType::Date32,
        Type::TIME => DataType::Time64(TimeUnit::Microsecond),
        Type::TIMESTAMP => DataType::Timestamp(TimeUnit::Microsecond, None),
        Type::TIMESTAMPTZ => DataType::Timestamp(TimeUnit::Microsecond, Some("UTC".into())),
        Type::INTERVAL => DataType::Interval(IntervalUnit::MonthDayNano),
        _ => return None,
    })
}

/// One value of a result cell, ready to encode in text or binary format.
#[derive(Debug, Clone, PartialEq)]
pub(crate) enum PgValue {
    Null,
    Bool(bool),
    I16(i16),
    I32(i32),
    I64(i64),
    F32(f32),
    F64(f64),
    /// `numeric` as its decimal text, e.g. `-12.50`.
    Numeric(String),
    Text(String),
    Bytes(Vec<u8>),
    Date(NaiveDate),
    Time(NaiveTime),
    Timestamp(NaiveDateTime),
    TimestampTz(DateTime<Utc>),
    Interval {
        months: i32,
        days: i32,
        micros: i64,
    },
    Array(Vec<PgValue>),
}

fn convert_err(what: &str, e: impl std::fmt::Display) -> BoxError {
    format!("cannot convert {what} for the Postgres wire protocol: {e}").into()
}

/// The values of `array` as `ty` (from [`pg_type`] of the array's type).
pub(crate) fn column_values(array: &ArrayRef, ty: &Type) -> Result<Vec<PgValue>, BoxError> {
    let canonical = |dt: DataType| cast(array, &dt).map_err(|e| convert_err(&ty.to_string(), e));
    let nulls = |i: usize| array.is_null(i);
    let len = array.len();
    let values: Vec<PgValue> = match *ty {
        Type::BOOL => {
            let a = canonical(DataType::Boolean)?;
            let a: &BooleanArray = a.as_boolean();
            (0..len)
                .map(|i| opt(nulls(i), || PgValue::Bool(a.value(i))))
                .collect()
        }
        Type::INT2 => {
            let a = canonical(DataType::Int16)?;
            let a = a.as_primitive::<Int16Type>();
            (0..len)
                .map(|i| opt(nulls(i), || PgValue::I16(a.value(i))))
                .collect()
        }
        Type::INT4 => {
            let a = canonical(DataType::Int32)?;
            let a = a.as_primitive::<Int32Type>();
            (0..len)
                .map(|i| opt(nulls(i), || PgValue::I32(a.value(i))))
                .collect()
        }
        Type::INT8 => {
            let a = canonical(DataType::Int64)?;
            let a = a.as_primitive::<Int64Type>();
            (0..len)
                .map(|i| opt(nulls(i), || PgValue::I64(a.value(i))))
                .collect()
        }
        Type::FLOAT4 => {
            let a = canonical(DataType::Float32)?;
            let a = a.as_primitive::<Float32Type>();
            (0..len)
                .map(|i| opt(nulls(i), || PgValue::F32(a.value(i))))
                .collect()
        }
        Type::FLOAT8 => {
            let a = canonical(DataType::Float64)?;
            let a = a.as_primitive::<Float64Type>();
            (0..len)
                .map(|i| opt(nulls(i), || PgValue::F64(a.value(i))))
                .collect()
        }
        Type::NUMERIC => {
            let a = canonical(DataType::Utf8)?;
            let a: &StringArray = a.as_string();
            (0..len)
                .map(|i| opt(nulls(i), || PgValue::Numeric(a.value(i).to_string())))
                .collect()
        }
        Type::VARCHAR => {
            let a = canonical(DataType::Utf8)?;
            let a: &StringArray = a.as_string();
            (0..len)
                .map(|i| opt(nulls(i), || PgValue::Text(a.value(i).to_string())))
                .collect()
        }
        Type::BYTEA => {
            let a = canonical(DataType::Binary)?;
            let a: &BinaryArray = a.as_binary();
            (0..len)
                .map(|i| opt(nulls(i), || PgValue::Bytes(a.value(i).to_vec())))
                .collect()
        }
        Type::DATE => {
            let a = canonical(DataType::Date32)?;
            let a = a.as_primitive::<Date32Type>();
            let mut out = Vec::with_capacity(len);
            for i in 0..len {
                out.push(if nulls(i) {
                    PgValue::Null
                } else {
                    let d = a
                        .value_as_date(i)
                        .ok_or_else(|| convert_err("date", a.value(i)))?;
                    PgValue::Date(d)
                });
            }
            out
        }
        Type::TIME => {
            let a = canonical(DataType::Time64(TimeUnit::Microsecond))?;
            let a = a.as_primitive::<Time64MicrosecondType>();
            let mut out = Vec::with_capacity(len);
            for i in 0..len {
                out.push(if nulls(i) {
                    PgValue::Null
                } else {
                    let t = a
                        .value_as_time(i)
                        .ok_or_else(|| convert_err("time", a.value(i)))?;
                    PgValue::Time(t)
                });
            }
            out
        }
        Type::TIMESTAMP | Type::TIMESTAMPTZ => {
            let tz = (*ty == Type::TIMESTAMPTZ).then(|| Arc::from("UTC"));
            let a = canonical(DataType::Timestamp(TimeUnit::Microsecond, tz))?;
            let a = a.as_primitive::<TimestampMicrosecondType>();
            let mut out = Vec::with_capacity(len);
            for i in 0..len {
                out.push(if nulls(i) {
                    PgValue::Null
                } else {
                    let ts = DateTime::from_timestamp_micros(a.value(i))
                        .ok_or_else(|| convert_err("timestamp", a.value(i)))?;
                    if *ty == Type::TIMESTAMPTZ {
                        PgValue::TimestampTz(ts)
                    } else {
                        PgValue::Timestamp(ts.naive_utc())
                    }
                });
            }
            out
        }
        Type::INTERVAL => {
            let a = canonical(DataType::Interval(IntervalUnit::MonthDayNano))?;
            let a = a.as_primitive::<IntervalMonthDayNanoType>();
            (0..len)
                .map(|i| {
                    opt(nulls(i), || {
                        let v = a.value(i);
                        PgValue::Interval {
                            months: v.months,
                            days: v.days,
                            micros: v.nanoseconds / 1000,
                        }
                    })
                })
                .collect()
        }
        _ if ty.name().starts_with('_') => {
            let element = match ty.kind() {
                postgres_types::Kind::Array(member) => member.clone(),
                _ => return Err(convert_err("array", ty)),
            };
            let list = canonical(DataType::List(Arc::new(Field::new(
                "item",
                list_element_type(array.data_type()),
                true,
            ))))?;
            let list = list.as_list::<i32>();
            let mut out = Vec::with_capacity(len);
            for i in 0..len {
                out.push(if nulls(i) {
                    PgValue::Null
                } else {
                    PgValue::Array(column_values(&list.value(i), &element)?)
                });
            }
            out
        }
        _ => {
            let options = ArrowFormat::default().with_null("NULL");
            let formatter = ArrayFormatter::try_new(array.as_ref(), &options)
                .map_err(|e| convert_err("value", e))?;
            (0..len)
                .map(|i| opt(nulls(i), || PgValue::Text(formatter.value(i).to_string())))
                .collect()
        }
    };
    Ok(values)
}

fn list_element_type(data_type: &DataType) -> DataType {
    match data_type {
        DataType::List(f)
        | DataType::LargeList(f)
        | DataType::ListView(f)
        | DataType::LargeListView(f)
        | DataType::FixedSizeList(f, _) => f.data_type().clone(),
        other => other.clone(),
    }
}

fn opt(is_null: bool, value: impl FnOnce() -> PgValue) -> PgValue {
    if is_null { PgValue::Null } else { value() }
}

/// Fractional seconds as Postgres prints them: nothing for whole seconds,
/// else up to six digits without trailing zeros.
fn fraction(micros: u32) -> String {
    if micros == 0 {
        return String::new();
    }
    let digits = format!("{micros:06}");
    format!(".{}", digits.trim_end_matches('0'))
}

fn time_text(t: &NaiveTime) -> String {
    use chrono::Timelike;
    format!(
        "{}{}",
        t.format("%H:%M:%S"),
        fraction(t.nanosecond() / 1000)
    )
}

fn timestamp_text(ts: &NaiveDateTime) -> String {
    format!("{} {}", ts.date().format("%Y-%m-%d"), time_text(&ts.time()))
}

fn float_text(v: f64, display: String) -> String {
    if v.is_nan() {
        "NaN".into()
    } else if v.is_infinite() {
        if v > 0.0 {
            "Infinity".into()
        } else {
            "-Infinity".into()
        }
    } else {
        display
    }
}

fn plural(n: i64, unit: &str) -> String {
    if n == 1 || n == -1 {
        format!("{n} {unit}")
    } else {
        format!("{n} {unit}s")
    }
}

/// Postgres' default (`postgres`) interval style.
fn interval_text(months: i32, days: i32, micros: i64) -> String {
    let mut parts = Vec::new();
    let years = months / 12;
    let mons = months % 12;
    if years != 0 {
        parts.push(plural(years.into(), "year"));
    }
    if mons != 0 {
        parts.push(plural(mons.into(), "mon"));
    }
    if days != 0 {
        parts.push(plural(days.into(), "day"));
    }
    if micros != 0 || parts.is_empty() {
        let sign = if micros < 0 { "-" } else { "" };
        let abs = micros.unsigned_abs();
        let secs = abs / 1_000_000;
        let frac = u32::try_from(abs % 1_000_000).unwrap_or(0);
        parts.push(format!(
            "{sign}{:02}:{:02}:{:02}{}",
            secs / 3600,
            (secs / 60) % 60,
            secs % 60,
            fraction(frac)
        ));
    }
    parts.join(" ")
}

/// Whether an array element must be double-quoted in an array literal.
fn needs_quotes(s: &str) -> bool {
    s.is_empty()
        || s.eq_ignore_ascii_case("NULL")
        || s.chars()
            .any(|c| matches!(c, '{' | '}' | ',' | '"' | '\\') || c.is_whitespace())
}

impl PgValue {
    /// Postgres text format; `None` for NULL.
    pub(crate) fn text(&self) -> Option<String> {
        Some(match self {
            PgValue::Null => return None,
            PgValue::Bool(b) => if *b { "t" } else { "f" }.to_string(),
            PgValue::I16(v) => v.to_string(),
            PgValue::I32(v) => v.to_string(),
            PgValue::I64(v) => v.to_string(),
            PgValue::F32(v) => float_text(f64::from(*v), v.to_string()),
            PgValue::F64(v) => float_text(*v, v.to_string()),
            PgValue::Numeric(s) | PgValue::Text(s) => s.clone(),
            PgValue::Bytes(b) => {
                let mut s = String::with_capacity(2 + b.len() * 2);
                s.push_str("\\x");
                for byte in b {
                    s.push_str(&format!("{byte:02x}"));
                }
                s
            }
            PgValue::Date(d) => d.format("%Y-%m-%d").to_string(),
            PgValue::Time(t) => time_text(t),
            PgValue::Timestamp(ts) => timestamp_text(ts),
            PgValue::TimestampTz(ts) => format!("{}+00", timestamp_text(&ts.naive_utc())),
            PgValue::Interval {
                months,
                days,
                micros,
            } => interval_text(*months, *days, *micros),
            PgValue::Array(items) => {
                let parts: Vec<String> = items
                    .iter()
                    .map(|item| match item.text() {
                        None => "NULL".to_string(),
                        Some(s) if needs_quotes(&s) => {
                            format!("\"{}\"", s.replace('\\', "\\\\").replace('"', "\\\""))
                        }
                        Some(s) => s,
                    })
                    .collect();
                format!("{{{}}}", parts.join(","))
            }
        })
    }
}

impl ToSqlText for PgValue {
    fn to_sql_text(
        &self,
        _ty: &Type,
        out: &mut BytesMut,
        _format_options: &FormatOptions,
    ) -> Result<IsNull, BoxError> {
        match self.text() {
            None => Ok(IsNull::Yes),
            Some(s) => {
                out.put_slice(s.as_bytes());
                Ok(IsNull::No)
            }
        }
    }
}

impl ToSql for PgValue {
    fn to_sql(&self, ty: &Type, out: &mut BytesMut) -> Result<IsNull, BoxError> {
        match self {
            PgValue::Null => Ok(IsNull::Yes),
            PgValue::Bool(v) => v.to_sql(ty, out),
            PgValue::I16(v) => v.to_sql(ty, out),
            PgValue::I32(v) => v.to_sql(ty, out),
            PgValue::I64(v) => v.to_sql(ty, out),
            PgValue::F32(v) => v.to_sql(ty, out),
            PgValue::F64(v) => v.to_sql(ty, out),
            PgValue::Numeric(s) => {
                encode_numeric(s, out)?;
                Ok(IsNull::No)
            }
            PgValue::Text(s) => s.as_str().to_sql(ty, out),
            PgValue::Bytes(b) => b.as_slice().to_sql(ty, out),
            PgValue::Date(d) => d.to_sql(ty, out),
            PgValue::Time(t) => t.to_sql(ty, out),
            PgValue::Timestamp(ts) => ts.to_sql(ty, out),
            PgValue::TimestampTz(ts) => ts.to_sql(ty, out),
            PgValue::Interval {
                months,
                days,
                micros,
            } => {
                out.put_i64(*micros);
                out.put_i32(*days);
                out.put_i32(*months);
                Ok(IsNull::No)
            }
            PgValue::Array(items) => items.to_sql(ty, out),
        }
    }

    fn accepts(_ty: &Type) -> bool {
        true
    }

    to_sql_checked!();
}

/// Binary `numeric`: digit count, weight, sign, display scale, then base-10000
/// digits, computed from the decimal text.
fn encode_numeric(text: &str, out: &mut BytesMut) -> Result<(), BoxError> {
    let (negative, digits) = match text.strip_prefix('-') {
        Some(rest) => (true, rest),
        None => (false, text.strip_prefix('+').unwrap_or(text)),
    };
    let (int_part, frac_part) = digits.split_once('.').unwrap_or((digits, ""));
    if !int_part
        .chars()
        .chain(frac_part.chars())
        .all(|c| c.is_ascii_digit())
    {
        return Err(convert_err("numeric", text));
    }
    let int_part = int_part.trim_start_matches('0');
    let dscale = i16::try_from(frac_part.len()).map_err(|e| convert_err("numeric", e))?;

    // Pad to whole groups of four digits on both sides of the point.
    let int_pad = (4 - int_part.len() % 4) % 4;
    let frac_pad = (4 - frac_part.len() % 4) % 4;
    let padded: String = "0".repeat(int_pad) + int_part + frac_part + &"0".repeat(frac_pad);
    let mut groups: Vec<i16> = padded
        .as_bytes()
        .chunks(4)
        .map(|c| c.iter().fold(0i16, |acc, d| acc * 10 + i16::from(d - b'0')))
        .collect();
    let int_groups = (int_part.len() + int_pad) / 4;
    let mut weight = i16::try_from(int_groups).map_err(|e| convert_err("numeric", e))? - 1;
    // Strip leading zero groups (each lowers the weight) and trailing ones.
    let leading = groups.iter().take_while(|g| **g == 0).count();
    groups.drain(..leading);
    weight -= i16::try_from(leading).map_err(|e| convert_err("numeric", e))?;
    while groups.last() == Some(&0) {
        groups.pop();
    }
    if groups.is_empty() {
        weight = 0;
    }
    let ndigits = i16::try_from(groups.len()).map_err(|e| convert_err("numeric", e))?;
    out.put_i16(ndigits);
    out.put_i16(weight);
    out.put_u16(if negative && !groups.is_empty() {
        0x4000
    } else {
        0
    });
    out.put_i16(dscale);
    for g in groups {
        out.put_i16(g);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use datafusion::arrow::array::{Int32Array, ListArray};
    use datafusion::arrow::datatypes::Int32Type as I32;

    #[test]
    fn maps_sql_types() {
        let list = |t: DataType| DataType::List(Arc::new(Field::new("item", t, true)));
        let cases = [
            (DataType::Boolean, Type::BOOL),
            (DataType::Int8, Type::INT2),
            (DataType::UInt8, Type::INT2),
            (DataType::Int16, Type::INT2),
            (DataType::UInt16, Type::INT4),
            (DataType::Int32, Type::INT4),
            (DataType::UInt32, Type::INT8),
            (DataType::Int64, Type::INT8),
            (DataType::UInt64, Type::NUMERIC),
            (DataType::Decimal128(5, 2), Type::NUMERIC),
            (DataType::Float32, Type::FLOAT4),
            (DataType::Float64, Type::FLOAT8),
            (DataType::Utf8View, Type::VARCHAR),
            (DataType::Binary, Type::BYTEA),
            (DataType::Date32, Type::DATE),
            (DataType::Time64(TimeUnit::Nanosecond), Type::TIME),
            (
                DataType::Timestamp(TimeUnit::Nanosecond, None),
                Type::TIMESTAMP,
            ),
            (
                DataType::Timestamp(TimeUnit::Microsecond, Some("+02:00".into())),
                Type::TIMESTAMPTZ,
            ),
            (
                DataType::Interval(IntervalUnit::MonthDayNano),
                Type::INTERVAL,
            ),
            (list(DataType::Int32), Type::INT4_ARRAY),
            (list(DataType::Utf8), Type::VARCHAR_ARRAY),
            (list(list(DataType::Int32)), Type::TEXT),
            (
                DataType::Dictionary(Box::new(DataType::Int32), Box::new(DataType::Utf8)),
                Type::VARCHAR,
            ),
            (DataType::Null, Type::TEXT),
        ];
        for (dt, ty) in cases {
            assert_eq!(pg_type(&dt), ty, "{dt}");
        }
    }

    fn texts(array: ArrayRef) -> Vec<Option<String>> {
        let ty = pg_type(array.data_type());
        column_values(&array, &ty)
            .unwrap_or_else(|e| panic!("{e}"))
            .iter()
            .map(PgValue::text)
            .collect()
    }

    #[test]
    fn text_formats() {
        assert_eq!(
            texts(Arc::new(Int32Array::from(vec![Some(1), None]))),
            vec![Some("1".to_string()), None]
        );
        assert_eq!(
            texts(Arc::new(BooleanArray::from(vec![true, false]))),
            vec![Some("t".to_string()), Some("f".to_string())]
        );
        let list = ListArray::from_iter_primitive::<I32, _, _>(vec![
            Some(vec![Some(1), Some(2), None]),
            None,
            Some(vec![]),
        ]);
        assert_eq!(
            texts(Arc::new(list)),
            vec![Some("{1,2,NULL}".to_string()), None, Some("{}".to_string())]
        );
        let strings = PgValue::Array(vec![
            PgValue::Text("a b".into()),
            PgValue::Text("x".into()),
            PgValue::Text(String::new()),
            PgValue::Text("q\"\\".into()),
            PgValue::Text("null".into()),
        ]);
        assert_eq!(
            strings.text().as_deref(),
            Some(r#"{"a b",x,"","q\"\\","null"}"#)
        );
        let ts = NaiveDate::from_ymd_opt(2024, 1, 2)
            .and_then(|d| d.and_hms_micro_opt(3, 4, 5, 500_000))
            .unwrap_or_default();
        assert_eq!(
            PgValue::Timestamp(ts).text().as_deref(),
            Some("2024-01-02 03:04:05.5")
        );
        assert_eq!(
            PgValue::TimestampTz(ts.and_utc()).text().as_deref(),
            Some("2024-01-02 03:04:05.5+00")
        );
        assert_eq!(
            PgValue::F64(f64::INFINITY).text().as_deref(),
            Some("Infinity")
        );
        assert_eq!(PgValue::F64(1.5).text().as_deref(), Some("1.5"));
        assert_eq!(
            PgValue::Bytes(vec![0xde, 0xad]).text().as_deref(),
            Some("\\xdead")
        );
        let interval = |months, days, micros| {
            PgValue::Interval {
                months,
                days,
                micros,
            }
            .text()
            .unwrap_or_default()
        };
        assert_eq!(
            interval(14, 3, 14_706_000_000),
            "1 year 2 mons 3 days 04:05:06"
        );
        assert_eq!(interval(1, 1, 0), "1 mon 1 day");
        assert_eq!(interval(0, 0, 0), "00:00:00");
        assert_eq!(interval(0, -2, -1_500_000), "-2 days -00:00:01.5");
    }

    fn numeric(text: &str) -> Vec<i16> {
        let mut out = BytesMut::new();
        encode_numeric(text, &mut out).unwrap_or_else(|e| panic!("{e}"));
        out.chunks(2)
            .map(|c| i16::from_be_bytes([c[0], c[1]]))
            .collect()
    }

    #[test]
    fn numeric_binary() {
        // ndigits, weight, sign, dscale, digits...
        assert_eq!(numeric("1.25"), vec![2, 0, 0, 2, 1, 2500]);
        assert_eq!(numeric("-12345.6"), vec![3, 1, 0x4000, 1, 1, 2345, 6000]);
        assert_eq!(numeric("0.00"), vec![0, 0, 0, 2]);
        assert_eq!(numeric("0.0001"), vec![1, -1, 0, 4, 1]);
        assert_eq!(numeric("10000"), vec![1, 1, 0, 0, 1]);
        assert_eq!(
            numeric("18446744073709551615"),
            vec![5, 4, 0, 0, 1844, 6744, 737, 955, 1615]
        );
        let mut out = BytesMut::new();
        assert!(encode_numeric("1e5", &mut out).is_err());
    }
}
