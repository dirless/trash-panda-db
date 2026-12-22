require "../spec_helper"

class TrashPandaDBStorageRowCodecTest < TPDBTest
  def test_round_trips_all_value_types
    row : Array(TrashPandaDB::SQL::Value) = [
      nil, true, false, 42_i64, 3.14_f64, "hello", Bytes[1, 2, 3]
    ]
    decoded = TrashPandaDB::Storage::RowCodec.decode(TrashPandaDB::Storage::RowCodec.encode(row))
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
    decoded = TrashPandaDB::Storage::RowCodec.decode(TrashPandaDB::Storage::RowCodec.encode(row))
    assert decoded.all?(&.nil?)
  end

  def test_encodes_rowid_key_in_big_endian_sort_order
    k1 = TrashPandaDB::Storage::RowCodec.encode_key(1_i64)
    k2 = TrashPandaDB::Storage::RowCodec.encode_key(2_i64)
    k100 = TrashPandaDB::Storage::RowCodec.encode_key(100_i64)
    assert (k1 <=> k2) < 0
    assert (k2 <=> k100) < 0
  end

  def test_decode_key_is_inverse_of_encode_key
    [-1_i64, 0_i64, 1_i64, Int64::MAX, Int64::MIN].each do |v|
      assert_equal v, TrashPandaDB::Storage::RowCodec.decode_key(TrashPandaDB::Storage::RowCodec.encode_key(v))
    end
  end
end

