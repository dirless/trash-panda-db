require "./spec_helper"

class TrashPandaDBStorageCatalogTest < TPDBTest
  def test_round_trips_a_table_schema
    # Create a temporary file-backed pager
    with_tmp_path do |path|
      pager = TrashPandaDB::Storage::Pager.new(path)

      # Create a table with schema
      cols = [
        TrashPandaDB::SQL::ColSchema.new("id", "INTEGER", false),
        TrashPandaDB::SQL::ColSchema.new("name", "TEXT", false),
      ]
      schema = TrashPandaDB::SQL::TableSchema.new("users", cols, ["id"])
      table = TrashPandaDB::SQL::Table.new(schema)
      table.next_rowid = 5_i64

      # Create a btree for this table
      root = TrashPandaDB::Storage::BTree.create(pager)
      btrees = {"users" => TrashPandaDB::Storage::BTree.new(pager, root)}

      # Save catalog
      TrashPandaDB::Storage::Catalog.save(pager, {"users" => table}, btrees)
      pager.commit

      # Reopen and load
      pager2 = TrashPandaDB::Storage::Pager.new(path)
      result = TrashPandaDB::Storage::Catalog.load(pager2)
      entries = result[:tables]

      assert_equal 1, entries.size
      assert entries.has_key?("users")
      info = entries["users"]
      assert_equal "users", info[:schema].name
      assert_equal 2, info[:schema].cols.size
      assert_equal "id", info[:schema].cols[0].name
      assert_equal "name", info[:schema].cols[1].name
      assert_equal 5_i64, info[:next_rowid]
      assert_equal root, info[:root_page]

      pager.close
      pager2.close
    end
  end
end

