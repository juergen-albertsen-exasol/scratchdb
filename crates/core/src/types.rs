//! SQL type names (see the sql-types spec) and the `typeof()` function.

use datafusion::arrow::datatypes::DataType;
use datafusion::common::{Result, ScalarValue};
use datafusion::logical_expr::{
    ColumnarValue, ScalarFunctionArgs, ScalarUDFImpl, Signature, Volatility,
};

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
    fn unmapped_types_fall_back_to_arrow_names() {
        assert_eq!(
            sql_type_name(&DataType::Duration(TimeUnit::Second)),
            DataType::Duration(TimeUnit::Second).to_string()
        );
    }
}
