///|
/// A database entry with independent, immutable key and value bytes.
pub(all) struct Record {
  key : Bytes
  value : Bytes
}

///|
/// A fallible cursor over the physical data region.
struct RecordCursor {
  reader : Reader
  budget : ReadBudget
  mut offset : UInt64
}

///|
/// Starts a sequential record scan with a fresh read budget.
pub fn Reader::records(self : Reader) -> RecordCursor {
  {
    reader: self,
    budget: { limit: self.limits.max_read_bytes, used: 0UL, },
    offset: header_size.to_uint64(),
  }
}

///|
/// Reads the next record in file order. An error exhausts the cursor.
pub fn RecordCursor::next(self : RecordCursor) -> Record? raise CdbError {
  let reader = self.reader
  if self.offset == reader.data_end {
    return None
  }
  errdefer {
    self.offset = reader.data_end
  }
  let key_offset = reader.record_header_end(self.offset)
  let record = reader.record_bounds(self.budget, self.offset, key_offset)
  let limits = reader.limits
  if record.key_length > limits.max_key_bytes.reinterpret_as_uint() {
    raise LimitExceeded("key bytes at offset \{record.key_offset}")
  }
  if record.value_length > limits.max_value_bytes.reinterpret_as_uint() {
    raise LimitExceeded("value bytes at offset \{record.value_offset}")
  }
  let key = self.budget.read(
    reader.source,
    record.key_offset,
    record.key_length.reinterpret_as_int(),
  )
  let value = self.budget.read(
    reader.source,
    record.value_offset,
    record.value_length.reinterpret_as_int(),
  )
  self.offset = record.end
  Some({ key, value, })
}
