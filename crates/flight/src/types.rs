//! Arrow types on the wire (flight-sql spec "Arrow result types", design D7):
//! view types become their plain equivalents, because not every Flight SQL
//! client reads `Utf8View` and `BinaryView`.

use std::sync::Arc;

use datafusion::arrow::compute::cast;
use datafusion::arrow::datatypes::{DataType, Field, FieldRef, Fields, Schema, SchemaRef};
use datafusion::arrow::error::ArrowError;
use datafusion::arrow::record_batch::{RecordBatch, RecordBatchOptions};

/// The type sent for `ty`: view types replaced, also inside nested types.
pub(crate) fn wire_type(ty: &DataType) -> DataType {
    match ty {
        DataType::Utf8View => DataType::Utf8,
        DataType::BinaryView => DataType::Binary,
        DataType::List(f) => DataType::List(wire_field(f)),
        DataType::ListView(f) => DataType::List(wire_field(f)),
        DataType::LargeList(f) => DataType::LargeList(wire_field(f)),
        DataType::LargeListView(f) => DataType::LargeList(wire_field(f)),
        DataType::FixedSizeList(f, n) => DataType::FixedSizeList(wire_field(f), *n),
        DataType::Struct(fields) => DataType::Struct(wire_fields(fields)),
        DataType::Map(f, sorted) => DataType::Map(wire_field(f), *sorted),
        DataType::Dictionary(k, v) => DataType::Dictionary(k.clone(), Box::new(wire_type(v))),
        other => other.clone(),
    }
}

fn wire_field(field: &FieldRef) -> FieldRef {
    Arc::new(
        Field::new(
            field.name(),
            wire_type(field.data_type()),
            field.is_nullable(),
        )
        .with_metadata(field.metadata().clone()),
    )
}

fn wire_fields(fields: &Fields) -> Fields {
    fields.iter().map(wire_field).collect()
}

/// The schema sent for `schema`.
pub(crate) fn wire_schema(schema: &Schema) -> SchemaRef {
    Arc::new(Schema::new_with_metadata(
        wire_fields(schema.fields()),
        schema.metadata().clone(),
    ))
}

/// `batch` with the columns of the announced `schema` (same column count),
/// cast where types differ.
pub(crate) fn to_wire(batch: &RecordBatch, schema: &SchemaRef) -> Result<RecordBatch, ArrowError> {
    if batch.schema_ref() == schema {
        return Ok(batch.clone());
    }
    if batch.num_columns() != schema.fields().len() {
        return Err(ArrowError::SchemaError(format!(
            "result has {} columns, but {} were announced",
            batch.num_columns(),
            schema.fields().len()
        )));
    }
    let columns = batch
        .columns()
        .iter()
        .zip(schema.fields())
        .map(|(column, field)| {
            if column.data_type() == field.data_type() {
                Ok(Arc::clone(column))
            } else {
                cast(column, field.data_type())
            }
        })
        .collect::<Result<Vec<_>, _>>()?;
    RecordBatch::try_new_with_options(
        Arc::clone(schema),
        columns,
        &RecordBatchOptions::new().with_row_count(Some(batch.num_rows())),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use datafusion::arrow::array::{Array, ArrayRef, ListBuilder, StringViewBuilder, StructArray};

    #[test]
    fn views_become_plain_types() {
        assert_eq!(wire_type(&DataType::Utf8View), DataType::Utf8);
        assert_eq!(wire_type(&DataType::BinaryView), DataType::Binary);
        assert_eq!(wire_type(&DataType::Int32), DataType::Int32);
    }

    #[test]
    fn nested_views_are_replaced() {
        let list = DataType::List(Arc::new(Field::new("item", DataType::Utf8View, true)));
        assert_eq!(
            wire_type(&list),
            DataType::List(Arc::new(Field::new("item", DataType::Utf8, true)))
        );
        let st = DataType::Struct(Fields::from(vec![
            Field::new("a", DataType::Utf8View, true),
            Field::new("b", list, true),
        ]));
        let DataType::Struct(fields) = wire_type(&st) else {
            panic!("not a struct");
        };
        assert_eq!(fields[0].data_type(), &DataType::Utf8);
        assert_eq!(
            fields[1].data_type(),
            &DataType::List(Arc::new(Field::new("item", DataType::Utf8, true)))
        );
    }

    #[test]
    fn batches_are_cast_to_the_wire_schema() -> Result<(), ArrowError> {
        let mut builder = ListBuilder::new(StringViewBuilder::new());
        builder.values().append_value("a");
        builder.values().append_null();
        builder.append(true);
        let list: ArrayRef = Arc::new(builder.finish());
        let st: ArrayRef = Arc::new(StructArray::from(vec![(
            Arc::new(Field::new("l", list.data_type().clone(), true)),
            Arc::clone(&list),
        )]));
        let schema = Arc::new(Schema::new(vec![
            Field::new("l", list.data_type().clone(), true),
            Field::new("s", st.data_type().clone(), true),
        ]));
        let batch = RecordBatch::try_new(Arc::clone(&schema), vec![list, st])?;
        let wire = wire_schema(&schema);
        let out = to_wire(&batch, &wire)?;
        assert_eq!(out.schema(), wire);
        assert_eq!(out.num_rows(), 1);
        assert_eq!(
            out.column(0).data_type(),
            &DataType::List(Arc::new(Field::new("item", DataType::Utf8, true)))
        );
        Ok(())
    }
}
