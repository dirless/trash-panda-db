require "json"
require "./constants"
require "./durability"
require "./pager"
require "./btree"
require "./catalog"
require "./row_codec"
require "../sql/database"

module TrashPandaDB::Storage
  # One-shot migration of the retired v1 JSON storage format (file header
  # version DB_VERSION_JSON, pre-0.5.0) into the current B-tree format.
  #
  # A v1 file is a 64-byte header followed by whole pages whose concatenated
  # bytes are one JSON document: {"version":1,"tables":[{"name":...,
  # "col_names":[...],"col_types":[...],"col_not_nulls":[...],"pk_idx":N,
  # "auto_pk":bool,"rows":[[...]]}]}.  A surviving "<path>-wal" from a v1
  # build holds page-sized frames (8-byte page_no/flags headers, legacy frame
  # layout) chunking the same document; committed frames overlay the main
  # file exactly as the old Pager read them.
  #
  # Migration builds a brand-new current-format file beside the original,
  # checkpointing and fsyncing it before it replaces anything. The swap is
  # fsync + atomic rename + parent-dir fsync, and the stale v1 WAL is removed
  # and the directory fsynced again, so a crash at any point leaves either
  # the intact v1 pair or the intact current file, never a mixture.
  module Migration
    V1_WAL_HEADER_SIZE = 32_i64
    V1_WAL_FRAME_HEADER_SIZE = 8
    V1_WAL_FRAME_COMMIT = 1_u32

    # Migration outcome: number of tables and rows written.
    record Result, tables : Int32, rows : Int64

    # Migrates the v1 file at `path` in place. Raises DB::Error (leaving the
    # original untouched) unless `path` is a v1 file with a parseable payload.
    def self.migrate_v1_file(path : String) : Result
      # D-07: refuse a symlinked source (main or WAL) before any
      # File.read/rename/delete below can be redirected through it.
      # The swap renames/deletes are pathname-based by nature; the
      # residual TOCTOU window is covered by the documented trust
      # assumption that the DB directory is not attacker-writable
      # (see Durability.verify_regular_file).
      Durability.reject_symlink(path)
      raise DB::Error.new("no such file: #{path}") unless File.exists?(path)

      wal_path = "#{path}-wal"
      Durability.reject_symlink(wal_path) if File.exists?(wal_path)
      stale_wal = "#{path}.migrate-old-wal"
      # Recover an interrupted swap: if the previous attempt renamed the v1
      # WAL aside but crashed before installing the new main file, put it back
      # so this retry reads the uncheckpointed v1 frames instead of losing them.
      if !File.exists?(wal_path) && File.exists?(stale_wal) && v1_file?(path)
        File.rename(stale_wal, wal_path)
        Durability.fsync_dir(path)
      end

      # D-04: probe the header (12 bytes) first, then stat-reject oversized
      # main/WAL files before File.read pulls either into memory.  The
      # 1,000,000-page limit used to be checked only after the whole file
      # was already in RAM.
      unless v1_file?(path)
        # Preserve read_v1_payload's specific refusal messages for the
        # common non-v1 cases (bad magic / wrong version / too short):
        # it raises for each of them before reading any page payload.
        _page_count, payload = read_v1_payload(path)
      end
      if (sz = File.size(path)) > V1_MAX_FILE_SIZE
        raise DB::Error.new("corrupt v1 file: file size #{sz} exceeds maximum of #{V1_MAX_FILE_SIZE} bytes (1,000,000 pages plus header)")
      end
      if File.exists?(wal_path) && !File.directory?(wal_path) && (wsz = File.size(wal_path)) > V1_MAX_WAL_SIZE
        raise DB::Error.new("corrupt v1 WAL: file size #{wsz} exceeds maximum of #{V1_MAX_WAL_SIZE} bytes")
      end

      _page_count, payload = read_v1_payload(path)
      parsed = parse_v1_payload(payload)

      tmp_path = "#{path}.migrate-tmp"
      cleanup_migrate_tmp(tmp_path)
      begin
        result = write_current_format(tmp_path, parsed)
      rescue ex
        cleanup_migrate_tmp(tmp_path)
        raise ex
      end

      # H-17: install new main file (with its WAL already checkpointed away
      # by write_current_format+close) BEFORE deleting the old WAL.  A crash
      # before the unlink leaves a stale v1 WAL beside a v7 main file; the
      # new WAL replay validates magic/CRC and the stale frames are from a
      # different generation -- to avoid replaying them, checkpoint in
      # write_current_format removed its own WAL, and we rename the new
      # main first, fsync dir, then delete old WAL + fsync dir.  If a crash
      # leaves the stale WAL, Pager open will replay v1-era frames whose
      # CRCs (v4 layout differs) fail and are truncated -- but committed
      # new-format frames could be clobbered.  Stronger: move stale WAL
      # aside by rename to a .migrate-old name before installing, fsync,
      # then delete after install.  Rename is atomic; crash either side
      # keeps one complete WAL under a known name.
      had_wal = File.exists?(wal_path)
      File.rename(wal_path, stale_wal) if had_wal
      Durability.fsync_dir(path) if had_wal
      begin
        File.rename(tmp_path, path)
        Durability.fsync_dir(path)
      rescue ex
        File.rename(stale_wal, wal_path) rescue nil
        Durability.fsync_dir(path) rescue nil
        raise ex
      end
      # New DB installed durably; drop its (empty, checkpointed) temp WAL,
      # any recreated live WAL, and the stale generation.
      File.delete(wal_path) rescue nil
      File.delete("#{tmp_path}-wal") rescue nil
      File.delete(stale_wal) rescue nil
      Durability.fsync_dir(path)
      result
    end

    private def self.v1_file?(path : String) : Bool
      return false unless File.exists?(path)
      return false if File.directory?(path)
      return false if File.size(path) < DB_HEADER_SIZE
      buf = Bytes.new(12)
      File.open(path, "rb") { |f| f.read_fully?(buf) }
      return false unless String.new(buf[0, 8]) == DB_MAGIC
      IO::ByteFormat::LittleEndian.decode(UInt32, buf[8, 4]) == DB_VERSION_JSON
    rescue
      false
    end

    # Reads the effective v1 page image (main file pages overlaid by any
    # committed v1 WAL frames) and returns [page_count, payload bytes].
    # The main file is read directly rather than through Pager, which refuses
    # v1 headers; the WAL replay mirrors the retired v1 WAL (frames are
    # committed by a frame with the commit flag, later frames win).
    private def self.read_v1_payload(path : String) : Tuple(UInt32, Bytes)
      raw = File.read(path)
      if raw.bytesize < DB_HEADER_SIZE
        raise DB::Error.new("not a TrashPandaDB v1 file (shorter than the 64-byte header)")
      end
      header = raw.to_slice[0, DB_HEADER_SIZE]
      magic = String.new(header[DB_MAGIC_OFFSET, 8])
      unless magic == DB_MAGIC
        raise DB::Error.new("not a TrashPandaDB file (bad magic)")
      end
      version = IO::ByteFormat::LittleEndian.decode(UInt32, header[DB_VER_OFFSET, 4])
      unless version == DB_VERSION_JSON
        raise DB::Error.new(
          "not a v1 (JSON storage) file: format version is #{version}; " \
          "only v1 files can be migrated with this path")
      end

      pages = Hash(UInt32, Bytes).new
      file_page_count = IO::ByteFormat::LittleEndian.decode(UInt32, header[DB_PGCOUNT_OFFSET, 4])
      max_pages_from_size = raw.bytesize > DB_HEADER_SIZE ? ((raw.bytesize - DB_HEADER_SIZE + PAGE_SIZE - 1) // PAGE_SIZE).to_u32 : 0_u32
      if file_page_count > max_pages_from_size && file_page_count > 4096_u32
        raise DB::Error.new("corrupt v1 file: header claims #{file_page_count} pages but file holds #{max_pages_from_size} pages")
      end
      file_page_count = max_pages_from_size if file_page_count > max_pages_from_size
      raise DB::Error.new("corrupt v1 file: page count #{file_page_count} exceeds resource limit") if file_page_count > 1_000_000_u32
      append_file_pages(pages, raw, file_page_count)

      page_count = file_page_count
      wal_path = "#{path}-wal"
      if File.exists?(wal_path) && !File.directory?(wal_path)
        wal_page_count = apply_v1_wal(pages, wal_path)
        page_count = wal_page_count if wal_page_count > page_count
      end

      payload_io = IO::Memory.new
      page_count.times do |i|
        page_no = (i + 1).to_u32
        if page = pages[page_no]?
          payload_io.write(page)
        else
          payload_io.write(Bytes.new(PAGE_SIZE.to_i))
        end
      end
      {page_count, payload_io.to_slice}
    end

    private def self.append_file_pages(pages : Hash(UInt32, Bytes), raw : String, page_count : UInt32) : Nil
      page_count.times do |i|
        offset = DB_HEADER_SIZE.to_i + i * PAGE_SIZE.to_i
        break if offset >= raw.bytesize
        page = Bytes.new(PAGE_SIZE.to_i)
        chunk = raw.byte_slice(offset, PAGE_SIZE.to_i)
        chunk.to_slice.copy_to(page)
        pages[(i + 1).to_u32] = page
      end
    end

    # Returns the highest committed page. Corrupt or torn frames past the
    # last commit are ignored, matching the old replay: only committed
    # frames ever overlaid the main file.
    private def self.apply_v1_wal(pages : Hash(UInt32, Bytes), wal_path : String) : UInt32
      highest = 0_u32
      if File.size(wal_path) > 0 && File.size(wal_path) < V1_WAL_HEADER_SIZE
        raise DB::Error.new("corrupt v1 WAL: nonempty file shorter than the #{V1_WAL_HEADER_SIZE}-byte header")
      end
      File.open(wal_path) do |f|
        next highest if f.size < V1_WAL_HEADER_SIZE
        header = Bytes.new(8)
        f.read_fully?(header)
        raise DB::Error.new("corrupt v1 WAL: bad magic") unless String.new(header) == WAL_MAGIC
        f.seek(V1_WAL_HEADER_SIZE)

        pending = Hash(UInt32, Bytes).new
        frame_size = V1_WAL_FRAME_HEADER_SIZE + PAGE_SIZE.to_i
        while f.pos + frame_size <= f.size
          fh = Bytes.new(V1_WAL_FRAME_HEADER_SIZE)
          f.read_fully?(fh)
          page_no = IO::ByteFormat::LittleEndian.decode(UInt32, fh[0, 4])
          flags = IO::ByteFormat::LittleEndian.decode(UInt32, fh[4, 4])
          break if page_no > 1_000_000_u32
          data = Bytes.new(PAGE_SIZE.to_i)
          f.read_fully?(data)
          pending[page_no] = data if page_no != 0
          if (flags & V1_WAL_FRAME_COMMIT) != 0
            pending.each do |no, page|
              pages[no] = page
              highest = no if no > highest
            end
            pending.clear
          end
        end
      end
      highest
    end

    private def self.parse_v1_payload(payload : Bytes) : Array(NamedTuple(table: SQL::Table, rows: Array(Array(SQL::Value)), rowids: Array(Int64)))
      # The JSON document is the payload trimmed of trailing page padding
      # (NUL bytes) and surrounding whitespace, exactly as the v1 reader did.
      trim_len = payload.size
      while trim_len > 0 && payload[trim_len - 1] == 0_u8
        trim_len -= 1
      end
      json_string = String.new(payload[0, trim_len]).strip
      if json_string.empty?
        # A v1 file that never held data (header only, or all-zero pages)
        # migrates to an empty current-format database.
        return [] of NamedTuple(table: SQL::Table, rows: Array(Array(SQL::Value)), rowids: Array(Int64))
      end
      unless json_string.starts_with?('{')
        raise DB::Error.new("corrupt v1 file: page payload is not a JSON document")
      end

      begin
        doc = JSON.parse(json_string)
      rescue ex : JSON::Error
        raise DB::Error.new("corrupt v1 file: invalid JSON payload (#{ex.message})")
      end
      raise DB::Error.new("corrupt v1 file: top-level JSON value is not an object") unless doc.raw.is_a?(Hash)
      version = doc["version"]?.try(&.as_i64?)
      unless version == DB_VERSION_JSON.to_i64
        raise DB::Error.new("corrupt v1 file: payload version is #{version.inspect}, expected #{DB_VERSION_JSON}")
      end
      tables_json = doc["tables"]?.try(&.as_a?)
      raise DB::Error.new("corrupt v1 file: missing tables array") unless tables_json

      tables_json.map do |table_json|
        raise DB::Error.new("corrupt v1 file: table entry is not an object") unless table_json.raw.is_a?(Hash)
        convert_table(table_json)
      end
    end

    private def self.convert_table(table_json : JSON::Any) : NamedTuple(table: SQL::Table, rows: Array(Array(SQL::Value)), rowids: Array(Int64))
      name = required_string(table_json, "name")
      col_names = required_string_array(table_json, "col_names")
      col_types = required_string_array(table_json, "col_types")
      col_not_nulls = table_json["col_not_nulls"]?.try(&.as_a?) || raise DB::Error.new("corrupt v1 file: table '#{name}' missing col_not_nulls")
      unless col_names.size == col_types.size == col_not_nulls.size
        raise DB::Error.new("corrupt v1 file: table '#{name}' column metadata lengths disagree")
      end

      cols = Array(SQL::ColSchema).new
      col_names.each_with_index do |col_name, i|
        not_null = col_not_nulls[i].as_bool?
        raise DB::Error.new("corrupt v1 file: table '#{name}' col_not_nulls is not a boolean array") if not_null.nil?
        cols << SQL::ColSchema.new(col_name, col_types[i], not_null.not_nil!)
      end

      pk_idx = table_json["pk_idx"]?.try(&.as_i64?) || -1_i64
      pk_names = (pk_idx >= 0 && pk_idx < cols.size) ? [cols[pk_idx.to_i].name] : [] of String
      schema = SQL::TableSchema.new(name, cols, pk_names)

      rows_json = table_json["rows"]?.try(&.as_a?) || raise DB::Error.new("corrupt v1 file: table '#{name}' missing rows")
      rows = Array(Array(SQL::Value)).new
      rowids = Array(Int64).new
      seen_rowids = Set(Int64).new
      next_rowid = 1_i64
      rows_json.each_with_index do |row_json, r|
        cells = row_json.as_a? || raise DB::Error.new("corrupt v1 file: table '#{name}' row #{r} is not an array")
        if cells.size > cols.size
          raise DB::Error.new("corrupt v1 file: table '#{name}' row #{r} has #{cells.size} values for #{cols.size} columns")
        end
        row = Array(SQL::Value).new(cols.size, nil.as(SQL::Value))
        cells.each_with_index do |cell, c|
          row[c] = convert_cell(cell)
        end
        # Rowids follow the current insert rules: an integer primary key is
        # its row's own key; every other row takes the next rowid in order.
        # next_rowid must end past the largest assigned key so post-migration
        # inserts never collide with a migrated integer PK.
        rowid = if pk_idx >= 0 && pk_idx < cols.size && row[pk_idx.to_i].is_a?(Int64)
                  row[pk_idx.to_i].as(Int64)
                else
                  next_rowid
                end
        if seen_rowids.includes?(rowid)
          raise DB::Error.new("corrupt v1 file: table '#{name}' has duplicate rowid #{rowid}")
        end
        seen_rowids << rowid
        if rowid >= next_rowid
          next_rowid = rowid == Int64::MAX ? Int64::MAX : rowid + 1
        end
        rows << row
        rowids << rowid
      end
      {table: SQL::Table.new(schema, next_rowid, rows.size.to_i64), rows: rows, rowids: rowids}
    end

    # v1 stored Bytes as an array of byte-valued integers; a JSON array in
    # any cell is therefore a BLOB (no other value type was an array).
    private def self.convert_cell(cell : JSON::Any) : SQL::Value
      case raw = cell.raw
      when Nil   then nil.as(SQL::Value)
      when Bool  then raw.as(SQL::Value)
      when Int64 then raw.as(SQL::Value)
      when Float64 then raw.as(SQL::Value)
      when String then raw.as(SQL::Value)
      when Array
        bytes = Bytes.new(raw.size)
        raw.each_with_index do |v, i|
          n = v.as_i64? || raise DB::Error.new("corrupt v1 file: BLOB byte is not an integer")
          raise DB::Error.new("corrupt v1 file: BLOB byte #{n} out of range") unless n >= 0 && n <= 255
          bytes[i] = n.to_u8
        end
        bytes.as(SQL::Value)
      else
        nil.as(SQL::Value)
      end
    end

    private def self.required_string(obj : JSON::Any, key : String) : String
      obj[key]?.try(&.as_s?) || raise DB::Error.new("corrupt v1 file: missing or non-string '#{key}'")
    end

    private def self.required_string_array(obj : JSON::Any, key : String) : Array(String)
      arr = obj[key]?.try(&.as_a?) || raise DB::Error.new("corrupt v1 file: missing or non-array '#{key}'")
      arr.map do |v|
        v.as_s? || raise DB::Error.new("corrupt v1 file: '#{key}' entry is not a string")
      end
    end

    private def self.write_current_format(tmp_path : String, parsed : Array(NamedTuple(table: SQL::Table, rows: Array(Array(SQL::Value)), rowids: Array(Int64)))) : Result
      pager = Pager.new(tmp_path)
      begin
        tables = Hash(String, SQL::Table).new
        btrees = Hash(String, BTree).new
        total_rows = 0_i64
        parsed.each do |entry|
          table = entry[:table]
          next if tables.has_key?(table.schema.name)
          root = BTree.create(pager)
          btree = BTree.new(pager, root)
          entry[:rows].each_with_index do |row, i|
            btree.insert(RowCodec.encode_key(entry[:rowids][i]), RowCodec.encode(row))
          end
          tables[table.schema.name] = table
          btrees[table.schema.name] = btree
          total_rows += entry[:rows].size.to_i64
        end
        Catalog.save(pager, tables, btrees)
        pager.commit
        pager.checkpoint
        Result.new(tables.size.to_i32, total_rows)
      ensure
        pager.close rescue nil
      end
    end

    private def self.cleanup_migrate_tmp(tmp_path : String) : Nil
      removed = delete_if_present(tmp_path)
      removed = delete_if_present("#{tmp_path}-wal") || removed
      Durability.fsync_dir(tmp_path) if removed
    end

    private def self.delete_if_present(path : String) : Bool
      File.delete(path)
      true
    rescue
      false
    end
  end
end
