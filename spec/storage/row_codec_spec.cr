require "../spec_helper"

class TrashPandaDBStorageRowCodecTest < TPDBTest
  RC  = TrashPandaDB::Storage::RowCodec
  LE  = IO::ByteFormat::LittleEndian

  private def roundtrip(row : Array(TrashPandaDB::SQL::Value)) : Array(TrashPandaDB::SQL::Value)
    RC.decode(RC.encode(row))
  end

  private def assert_row_equal(expected : Array(TrashPandaDB::SQL::Value), actual : Array(TrashPandaDB::SQL::Value))
    assert_equal expected.size, actual.size
    expected.each_with_index do |exp, i|
      got = actual[i]
      if exp.is_a?(Float64) && exp.nan?
        assert got.is_a?(Float64) && got.nan?, "column #{i}: expected NaN, got #{got.inspect}"
      elsif exp.is_a?(Bytes)
        assert_equal exp.to_a, got.as(Bytes).to_a, "column #{i} blob mismatch"
      else
        assert_equal exp, got, "column #{i} mismatch"
      end
    end
  end

  def test_round_trips_all_value_types
    row : Array(TrashPandaDB::SQL::Value) = [
      nil, true, false, 42_i64, 3.14_f64, "hello", Bytes[1, 2, 3]
    ]
    decoded = RC.decode(RC.encode(row))
    assert_equal row.size, decoded.size
    assert_nil decoded[0]
    assert_equal true, decoded[1]
    assert_equal false, decoded[2]
    assert_equal 42_i64, decoded[3]
    assert_equal 3.14_f64, decoded[4]
    assert_equal "hello", decoded[5]
    assert_equal [1, 2, 3], decoded[6].as(Bytes).to_a
  end

  def test_round_trips_all_null_row
    row = [nil, nil, nil] of TrashPandaDB::SQL::Value
    decoded = RC.decode(RC.encode(row))
    assert decoded.all?(&.nil?)
  end

  def test_encodes_rowid_key_in_big_endian_sort_order
    k1 = RC.encode_key(1_i64)
    k2 = RC.encode_key(2_i64)
    k100 = RC.encode_key(100_i64)
    assert (k1 <=> k2) < 0
    assert (k2 <=> k100) < 0
  end

  def test_decode_key_is_inverse_of_encode_key
    [-1_i64, 0_i64, 1_i64, Int64::MAX, Int64::MIN].each do |v|
      assert_equal v, RC.decode_key(RC.encode_key(v))
    end
  end

  def test_empty_row_round_trips
    assert_equal [] of TrashPandaDB::SQL::Value, roundtrip([] of TrashPandaDB::SQL::Value)
    encoded = RC.encode([] of TrashPandaDB::SQL::Value)
    assert_equal 2, encoded.size
    assert_equal 0_u16, LE.decode(UInt16, encoded[0, 2])
  end

  def test_int64_extremes_round_trip
    row = [Int64::MIN, Int64::MIN + 1, -1_i64, 0_i64, 1_i64, Int64::MAX - 1, Int64::MAX] of TrashPandaDB::SQL::Value
    assert_row_equal row, roundtrip(row)
  end

  def test_float64_special_values_round_trip_bit_exact
    values = [0.0_f64, -0.0_f64, 1.0_f64, -1.0_f64, Float64::MAX, -Float64::MAX,
              Float64::MIN_POSITIVE, -Float64::MIN_POSITIVE, Float64::INFINITY,
              -Float64::INFINITY, Float64::NAN, 3.141592653589793_f64,
              1e-300_f64, 1e300_f64, 2.2250738585072014e-308_f64]
    values.each do |v|
      got = roundtrip([v.as(TrashPandaDB::SQL::Value)])[0].as(Float64)
      if v.nan?
        assert got.nan?
      else
        assert_equal v, got
        vb = Bytes.new(8); LE.encode(v, vb)
        gb = Bytes.new(8); LE.encode(got, gb)
        assert_equal vb.to_a, gb.to_a
      end
    end
  end

  def test_negative_zero_keeps_sign_bit
    got = roundtrip([-0.0_f64.as(TrashPandaDB::SQL::Value)])[0].as(Float64)
    assert_equal 0.0_f64, got
    gb = Bytes.new(8); LE.encode(got, gb)
    assert_equal 0x80_u8, gb[7]
    pos = roundtrip([0.0_f64.as(TrashPandaDB::SQL::Value)])[0].as(Float64)
    pb = Bytes.new(8); LE.encode(pos, pb)
    assert_equal 0_u8, pb[7]
  end

  def test_text_variants_round_trip
    row = ["", "a", "hello world", "héllo wörld ✓ unicode", "tab\tnewline\ncarriage\r",
           "nul\0inside", "emoji 💥", "  padded  "] of TrashPandaDB::SQL::Value
    assert_row_equal row, roundtrip(row)
  end

  def test_blob_variants_round_trip
    row = [Bytes.empty, Bytes[0_u8], Bytes[255_u8, 254_u8, 0_u8, 1_u8],
           Bytes.new(256) { |i| i.to_u8 }] of TrashPandaDB::SQL::Value
    assert_row_equal row, roundtrip(row)
  end

  def test_bool_only_row_round_trips
    row = [true, false, true, true, false] of TrashPandaDB::SQL::Value
    assert_row_equal row, roundtrip(row)
  end

  def test_mixed_row_with_nulls_at_bitmap_boundaries
    [1, 7, 8, 9, 15, 16, 17].each do |n|
      row = Array(TrashPandaDB::SQL::Value).new
      n.times do |i|
        row << (i.even? ? nil.as(TrashPandaDB::SQL::Value) : (i * 10).to_i64.as(TrashPandaDB::SQL::Value))
      end
      assert_row_equal row, roundtrip(row)
    end
  end

  def test_many_columns_round_trip_across_bitmap_bytes
    row = Array(TrashPandaDB::SQL::Value).new
    100.times do |i|
      row << case i % 5
             when 0 then nil.as(TrashPandaDB::SQL::Value)
             when 1 then i.to_i64.as(TrashPandaDB::SQL::Value)
             when 2 then (i * 0.5_f64).as(TrashPandaDB::SQL::Value)
             when 3 then "v#{i}".as(TrashPandaDB::SQL::Value)
             else        Bytes[i.to_u8].as(TrashPandaDB::SQL::Value)
             end
    end
    assert_row_equal row, roundtrip(row)
  end

  def test_large_text_value_round_trips
    big = "x" * 100_000
    assert_row_equal [big.as(TrashPandaDB::SQL::Value)], roundtrip([big.as(TrashPandaDB::SQL::Value)])
    assert_equal big.size + 2 + 1 + 1 + 4, RC.encode([big.as(TrashPandaDB::SQL::Value)]).size
  end

  def test_large_blob_value_round_trips
    big = Bytes.new(100_000) { |i| (i % 251).to_u8 }
    got = roundtrip([big.as(TrashPandaDB::SQL::Value)])[0].as(Bytes)
    assert_equal big.to_a, got.to_a
  end

  def test_overflow_sized_text_at_page_boundaries_round_trips
    [4088, 4096, 8192, 16_384].each do |size|
      text = "y" * size
      assert_row_equal [text.as(TrashPandaDB::SQL::Value)], roundtrip([text.as(TrashPandaDB::SQL::Value)])
    end
  end

  def test_row_count_65535_round_trips_and_65536_overflows
    row = Array(TrashPandaDB::SQL::Value).new(65_535, nil.as(TrashPandaDB::SQL::Value))
    assert_equal 65_535, roundtrip(row).size

    too_many = Array(TrashPandaDB::SQL::Value).new(65_536, nil.as(TrashPandaDB::SQL::Value))
    assert_raises_matching(DB::Error, /too many columns/) { RC.encode(too_many) }
  end

  def test_encoded_layout_for_single_values
    int_bytes = RC.encode([42_i64.as(TrashPandaDB::SQL::Value)])
    assert_equal 1_u16, LE.decode(UInt16, int_bytes[0, 2])
    assert_equal 0_u8, int_bytes[2]
    assert_equal TrashPandaDB::Storage::RowCodec::TAG_INT64, int_bytes[3]
    assert_equal 42_i64, LE.decode(Int64, int_bytes[4, 8])

    null_bytes = RC.encode([nil.as(TrashPandaDB::SQL::Value)])
    assert_equal 1_u8, null_bytes[2]
    assert_equal 3, null_bytes.size

    text_bytes = RC.encode(["hi".as(TrashPandaDB::SQL::Value)])
    assert_equal TrashPandaDB::Storage::RowCodec::TAG_TEXT, text_bytes[3]
    assert_equal 2_u32, LE.decode(UInt32, text_bytes[4, 4])
    assert_equal "hi", String.new(text_bytes[8, 2])
  end

  def test_decode_rejects_empty_input
    assert_raises(DB::Error) { RC.decode(Bytes.empty) }
  end

  def test_decode_rejects_single_byte_input
    assert_raises(DB::Error) { RC.decode(Bytes[1_u8]) }
  end

  def test_decode_rejects_truncated_null_bitmap
    assert_raises(DB::Error) { RC.decode(Bytes[10_u8, 0_u8, 0x01_u8]) }
  end

  def test_decode_rejects_truncated_int_payload
    encoded = RC.encode([42_i64.as(TrashPandaDB::SQL::Value)])
    assert_raises(DB::Error) { RC.decode(encoded[0, encoded.size - 1]) }
    assert_raises(DB::Error) { RC.decode(encoded[0, 3]) }
  end

  def test_decode_rejects_truncated_float_payload
    encoded = RC.encode([3.14_f64.as(TrashPandaDB::SQL::Value)])
    assert_raises(DB::Error) { RC.decode(encoded[0, encoded.size - 4]) }
  end

  def test_decode_rejects_truncated_text_length_prefix
    encoded = RC.encode(["hello".as(TrashPandaDB::SQL::Value)])
    assert_raises(DB::Error) { RC.decode(encoded[0, 5]) }
  end

  def test_decode_rejects_truncated_text_body
    encoded = RC.encode(["hello".as(TrashPandaDB::SQL::Value)])
    assert_raises(DB::Error) { RC.decode(encoded[0, encoded.size - 2]) }
  end

  def test_decode_rejects_truncated_blob_body
    encoded = RC.encode([Bytes[1_u8, 2_u8, 3_u8, 4_u8].as(TrashPandaDB::SQL::Value)])
    assert_raises(DB::Error) { RC.decode(encoded[0, encoded.size - 1]) }
  end

  def test_decode_rejects_missing_tag_byte
    assert_raises(DB::Error) { RC.decode(Bytes[1_u8, 0_u8, 0_u8]) }
  end

  def test_decode_rejects_missing_bool_payload
    encoded = RC.encode([true.as(TrashPandaDB::SQL::Value)])
    assert_raises(DB::Error) { RC.decode(encoded[0, encoded.size - 1]) }
  end

  def test_decode_huge_text_length_raises_instead_of_allocating
    crafted = Bytes[1_u8, 0_u8, 0_u8, TrashPandaDB::Storage::RowCodec::TAG_TEXT]
    len = Bytes.new(4)
    LE.encode(UInt32::MAX, len)
    data = crafted + len
    assert_raises_matching(DB::Error, /corrupt row/) { RC.decode(data) }
  end

  def test_decode_huge_blob_length_raises_instead_of_allocating
    crafted = Bytes[1_u8, 0_u8, 0_u8, TrashPandaDB::Storage::RowCodec::TAG_BLOB]
    len = Bytes.new(4)
    LE.encode(UInt32::MAX, len)
    data = crafted + len
    assert_raises_matching(DB::Error, /corrupt row/) { RC.decode(data) }
  end

  def test_decode_unknown_tag_raises_corrupt_row_error
    data = Bytes[2_u8, 0_u8, 0_u8, 99_u8, TrashPandaDB::Storage::RowCodec::TAG_INT64]
    tail = Bytes.new(8)
    LE.encode(7_i64, tail)
    assert_raises_matching(DB::Error, /corrupt row.*unknown tag byte 99/) { RC.decode(data + tail) }
  end

  def test_decode_rejects_each_unknown_tag_byte
    [0_u8, 6_u8, 100_u8, 255_u8].each do |tag|
      data = Bytes[1_u8, 0_u8, 0_u8, tag]
      assert_raises_matching(DB::Error, /unknown tag byte #{tag}/) { RC.decode(data) }
      assert_raises(DB::Error) { RC.decode(data) }
    end
  end

  def test_decode_length_past_end_of_row_raises_corrupt_row_error
    [5, 100, 65_535].each do |claimed|
      [TrashPandaDB::Storage::RowCodec::TAG_TEXT, TrashPandaDB::Storage::RowCodec::TAG_BLOB].each do |tag|
        len_buf = Bytes.new(4)
        LE.encode(claimed.to_u32, len_buf)
        data = Bytes[1_u8, 0_u8, 0_u8, tag] + len_buf + Bytes[1_u8, 2_u8]
        assert_raises_matching(DB::Error, /length #{claimed} exceeds 2 remaining bytes/) { RC.decode(data) }
      end
    end
  end

  def test_decode_text_with_invalid_utf8_raises_corrupt_row_error
    io = IO::Memory.new
    LE.encode(1_u16, io)
    io.write_byte(0_u8)
    io.write_byte(TrashPandaDB::Storage::RowCodec::TAG_TEXT)
    LE.encode(2_u32, io)
    io.write(Bytes[0xFF_u8, 0xFE_u8])
    assert_raises_matching(DB::Error, /corrupt row.*invalid UTF-8/) { RC.decode(io.to_slice) }
  end

  def test_decode_last_column_truncation_is_detected_in_multi_column_row
    encoded = RC.encode([1_i64.as(TrashPandaDB::SQL::Value), "world".as(TrashPandaDB::SQL::Value)])
    assert_raises_matching(DB::Error, /corrupt row/) { RC.decode(encoded[0, encoded.size - 2]) }
  end

  def test_decode_length_exactly_fitting_remaining_bytes_is_accepted
    io = IO::Memory.new
    LE.encode(2_u16, io)
    io.write_byte(0_u8)
    io.write_byte(TrashPandaDB::Storage::RowCodec::TAG_BLOB)
    LE.encode(3_u32, io)
    io.write(Bytes[1_u8, 2_u8, 3_u8])
    io.write_byte(TrashPandaDB::Storage::RowCodec::TAG_TEXT)
    LE.encode(2_u32, io)
    io.write("hi".to_slice)
    assert_equal [Bytes[1_u8, 2_u8, 3_u8].as(TrashPandaDB::SQL::Value), "hi".as(TrashPandaDB::SQL::Value)], RC.decode(io.to_slice)
  end

  def test_decode_ignores_trailing_bytes_after_row
    encoded = RC.encode([1_i64.as(TrashPandaDB::SQL::Value)]) + Bytes[9_u8, 9_u8, 9_u8]
    assert_equal [1_i64.as(TrashPandaDB::SQL::Value)], RC.decode(encoded)
  end

  def test_decode_zero_column_count_with_stray_bitmap_byte
    assert_equal [] of TrashPandaDB::SQL::Value, RC.decode(Bytes[0_u8, 0_u8])
  end

  def test_decode_handcrafted_legacy_row_matches_current_format
    io = IO::Memory.new
    LE.encode(3_u16, io)
    io.write_byte(0b00000001_u8)
    io.write_byte(TrashPandaDB::Storage::RowCodec::TAG_INT64)
    LE.encode(99_i64, io)
    io.write_byte(TrashPandaDB::Storage::RowCodec::TAG_TEXT)
    LE.encode(5_u32, io)
    io.write("world".to_slice)
    assert_row_equal [nil.as(TrashPandaDB::SQL::Value), 99_i64.as(TrashPandaDB::SQL::Value), "world".as(TrashPandaDB::SQL::Value)], RC.decode(io.to_slice)
  end

  def test_decode_pre_migration_short_row_has_fewer_columns_than_new_schema
    old_row = [1_i64.as(TrashPandaDB::SQL::Value), "hello".as(TrashPandaDB::SQL::Value)] of TrashPandaDB::SQL::Value
    decoded = RC.decode(RC.encode(old_row))
    assert_equal 2, decoded.size
    assert_nil decoded[2]?
    assert_equal "hello", decoded[1]

    new_row = [1_i64.as(TrashPandaDB::SQL::Value), "hello".as(TrashPandaDB::SQL::Value), nil.as(TrashPandaDB::SQL::Value)] of TrashPandaDB::SQL::Value
    assert_row_equal new_row, roundtrip(new_row)
  end

  def test_bool_tag_any_nonzero_byte_decodes_true
    data = Bytes[1_u8, 0_u8, 0_u8, TrashPandaDB::Storage::RowCodec::TAG_BOOL, 0x7F_u8]
    assert_equal true, RC.decode(data)[0]
    zero = Bytes[1_u8, 0_u8, 0_u8, TrashPandaDB::Storage::RowCodec::TAG_BOOL, 0_u8]
    assert_equal false, RC.decode(zero)[0]
  end

  def test_encode_key_orders_within_same_sign_and_nonnegative_range
    nonnegative = [0_i64, 1_i64, 2_i64, 100_i64, Int64::MAX].map { |v| RC.encode_key(v) }
    nonnegative.each_cons(2) do |pair|
      assert (pair[0] <=> pair[1]) < 0
    end
    negatives = [Int64::MIN, -100_i64, -2_i64, -1_i64].map { |v| RC.encode_key(v) }
    negatives.each_cons(2) do |pair|
      assert (pair[0] <=> pair[1]) < 0
    end
    assert (RC.encode_key(-1_i64) <=> RC.encode_key(0_i64)) < 0
    assert (RC.encode_key(Int64::MIN) <=> RC.encode_key(Int64::MAX)) < 0
    assert_equal 8, RC.encode_key(0_i64).size
  end

  def test_encode_key_byte_layout_is_big_endian_with_sign_flip
    key = RC.encode_key(0x0102030405060708_i64)
    assert_equal [0x81_u8, 2_u8, 3_u8, 4_u8, 5_u8, 6_u8, 7_u8, 8_u8], key.to_a
    assert_equal [0x7F_u8] + [0xFF_u8] * 7, RC.encode_key(-1_i64).to_a
    assert_equal 0x80_u8, RC.encode_key(0_i64)[0]
    assert_equal 0x00_u8, RC.encode_key(Int64::MIN)[0]
    # Legacy (pre-v5 raw) encoding still decodes for migration.
    assert_equal(-1_i64, RC.decode_key_legacy(RC.encode_key_legacy(-1_i64)))
    assert_equal [0xFF_u8] * 8, RC.encode_key_legacy(-1_i64).to_a
  end

  def test_decode_key_rejects_short_buffer
    assert_raises_matching(DB::Error, /corrupt rowid key/) { RC.decode_key(Bytes[1_u8, 2_u8]) }
  end

  def test_decode_key_ignores_bytes_beyond_eight
    buf = RC.encode_key(5_i64) + Bytes[9_u8, 9_u8]
    assert_equal 5_i64, RC.decode_key(buf[0, 8])
  end

  def test_index_key_round_trips_rowid_for_int_and_text
    int_key = RC.encode_index_key(42_i64.as(TrashPandaDB::SQL::Value), 7_i64)
    assert_equal 7_i64, RC.decode_index_rowid(int_key)
    assert_equal 17, int_key.size
    assert_equal RC.encode_index_prefix(42_i64.as(TrashPandaDB::SQL::Value)).to_a, int_key[0, 9].to_a
    assert_equal RC.encode_key(7_i64).to_a, int_key[9, 8].to_a

    text_key = RC.encode_index_key("abc".as(TrashPandaDB::SQL::Value), -3_i64)
    assert_equal(-3_i64, RC.decode_index_rowid(text_key))
    assert_equal RC.encode_index_prefix("abc".as(TrashPandaDB::SQL::Value)) + RC.encode_key(-3_i64), text_key
  end

  def test_index_key_multi_column_and_prefix
    key = RC.encode_index_key([10_i64.as(TrashPandaDB::SQL::Value), "xy".as(TrashPandaDB::SQL::Value)] of TrashPandaDB::SQL::Value, 99_i64)
    prefix = RC.encode_index_prefix([10_i64.as(TrashPandaDB::SQL::Value), "xy".as(TrashPandaDB::SQL::Value)] of TrashPandaDB::SQL::Value)
    assert_equal prefix.to_a, key[0, prefix.size].to_a
    assert_equal 99_i64, RC.decode_index_rowid(key)

    empty_key = RC.encode_index_key([] of TrashPandaDB::SQL::Value, 5_i64)
    assert_equal 5_i64, RC.decode_index_rowid(empty_key)
    assert_equal 8, empty_key.size
  end

  def test_index_key_supports_float_null_and_blob
    float_key = RC.encode_index_key(3.14_f64.as(TrashPandaDB::SQL::Value), 1_i64)
    assert_equal 1_i64, RC.decode_index_rowid(float_key)
    assert_equal RC.encode_index_prefix(3.14_f64.as(TrashPandaDB::SQL::Value)) + RC.encode_key(1_i64), float_key

    null_key = RC.encode_index_key(nil.as(TrashPandaDB::SQL::Value), 1_i64)
    assert_equal 1_i64, RC.decode_index_rowid(null_key)
    assert_equal Bytes[0_u8], RC.encode_index_prefix(nil.as(TrashPandaDB::SQL::Value))

    blob_key = RC.encode_index_key(Bytes[1_u8].as(TrashPandaDB::SQL::Value), 1_i64)
    assert_equal 1_i64, RC.decode_index_rowid(blob_key)
    assert_equal RC.encode_index_prefix(Bytes[1_u8].as(TrashPandaDB::SQL::Value)) + RC.encode_key(1_i64), blob_key

    bool_key = RC.encode_index_key(true.as(TrashPandaDB::SQL::Value), 9_i64)
    assert_equal 9_i64, RC.decode_index_rowid(bool_key)
    assert_equal RC.encode_index_key(1_i64.as(TrashPandaDB::SQL::Value), 9_i64), bool_key
  end

  def test_index_key_orders_across_storage_classes
    prefix = ->(v : TrashPandaDB::SQL::Value) { RC.encode_index_prefix(v) }
    null_p = prefix.call(nil.as(TrashPandaDB::SQL::Value))
    assert null_p < prefix.call((-1_i64).as(TrashPandaDB::SQL::Value))
    assert prefix.call((-1_i64).as(TrashPandaDB::SQL::Value)) < prefix.call((0_i64).as(TrashPandaDB::SQL::Value))
    assert prefix.call((-1.5_f64).as(TrashPandaDB::SQL::Value)) < prefix.call((0_i64).as(TrashPandaDB::SQL::Value))
    assert prefix.call((0_i64).as(TrashPandaDB::SQL::Value)) < prefix.call((2_i64).as(TrashPandaDB::SQL::Value))
    assert prefix.call((2_i64).as(TrashPandaDB::SQL::Value)) < prefix.call(2.5_f64.as(TrashPandaDB::SQL::Value))
    assert prefix.call(2.5_f64.as(TrashPandaDB::SQL::Value)) < prefix.call((3_i64).as(TrashPandaDB::SQL::Value))
    assert prefix.call((3_i64).as(TrashPandaDB::SQL::Value)) < prefix.call("a".as(TrashPandaDB::SQL::Value))
    assert prefix.call("a".as(TrashPandaDB::SQL::Value)) < prefix.call("b".as(TrashPandaDB::SQL::Value))
    assert prefix.call("b".as(TrashPandaDB::SQL::Value)) < prefix.call(Bytes[0_u8].as(TrashPandaDB::SQL::Value))
    assert_equal prefix.call((2_i64).as(TrashPandaDB::SQL::Value)), prefix.call(2.0_f64.as(TrashPandaDB::SQL::Value))
    assert_equal prefix.call(false.as(TrashPandaDB::SQL::Value)), prefix.call((0_i64).as(TrashPandaDB::SQL::Value))
    assert_equal prefix.call(Float64::INFINITY.as(TrashPandaDB::SQL::Value)), prefix.call(Float64::NAN.as(TrashPandaDB::SQL::Value))
    assert prefix.call((-Float64::INFINITY).as(TrashPandaDB::SQL::Value)) < prefix.call((Int64::MIN).as(TrashPandaDB::SQL::Value))
    assert prefix.call((Int64::MAX).as(TrashPandaDB::SQL::Value)) < prefix.call(Float64::INFINITY.as(TrashPandaDB::SQL::Value))
  end

  def test_index_key_escapes_embedded_nuls_without_terminator_collision
    a = RC.encode_index_prefix("a\u0000".as(TrashPandaDB::SQL::Value))
    b = RC.encode_index_prefix("a\u0000b".as(TrashPandaDB::SQL::Value))
    c = RC.encode_index_prefix("a".as(TrashPandaDB::SQL::Value))
    assert c < a
    assert a < b
    refute_equal a, b
    blob_a = RC.encode_index_prefix(Bytes[0_u8, 0_u8].as(TrashPandaDB::SQL::Value))
    blob_b = RC.encode_index_prefix(Bytes[0_u8].as(TrashPandaDB::SQL::Value))
    assert blob_b < blob_a
  end

  def test_index_key_legacy_untagged_layout_is_distinguishable_after_migration
    # Pre-v6 keys were raw big-endian Int64 / raw text bytes with a raw
    # two's-complement rowid suffix; the tagged encoding must not collide
    # with either or reuse their order.
    legacy_int = IO::Memory.new.tap { |io| io.write_bytes(42_i64, IO::ByteFormat::BigEndian); io.write_bytes(7_i64, IO::ByteFormat::BigEndian) }.to_slice
    new_int = RC.encode_index_key(42_i64.as(TrashPandaDB::SQL::Value), 7_i64)
    refute_equal legacy_int, new_int
    assert_equal RC.encode_key(7_i64).to_a, new_int[new_int.size - 8, 8].to_a
    # The legacy suffix decodes via decode_key_legacy, which is what makes
    # the open-time index rebuild (not a decode migration) sufficient.
    assert_equal 7_i64, RC.decode_key_legacy(legacy_int[8, 8])
    assert_equal 7_i64, RC.decode_index_rowid(new_int)
  end

  def test_decode_index_rowid_rejects_short_key
    assert_raises_matching(DB::Error, /corrupt index key/) { RC.decode_index_rowid(Bytes[1_u8, 2_u8]) }
  end

  def test_index_key_orders_by_column_then_rowid
    key = ->(col : TrashPandaDB::SQL::Value, rowid : Int64) { RC.encode_index_key(col, rowid) }
    a1 = key.call("a".as(TrashPandaDB::SQL::Value), 1_i64)
    a2 = key.call("a".as(TrashPandaDB::SQL::Value), 2_i64)
    b0 = key.call("b".as(TrashPandaDB::SQL::Value), 0_i64)
    assert (a1 <=> a2) < 0
    assert (a2 <=> b0) < 0
    n1 = key.call((-5_i64).as(TrashPandaDB::SQL::Value), 9_i64)
    n2 = key.call((-5_i64).as(TrashPandaDB::SQL::Value), 10_i64)
    assert (n1 <=> n2) < 0
    m10 = key.call((-10_i64).as(TrashPandaDB::SQL::Value), 0_i64)
    assert (m10 <=> n1) < 0
  end

  def test_index_prefix_terminator_orders_shorter_string_first
    short = RC.encode_index_prefix("a".as(TrashPandaDB::SQL::Value))
    long = RC.encode_index_prefix("aa".as(TrashPandaDB::SQL::Value))
    assert (short <=> long) < 0
    assert_equal 0_u8, short[short.size - 1]
  end

  def test_index_key_empty_string_column_round_trips_rowid
    key = RC.encode_index_key("".as(TrashPandaDB::SQL::Value), -7_i64)
    assert_equal(-7_i64, RC.decode_index_rowid(key))
    assert_equal Bytes[0x20_u8, 0_u8, 0_u8].to_a, RC.encode_index_prefix("".as(TrashPandaDB::SQL::Value)).to_a
  end

  def test_index_key_multi_column_prefix_of_first_column_only
    prefix = RC.encode_index_prefix(10_i64.as(TrashPandaDB::SQL::Value))
    k1 = RC.encode_index_key([10_i64.as(TrashPandaDB::SQL::Value), "x".as(TrashPandaDB::SQL::Value)] of TrashPandaDB::SQL::Value, 1_i64)
    k2 = RC.encode_index_key([10_i64.as(TrashPandaDB::SQL::Value), "y".as(TrashPandaDB::SQL::Value)] of TrashPandaDB::SQL::Value, 2_i64)
    other = RC.encode_index_key([11_i64.as(TrashPandaDB::SQL::Value), "x".as(TrashPandaDB::SQL::Value)] of TrashPandaDB::SQL::Value, 1_i64)
    assert_equal prefix.to_a, k1[0, prefix.size].to_a
    assert_equal prefix.to_a, k2[0, prefix.size].to_a
    refute_equal prefix.to_a, other[0, prefix.size].to_a
    assert (k1 <=> k2) < 0
    assert (k2 <=> other) < 0
    assert_equal 1_i64, RC.decode_index_rowid(k1)
    assert_equal 2_i64, RC.decode_index_rowid(k2)
  end

  def test_decode_index_rowid_exactly_eight_bytes_is_rowid_only
    assert_equal 42_i64, RC.decode_index_rowid(RC.encode_key(42_i64))
    assert_raises_matching(DB::Error, /corrupt index key/) { RC.decode_index_rowid(Bytes.new(7, 1_u8)) }
    assert_raises_matching(DB::Error, /corrupt index key/) { RC.decode_index_rowid(Bytes.empty) }
  end

  def test_encode_index_prefix_empty_array_is_empty
    assert_equal 0, RC.encode_index_prefix([] of TrashPandaDB::SQL::Value).size
  end

  def test_encode_key_negative_and_extreme_ordering
    keys = [Int64::MIN, -1_i64, 0_i64, 1_i64, Int64::MAX].map { |v| RC.encode_key(v) }
    keys.each_cons(2) { |pair| assert (pair[0] <=> pair[1]) < 0, "expected #{pair[0].to_a} < #{pair[1].to_a}" }
    [Int64::MIN, -1_i64, 0_i64, 1_i64, Int64::MAX].each do |v|
      assert_equal v, RC.decode_key(RC.encode_key(v))
    end
  end
  def test_encode_rejects_more_than_65535_columns_with_db_error
    row = Array(TrashPandaDB::SQL::Value).new(65_536, nil.as(TrashPandaDB::SQL::Value))
    assert_raises_matching(DB::Error, /too many columns/) do
      RC.encode(row)
    end
  end

end
