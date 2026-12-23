require "./constants"
require "./pager"
require "./btree"
require "../sql/database"

module TrashPandaDB::Storage
  CATALOG_PAGE = 1_u32

  class IndexMeta
    getter name : String
    getter table : String
    getter cols : Array(String)
    getter unique : Bool
    property root_page : UInt32
    def initialize(@name : String, @table : String, @cols : Array(String), @root_page : UInt32, @unique : Bool = false); end
    def col : String; @cols[0]; end
  end

  # Persists and loads table schemas, B+ tree root page numbers, and index metadata.
  #
  # Wire format (page 1):
  #   [0]    type : UInt8 = BTREE_PAGE_CATALOG
  #   [1-2]  table_count : UInt16 LE
  #   [3-6]  next_catalog_page : UInt32 LE (0 = none; multi-page catalogue not yet used)
  #   [7-8]  index_count : UInt16 LE
  #   [9-12] free_list_head : UInt32 LE (only meaningful when byte 13 is
  #          FREE_LIST_FLAG; legacy catalogs have 0/absent there)
  #   [13]   free-list flag : 1 = bytes 9..12 hold the free-list head
  #   [14]   row-count flag; [15] extensions flag (see below)
  #   [9-15] reserved; byte 15 is a catalog-extensions flag: 1 means table
  #          entries carry a per-column extensions block (see encode_entry).
  #          0/absent means legacy v3 layout. Old catalogs load unchanged;
  #          new saves always write the extended form and set the flag.
  #   [16..] packed table entries, then packed index entries
  #
  # Continuation pages (pages after the first, linked by next_catalog_page):
  #   [0]    type           : UInt8 = BTREE_PAGE_CATALOG_CONT (header DB_VERSION_CATALOG_CONT+)
  #   [1-4]  next_page      : UInt32 LE (0 = none)
  #   [5..]  content
  # Files stamped before DB_VERSION_CATALOG_CONT have no type byte: their
  # first 4 bytes are next_page and content follows at [4..].  Load picks the
  # layout from the stamped header version; within the typed layout a
  # continuation page pointing at a page without the type byte is corrupt
  # (the chain was aimed at a btree or free page).
  module Catalog
    LE = IO::ByteFormat::LittleEndian
    CONT_HDR_SIZE = 5

    private def self.corrupt(msg : String) : DB::Error
      DB::Error.new("corrupt catalog: #{msg}")
    end

    private def self.wrap_decode(&)
      yield
    rescue ex : DB::Error
      raise ex
    rescue ex : Exception
      raise corrupt("failed to decode entry (#{ex.class}: #{ex.message})")
    end

    private def self.read_byte!(io : IO::Memory) : UInt8
      io.read_byte || raise corrupt("unexpected end of catalog content while decoding entry")
    end

    private def self.read_fully!(io : IO::Memory, buf : Bytes) : Nil
      io.read_fully(buf)
    rescue IO::EOFError
      raise corrupt("unexpected end of catalog content while decoding entry")
    end

    # Read a continuation page header: {next_page, content_offset}.
    # Typed files (stamped_version >= DB_VERSION_CATALOG_CONT) must carry
    # BTREE_PAGE_CATALOG_CONT at [0] with next_page at [1..4]; legacy files
    # keep the untyped [0..3] next_page layout.  A typed page whose marker
    # is missing, or whose next_page is outside the file, is corrupt: the
    # chain was aimed at a btree/free page or past the end.
    private def self.decode_cont_header(page : Bytes, page_no : UInt32, pager : Pager) : Tuple(UInt32, Int32)
      # Dual-format (H-11): typed pages carry BTREE_PAGE_CATALOG_CONT at [0];
      # legacy (pre-v7) pages have next_page at [0..3].  Detect per page by
      # the type byte, not solely by the stamped header: a WAL-only v7 write
      # over a v6 header and a restamped v7 header over legacy pages both
      # occur in crash windows.  Ambiguity: a legacy next_page whose low
      # byte equals the type byte (next_page in 5, 261, ...) is misread
      # typed; the bounds/next checks then either fail closed or, for
      # next_page=5 (invalid as a catalog cont in practice here), raise.
      # On balance per-page sniffing is strictly safer than header-only.
      if page[0] == BTREE_PAGE_CATALOG_CONT
        next_page = LE.decode(UInt32, page[1, 4])
        if next_page != 0 && next_page > pager.page_count
          raise corrupt("continuation page #{page_no} points to page #{next_page} beyond end of file (#{pager.page_count} pages)")
        end
        {next_page, CONT_HDR_SIZE}
      else
        next_page = LE.decode(UInt32, page[0, 4])
        if next_page != 0 && next_page > pager.page_count
          raise corrupt("continuation page #{page_no} points to page #{next_page} beyond end of file (#{pager.page_count} pages)")
        end
        {next_page, 4}
      end
    end

    # Helper: decode a value of type T from an IO
    def self.decode_io(type : T.class, io : IO) : T forall T
      buf = Bytes.new(sizeof(T))
      io.read_fully(buf)
      LE.decode(T, buf)
    end

    # Persist all table schemas + btree root pages + indexes, spanning multiple pages if needed.
    def self.save(pager : Pager, tables : Hash(String, SQL::Table), btrees : Hash(String, BTree), indexes : Hash(String, IndexMeta) = {} of String => IndexMeta) : Nil
      # Collect existing overflow page chain so we can reuse or free pages.
      old_overflow = [] of UInt32
      if pager.page_count >= CATALOG_PAGE
        p1 = pager.read_page(CATALOG_PAGE)
        if p1[0] == BTREE_PAGE_CATALOG
          np = LE.decode(UInt32, p1[3, 4])
          seen = Set(UInt32).new
          while np != 0
            raise DB::Error.new("corrupt catalog: continuation page cycle at page #{np}") if seen.includes?(np)
            seen << np
            old_overflow << np
            cont = pager.read_page(np)
            np = decode_cont_header(cont, np, pager)[0]
          end
        end
      end

      # Serialize all entries into one buffer (no size limit).
      content = IO::Memory.new
      tables.each do |name, table|
        root_page = btrees[name]?.try(&.root_page) || 0_u32
        encode_entry(content, name, table.schema, table.next_rowid, root_page, table.est_rows)
      end
      indexes.each { |_, meta| encode_index_entry(content, meta) }
      content_bytes = content.to_slice

      # Page 1: 16-byte header + up to (PAGE_SIZE-16) bytes of content.
      # Continuation pages: 1-byte type + 4-byte next_page + up to
      # (PAGE_SIZE-5) bytes of content.
      page1_cap = PAGE_SIZE.to_i - 16
      cont_cap  = PAGE_SIZE.to_i - CONT_HDR_SIZE

      # Split into chunks.
      chunks = [] of Bytes
      if content_bytes.size <= page1_cap
        chunks << content_bytes
      else
        chunks << content_bytes[0, page1_cap]
        rest = content_bytes[page1_cap..]
        while rest.size > 0
          sz = Math.min(rest.size, cont_cap)
          chunks << rest[0, sz]
          rest = rest[sz..]
        end
      end

      # Assign page numbers for continuation chunks (reuse old pages first).
      cont_page_nos = Array(UInt32).new
      (chunks.size - 1).times do |i|
        cont_page_nos << (i < old_overflow.size ? old_overflow[i] : pager.allocate_page)
      end

      # Free old overflow pages no longer needed.
      old_overflow.each_with_index do |pg, i|
        pager.free_page(pg) if i >= cont_page_nos.size
      end

      # Write page 1.
      io1 = IO::Memory.new(PAGE_SIZE.to_i)
      io1.write_byte(BTREE_PAGE_CATALOG)
      LE.encode(tables.size.to_u16, io1)
      LE.encode(cont_page_nos.first? || 0_u32, io1)
      LE.encode(indexes.size.to_u16, io1)
      reserved = Bytes.new(7)
      reserved[5] = 1_u8 # row-count flag (byte 14 overall)
      reserved[6] = 1_u8 # extensions flag (byte 15 overall)
      io1.write(reserved)
      # Bytes 9..12 held zeros; the free-list head now lives there (page 1
      # is WAL-protected, the DB header is not). Preserve the pager's
      # current head: freeing surplus catalog overflow pages above may
      # already have moved it, and those frees are part of this save.
      free_head = Bytes.new(4)
      LE.encode(pager.free_list_head, free_head)
      io1.seek(FREE_LIST_HEAD_OFFSET.to_i64)
      io1.write(free_head)
      io1.seek(FREE_LIST_FLAG_OFFSET.to_i64)
      io1.write_byte(FREE_LIST_FLAG)
      io1.seek(16_i64)
      io1.write(chunks[0])
      page1 = Bytes.new(PAGE_SIZE.to_i)
      io1.to_slice.copy_to(page1)
      pager.write_page(CATALOG_PAGE, page1)

      # Write continuation pages.
      cont_page_nos.each_with_index do |pg_no, i|
        ioc = IO::Memory.new(PAGE_SIZE.to_i)
        ioc.write_byte(BTREE_PAGE_CATALOG_CONT)
        next_no = i + 1 < cont_page_nos.size ? cont_page_nos[i + 1] : 0_u32
        LE.encode(next_no, ioc)
        ioc.write(chunks[i + 1])
        cont_page = Bytes.new(PAGE_SIZE.to_i)
        ioc.to_slice.copy_to(cont_page)
        pager.write_page(pg_no, cont_page)
      end
    end

    # Load table schemas and index metadata, following the multi-page chain.
    def self.load(pager : Pager) : NamedTuple(
      tables: Hash(String, NamedTuple(schema: SQL::TableSchema, next_rowid: Int64, root_page: UInt32, est_rows: Int64?)),
      indexes: Hash(String, IndexMeta)
    )
      tables = Hash(String, NamedTuple(schema: SQL::TableSchema, next_rowid: Int64, root_page: UInt32, est_rows: Int64?)).new
      indexes = Hash(String, IndexMeta).new
      empty = {tables: tables, indexes: indexes}
      return empty if pager.page_count < CATALOG_PAGE

      page = pager.read_page(CATALOG_PAGE)
      if page[0] != BTREE_PAGE_CATALOG
        # All-zero page 1 is a fresh/unwritten catalog (new DB); any other
        # type byte is physical corruption (H-18) -- never silently empty.
        return empty if page.all?(&.zero?)
        raise corrupt("catalog page 1 has type byte #{page[0]}, expected #{BTREE_PAGE_CATALOG} (catalog)")
      end

      table_count = LE.decode(UInt16, page[1, 2]).to_i
      next_np     = LE.decode(UInt32, page[3, 4])
      index_count = LE.decode(UInt16, page[7, 2]).to_i

      # Assemble full content from page 1 + continuation chain.
      content = IO::Memory.new
      content.write(page[16, page.size - 16])
      seen_pages = Set(UInt32).new
      while next_np != 0
        raise corrupt("continuation page cycle at page #{next_np}") if seen_pages.includes?(next_np)
        seen_pages << next_np
        cont = pager.read_page(next_np)
        cont_next, cont_off = decode_cont_header(cont, next_np, pager)
        content.write(cont[cont_off, cont.size - cont_off])
        next_np = cont_next
      end
      content.rewind

      extended = page[15] == 1_u8
      has_counts = page[14] == 1_u8
      wrap_decode do
        table_count.times do
          name, schema, next_rowid, root_page, est_rows = decode_entry(content, extended, has_counts)
          tables[name] = {schema: schema, next_rowid: next_rowid, root_page: root_page, est_rows: est_rows}
        end

        index_count.times do
          meta = decode_index_entry(content)
          indexes[meta.name] = meta
        end
      end

      {tables: tables, indexes: indexes}
    end

    private def self.write_name_byte(io : IO, value : String, kind : String) : Nil
      size = value.bytesize
      if size > 255
        raise DB::Error.new("#{kind} too long (#{size} bytes, maximum is 255 bytes)")
      end
      io.write_byte(size.to_u8)
      io.write(value.to_slice)
    end

    private def self.encode_entry(io : IO, name : String, schema : SQL::TableSchema, next_rowid : Int64, root_page : UInt32, est_rows : Int64? = nil) : Nil
      write_name_byte(io, name, "table name")
      LE.encode(root_page, io)
      LE.encode(schema.cols.size.to_u16, io)
      pk_idx_val = schema.pk_idx || -1
      LE.encode(pk_idx_val.to_i16, io)
      io.write_byte(schema.auto_pk ? 1_u8 : 0_u8)
      LE.encode(next_rowid, io)
      LE.encode(est_rows || -1_i64, io)
      pk_names = schema.pk_col_names
      io.write_byte(pk_names.size.to_u8)
      pk_names.each { |n| write_name_byte(io, n, "primary key column") }
      schema.cols.each do |col|
        write_name_byte(io, col.name, "column name")
        write_name_byte(io, col.type_str, "column type")
        io.write_byte(col.not_null ? 1_u8 : 0_u8)
        if dsql = col.default_sql
          b = dsql.to_slice
          io.write_byte(1_u8)
          LE.encode(b.size.to_u16, io)
          io.write(b)
        else
          io.write_byte(0_u8)
        end
        write_ext_str(io, col.check_sql)
        write_ext_str(io, col.ref_table)
        write_ext_str(io, col.ref_column)
        io.write_byte(col.autoincrement ? 1_u8 : 0_u8)
      end
    end

    private def self.write_ext_str(io : IO, s : String?) : Nil
      if s
        b = s.to_slice
        io.write_byte(1_u8)
        LE.encode(b.size.to_u16, io)
        io.write(b)
      else
        io.write_byte(0_u8)
      end
    end

    private def self.read_ext_str(io : IO::Memory) : String?
      if read_byte!(io) != 0_u8
        len = decode_io(UInt16, io).to_i
        buf = Bytes.new(len); read_fully!(io, buf); String.new(buf)
      else
        nil
      end
    end

    private def self.decode_entry(io : IO::Memory, extended : Bool = false, has_counts : Bool = false) : Tuple(String, SQL::TableSchema, Int64, UInt32, Int64?)
      name_len = read_byte!(io).to_i
      name_buf = Bytes.new(name_len); read_fully!(io, name_buf)
      name = String.new(name_buf)

      root_page = decode_io(UInt32, io)
      col_count = decode_io(UInt16, io).to_i
      pk_idx_raw = decode_io(Int16, io).to_i
      read_byte!(io)
      next_rowid = decode_io(Int64, io)
      est_rows : Int64? = nil
      if has_counts
        raw = decode_io(Int64, io)
        est_rows = raw >= 0 ? raw : nil
      end
      persisted_pk_names = [] of String
      if extended
        pk_count = read_byte!(io).to_i
        pk_count.times do
          n = read_byte!(io).to_i
          buf = Bytes.new(n)
          read_fully!(io, buf)
          persisted_pk_names << String.new(buf)
        end
      end

      cols = Array(SQL::ColSchema).new(col_count)
      col_count.times do
        cn_len = read_byte!(io).to_i
        cn_buf = Bytes.new(cn_len); read_fully!(io, cn_buf)
        col_name = String.new(cn_buf)

        ct_len = read_byte!(io).to_i
        ct_buf = Bytes.new(ct_len); read_fully!(io, ct_buf)
        col_type = String.new(ct_buf)

        not_null = read_byte!(io) != 0_u8
        has_default = read_byte!(io) != 0_u8
        default_sql = if has_default
          dl = decode_io(UInt16, io).to_i
          db2 = Bytes.new(dl); read_fully!(io, db2); String.new(db2)
        else
          nil
        end
        if extended
          check_sql = read_ext_str(io)
          ref_table = read_ext_str(io)
          ref_column = read_ext_str(io)
          autoincrement = read_byte!(io) != 0_u8
          cols << SQL::ColSchema.new(col_name, col_type, not_null, default_sql, check_sql, ref_table, ref_column, autoincrement)
        else
          cols << SQL::ColSchema.new(col_name, col_type, not_null, default_sql)
        end
      end

      if pk_idx_raw >= cols.size
        raise corrupt("table #{name.inspect} has pk_idx #{pk_idx_raw} with only #{cols.size} column(s)")
      end
      pk_col_names = persisted_pk_names.empty? ? (pk_idx_raw >= 0 ? [cols[pk_idx_raw].name] : [] of String) : persisted_pk_names
      schema = SQL::TableSchema.new(name, cols, pk_col_names)
      {name, schema, next_rowid, root_page, est_rows}
    end

    private def self.encode_index_entry(io : IO, meta : IndexMeta) : Nil
      write_name_byte(io, meta.name, "index name")
      write_name_byte(io, meta.table, "table name")
      if meta.cols.size > 255
        raise DB::Error.new("index column count too long (#{meta.cols.size}, maximum is 255)")
      end
      io.write_byte(meta.cols.size.to_u8)
      meta.cols.each { |s| write_name_byte(io, s, "column name") }
      LE.encode(meta.root_page, io)
      io.write_byte(meta.unique ? 1_u8 : 0_u8)
    end

    private def self.decode_index_entry(io : IO::Memory) : IndexMeta
      read_str = ->(i : IO::Memory) {
        len = read_byte!(i).to_i
        buf = Bytes.new(len); read_fully!(i, buf); String.new(buf)
      }
      name  = read_str.call(io)
      table = read_str.call(io)
      col_count = read_byte!(io).to_i
      cols = Array(String).new(col_count) { read_str.call(io) }
      root_page = decode_io(UInt32, io)
      unique = read_byte!(io) != 0_u8
      IndexMeta.new(name, table, cols, root_page, unique)
    end
  end
end
