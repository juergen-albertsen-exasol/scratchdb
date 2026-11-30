//! SQL type names (see the sql-types spec), the `typeof()` function, and the
//! Postgres types scratchdb reports for Arrow types (pg-wire, pg-catalog).

use datafusion::arrow::datatypes::DataType;
use datafusion::common::{Result, ScalarValue};
use datafusion::logical_expr::{
    ColumnarValue, ScalarFunctionArgs, ScalarUDFImpl, Signature, Volatility,
};
use postgres_types::Type as PgType;

/// The SQL name scratchdb shows for an Arrow data type, e.g. `INTEGER` for
/// `Int32` or `VARCHAR` for any string representation. Unmapped types fall
/// back to their Arrow name.
pub fn sql_type_name(data_type: &DataType) -> String {
    use DataType as D;
    match data_type {
        D::Null => "NULL".into(),
        D::Boolean => "BOOLEAN".into(),
        D::Int8 => "TINYINT".into(),
        D::Int16 => "SMALLINT".into(),
        D::Int32 => "INTEGER".into(),
        D::Int64 => "BIGINT".into(),
        D::UInt8 => "TINYINT UNSIGNED".into(),
        D::UInt16 => "SMALLINT UNSIGNED".into(),
        D::UInt32 => "INTEGER UNSIGNED".into(),
        D::UInt64 => "BIGINT UNSIGNED".into(),
        D::Float32 => "REAL".into(),
        D::Float64 => "DOUBLE".into(),
        D::Decimal32(p, s) | D::Decimal64(p, s) | D::Decimal128(p, s) | D::Decimal256(p, s) => {
            format!("DECIMAL({p},{s})")
        }
        D::Utf8 | D::LargeUtf8 | D::Utf8View => "VARCHAR".into(),
        D::Binary | D::LargeBinary | D::BinaryView | D::FixedSizeBinary(_) => "BYTEA".into(),
        D::Date32 | D::Date64 => "DATE".into(),
        D::Time32(_) | D::Time64(_) => "TIME".into(),
        D::Timestamp(_, None) => "TIMESTAMP".into(),
        D::Timestamp(_, Some(_)) => "TIMESTAMP WITH TIME ZONE".into(),
        D::Interval(_) => "INTERVAL".into(),
        D::List(f)
        | D::LargeList(f)
        | D::ListView(f)
        | D::LargeListView(f)
        | D::FixedSizeList(f, _) => format!("{}[]", sql_type_name(f.data_type())),
        D::Dictionary(_, value) => sql_type_name(value),
        D::RunEndEncoded(_, value) => sql_type_name(value.data_type()),
        other => other.to_string(),
    }
}

/// The Postgres type a column of `data_type` is sent as over the Postgres
/// wire protocol and reported in `pg_catalog.pg_attribute` (pg-catalog spec
/// "Columns in pg_attribute"): one mapping, so the two cannot disagree.
pub fn pg_type(data_type: &DataType) -> PgType {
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
            .unwrap_or(PgType::TEXT),
        _ => PgType::TEXT,
    }
}

/// Postgres type for a scalar Arrow type; `None` for nested and unmapped types.
fn scalar_type(data_type: &DataType) -> Option<PgType> {
    use DataType as D;
    Some(match data_type {
        D::Boolean => PgType::BOOL,
        D::Int8 | D::Int16 | D::UInt8 => PgType::INT2,
        D::Int32 | D::UInt16 => PgType::INT4,
        D::Int64 | D::UInt32 => PgType::INT8,
        D::UInt64 | D::Decimal32(..) | D::Decimal64(..) | D::Decimal128(..) | D::Decimal256(..) => {
            PgType::NUMERIC
        }
        D::Float16 | D::Float32 => PgType::FLOAT4,
        D::Float64 => PgType::FLOAT8,
        D::Utf8 | D::LargeUtf8 | D::Utf8View => PgType::VARCHAR,
        D::Binary | D::LargeBinary | D::BinaryView | D::FixedSizeBinary(_) => PgType::BYTEA,
        D::Date32 | D::Date64 => PgType::DATE,
        D::Time32(_) | D::Time64(_) => PgType::TIME,
        D::Timestamp(_, None) => PgType::TIMESTAMP,
        D::Timestamp(_, Some(_)) => PgType::TIMESTAMPTZ,
        D::Interval(_) => PgType::INTERVAL,
        D::Dictionary(_, value) => return scalar_type(value),
        D::RunEndEncoded(_, value) => return scalar_type(value.data_type()),
        _ => return None,
    })
}

fn array_of(element: &PgType) -> Option<PgType> {
    Some(match *element {
        PgType::BOOL => PgType::BOOL_ARRAY,
        PgType::INT2 => PgType::INT2_ARRAY,
        PgType::INT4 => PgType::INT4_ARRAY,
        PgType::INT8 => PgType::INT8_ARRAY,
        PgType::NUMERIC => PgType::NUMERIC_ARRAY,
        PgType::FLOAT4 => PgType::FLOAT4_ARRAY,
        PgType::FLOAT8 => PgType::FLOAT8_ARRAY,
        PgType::VARCHAR => PgType::VARCHAR_ARRAY,
        PgType::BYTEA => PgType::BYTEA_ARRAY,
        PgType::DATE => PgType::DATE_ARRAY,
        PgType::TIME => PgType::TIME_ARRAY,
        PgType::TIMESTAMP => PgType::TIMESTAMP_ARRAY,
        PgType::TIMESTAMPTZ => PgType::TIMESTAMPTZ_ARRAY,
        PgType::INTERVAL => PgType::INTERVAL_ARRAY,
        _ => return None,
    })
}

/// The Postgres type modifier (`atttypmod`) for a column of `data_type`:
/// `((precision << 16) | scale) + 4` for decimals, as Postgres encodes
/// `numeric(p,s)`, and `-1` (no modifier) otherwise.
pub fn pg_typmod(data_type: &DataType) -> i32 {
    use DataType as D;
    match data_type {
        D::Decimal32(p, s) | D::Decimal64(p, s) | D::Decimal128(p, s) | D::Decimal256(p, s)
            if *s >= 0 =>
        {
            ((i32::from(*p) << 16) | i32::from(*s)) + 4
        }
        D::Dictionary(_, value) => pg_typmod(value),
        D::RunEndEncoded(_, value) => pg_typmod(value.data_type()),
        _ => -1,
    }
}

/// `typeof(expr)`: the SQL type name of its argument.
#[derive(Debug, PartialEq, Eq, Hash)]
pub(crate) struct TypeOf {
    signature: Signature,
}

impl TypeOf {
    pub(crate) fn new() -> Self {
        Self {
            signature: Signature::any(1, Volatility::Immutable),
        }
    }
}

impl ScalarUDFImpl for TypeOf {
    fn name(&self) -> &str {
        "typeof"
    }

    fn signature(&self) -> &Signature {
        &self.signature
    }

    fn return_type(&self, _arg_types: &[DataType]) -> Result<DataType> {
        Ok(DataType::Utf8)
    }

    fn invoke_with_args(&self, args: ScalarFunctionArgs) -> Result<ColumnarValue> {
        let name = args
            .arg_fields
            .first()
            .map(|f| sql_type_name(f.data_type()))
            .unwrap_or_else(|| "NULL".into());
        Ok(ColumnarValue::Scalar(ScalarValue::Utf8(Some(name))))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use datafusion::arrow::datatypes::{Field, IntervalUnit, TimeUnit};
    use std::sync::Arc;

    #[test]
    fn maps_every_documented_type() {
        let list = |t: DataType| DataType::List(Arc::new(Field::new("item", t, true)));
        let cases = [
            (DataType::Null, "NULL"),
            (DataType::Boolean, "BOOLEAN"),
            (DataType::Int8, "TINYINT"),
            (DataType::Int16, "SMALLINT"),
            (DataType::Int32, "INTEGER"),
            (DataType::Int64, "BIGINT"),
            (DataType::UInt8, "TINYINT UNSIGNED"),
            (DataType::UInt16, "SMALLINT UNSIGNED"),
            (DataType::UInt32, "INTEGER UNSIGNED"),
            (DataType::UInt64, "BIGINT UNSIGNED"),
            (DataType::Float32, "REAL"),
            (DataType::Float64, "DOUBLE"),
            (DataType::Decimal128(10, 2), "DECIMAL(10,2)"),
            (DataType::Utf8, "VARCHAR"),
            (DataType::LargeUtf8, "VARCHAR"),
            (DataType::Utf8View, "VARCHAR"),
            (DataType::Binary, "BYTEA"),
            (DataType::BinaryView, "BYTEA"),
            (DataType::Date32, "DATE"),
            (DataType::Date64, "DATE"),
            (DataType::Time64(TimeUnit::Nanosecond), "TIME"),
            (DataType::Timestamp(TimeUnit::Nanosecond, None), "TIMESTAMP"),
            (
                DataType::Timestamp(TimeUnit::Microsecond, Some("UTC".into())),
                "TIMESTAMP WITH TIME ZONE",
            ),
            (DataType::Interval(IntervalUnit::MonthDayNano), "INTERVAL"),
            (list(DataType::Int64), "BIGINT[]"),
            (list(list(DataType::Utf8)), "VARCHAR[][]"),
            (
                DataType::Dictionary(Box::new(DataType::Int32), Box::new(DataType::Utf8)),
                "VARCHAR",
            ),
        ];
        for (data_type, expected) in cases {
            assert_eq!(sql_type_name(&data_type), expected, "{data_type}");
        }
    }

    #[test]
    fn postgres_types() {
        let list = |t: DataType| DataType::List(Arc::new(Field::new("item", t, true)));
        let cases = [
            (DataType::Int32, PgType::INT4),
            (DataType::UInt64, PgType::NUMERIC),
            (DataType::Utf8View, PgType::VARCHAR),
            (DataType::Decimal128(10, 2), PgType::NUMERIC),
            (list(DataType::Int64), PgType::INT8_ARRAY),
            (list(list(DataType::Int64)), PgType::TEXT),
            (DataType::Duration(TimeUnit::Second), PgType::TEXT),
        ];
        for (data_type, expected) in cases {
            assert_eq!(pg_type(&data_type), expected, "{data_type}");
        }
    }

    #[test]
    fn postgres_type_modifiers() {
        assert_eq!(pg_typmod(&DataType::Decimal128(10, 2)), 655_366);
        assert_eq!(pg_typmod(&DataType::Decimal128(38, 0)), (38 << 16) + 4);
        assert_eq!(pg_typmod(&DataType::Decimal128(5, -2)), -1);
        assert_eq!(pg_typmod(&DataType::Int32), -1);
        assert_eq!(pg_typmod(&DataType::Utf8), -1);
    }

    #[test]
    fn unmapped_types_fall_back_to_arrow_names() {
        assert_eq!(
            sql_type_name(&DataType::Duration(TimeUnit::Second)),
            DataType::Duration(TimeUnit::Second).to_string()
        );
    }
}
