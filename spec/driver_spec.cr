require "./spec_helper"

class DriverTest < TPDBTest
  def test_should_register_trashpanda_name
    assert_equal TrashPandaDB::Driver, DB.driver_class("trashpanda")
  end

  def test_should_get_filename_from_uri
    skip "should get filename from uri"
    # SQLite3 uses percent-encoded :memory: URIs — trashpanda uses trashpanda::memory: instead
  end

  def test_should_use_database_option_as_file_to_open
    with_db do |db|
      assert db.checkout.is_a?(TrashPandaDB::Connection)
      assert File.exists?(DB_FILENAME)
    end
  end
end

