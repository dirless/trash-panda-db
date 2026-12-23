require "../sql/value"

module TrashPandaDB::Storage
  # Encodes/decodes Array(SQL::Value) to/from compact binary.
  #
  # Wire format:
  #   col_count   : UInt16 LE
  #   null_bitmap : ceil(col_count / 8) bytes  (bit i=1 → column i is NULL)
  #   For each non-null column in order:
  #     tag  : UInt8   1=Int64  2=Float64  3=Text  4=Blob  5=Bool
  #     data :
  #       Int64   → 8 bytes LE
  #       Float64 → 8 bytes LE (IEEE 754 little-endian)
  #       Text    → UInt32 LE length + UTF-8 bytes
  #       Blob    → UInt32 LE length + raw bytes
  #       Bool    → UInt8 (0 = false, 1 = true)
  module RowCodec
    LE = IO::ByteFormat::LittleEndian

    TAG_INT64   = 1_u8
    TAG_FLOAT64 = 2_u8
    TAG_TEXT    = 3_u8
    TAG_BLOB    = 4_u8
    TAG_BOOL    = 5_u8

    def self.encode(row : Array(SQL::Value)) : Bytes
      io = IO::Memory.new
      col_count = row.size.to_u16
      LE.encode(col_count, io)

      # null bitmap
      bitmap_bytes = (row.size + 7) // 8
      bitmap = Bytes.new(bitmap_bytes, 0_u8)
      row.each_with_index do |v, i|
        bitmap[i // 8] |= (1_u8 << (i % 8)) if v.nil?
      end
      io.write(bitmap)

      # payload for non-null columns
      row.each do |v|
        case v
        when Nil
          # already encoded in bitmap
        when Bool
          io.write_byte(TAG_BOOL)
          io.write_byte(v ? 1_u8 : 0_u8)
        when Int64
          io.write_byte(TAG_INT64)
          LE.encode(v, io)
        when Float64
          io.write_byte(TAG_FLOAT64)
          LE.encode(v, io)
        when String
          io.write_byte(TAG_TEXT)
          bytes = v.to_slice
          LE.encode(bytes.size.to_u32, io)
          io.write(bytes)
        when Bytes
          io.write_byte(TAG_BLOB)
          LE.encode(v.size.to_u32, io)
          io.write(v)
        end
      end

      io.to_slice
    end

    # Raises DB::Error on any truncated or corrupt row (bad tag, declared
    # length exceeding the bytes left, or invalid UTF-8 in text). No
    # allocation is made for a text/blob payload until its declared length
    # has been checked against the bytes remaining, so a corrupt length
    # cannot trigger a huge allocation. Unknown tags never occur in rows
    # written by any released version (tags 1-5 since v0.5.0), so there
    # is no legacy row to stay compatible with by mapping them to NULL;
    # silently nulling a corrupt column hid corruption, hence the error.
    def self.decode(data : Bytes) : Array(SQL::Value)
      io = IO::Memory.new(data)
      col_count_buf = Bytes.new(2)
      read_or_corrupt(io, col_count_buf, "column count")
      col_count = LE.decode(UInt16, col_count_buf).to_i

      bitmap_bytes = (col_count + 7) // 8
      bitmap = Bytes.new(bitmap_bytes)
      read_or_corrupt(io, bitmap, "null bitmap")

      row = Array(SQL::Value).new(col_count, nil.as(SQL::Value))

      col_count.times do |i|
        next if (bitmap[i // 8] & (1_u8 << (i % 8))) != 0  # null

        tag = io.read_byte || corrupt(i, "missing tag byte")
        row[i] = case tag
        when TAG_INT64
          buf = Bytes.new(8); read_or_corrupt(io, buf, "column #{i} int64 payload"); LE.decode(Int64, buf).as(SQL::Value)
        when TAG_FLOAT64
          buf = Bytes.new(8); read_or_corrupt(io, buf, "column #{i} float64 payload"); LE.decode(Float64, buf).as(SQL::Value)
        when TAG_TEXT
          len = read_length(io, i, "text")
          sbuf = Bytes.new(len); io.read_fully(sbuf)
          text = String.new(sbuf)
          unless text.valid_encoding?
            corrupt(i, "text column contains invalid UTF-8")
          end
          text.as(SQL::Value)
        when TAG_BLOB
          len = read_length(io, i, "blob")
          bbuf = Bytes.new(len); io.read_fully(bbuf)
          bbuf.as(SQL::Value)
        when TAG_BOOL
          b = io.read_byte || corrupt(i, "missing bool payload"); (b != 0_u8).as(SQL::Value)
        else
          corrupt(i, "unknown tag byte #{tag}")
        end
      end

      row
    end

    private def self.corrupt(column : Int32, detail : String) : NoReturn
      raise DB::Error.new("corrupt row: column #{column}: #{detail}")
    end

    private def self.read_or_corrupt(io : IO::Memory, buf : Bytes, what : String) : Nil
      io.read_fully(buf)
    rescue IO::EOFError
      raise DB::Error.new("corrupt row: truncated #{what} (#{io.bytesize} bytes, #{buf.size} needed at offset #{io.pos})")
    end

    # Reads a UInt32 text/blob length and bounds-checks it against the
    # bytes remaining before the caller allocates that much.
    private def self.read_length(io : IO::Memory, column : Int32, kind : String) : Int32
      lbuf = Bytes.new(4)
      begin
        io.read_fully(lbuf)
      rescue IO::EOFError
        corrupt(column, "truncated #{kind} length")
      end
      len = LE.decode(UInt32, lbuf)
      remaining = io.bytesize - io.pos
      if len.to_i64 > remaining.to_i64
        corrupt(column, "#{kind} length #{len} exceeds #{remaining} remaining bytes")
      end
      len.to_i
    end

    # Encode a rowid (Int64) as an 8-byte big-endian order-preserving key.
    # Flipping the sign bit makes unsigned byte comparison match signed
    # integer order: negatives (first byte < 0x80) sort before non-negatives.
    def self.encode_key(rowid : Int64) : Bytes
      buf = Bytes.new(8)
      buf[0] = (((rowid >> 56) & 0xFF) ^ 0x80).to_u8
      buf[1] = ((rowid >> 48) & 0xFF).to_u8
      buf[2] = ((rowid >> 40) & 0xFF).to_u8
      buf[3] = ((rowid >> 32) & 0xFF).to_u8
      buf[4] = ((rowid >> 24) & 0xFF).to_u8
      buf[5] = ((rowid >> 16) & 0xFF).to_u8
      buf[6] = ((rowid >>  8) & 0xFF).to_u8
      buf[7] = ((rowid      ) & 0xFF).to_u8
      buf
    end

    # Pre-v5 encoding: raw two's-complement big-endian (negatives sort last).
    def self.encode_key_legacy(rowid : Int64) : Bytes
      buf = Bytes.new(8)
      buf[0] = ((rowid >> 56) & 0xFF).to_u8
      buf[1] = ((rowid >> 48) & 0xFF).to_u8
      buf[2] = ((rowid >> 40) & 0xFF).to_u8
      buf[3] = ((rowid >> 32) & 0xFF).to_u8
      buf[4] = ((rowid >> 24) & 0xFF).to_u8
      buf[5] = ((rowid >> 16) & 0xFF).to_u8
      buf[6] = ((rowid >>  8) & 0xFF).to_u8
      buf[7] = ((rowid      ) & 0xFF).to_u8
      buf
    end

    def self.decode_key(buf : Bytes) : Int64
      if buf.size < 8
        raise DB::Error.new("corrupt rowid key: need 8 bytes, got #{buf.size}")
      end
      decode_key_legacy(buf[0, 8]) ^ Int64::MIN
    end

    def self.decode_key_legacy(buf : Bytes) : Int64
      (buf[0].to_i64 << 56) | (buf[1].to_i64 << 48) |
      (buf[2].to_i64 << 40) | (buf[3].to_i64 << 32) |
      (buf[4].to_i64 << 24) | (buf[5].to_i64 << 16) |
      (buf[6].to_i64 <<  8) |  buf[7].to_i64
    end

    # Encode an index entry key: prefix(col_vals...) + order-preserving rowid(8).
    def self.encode_index_key(col_val : SQL::Value, rowid : Int64) : Bytes
      io = IO::Memory.new
      encode_index_val(io, col_val)
      io.write(encode_key(rowid))
      io.to_slice
    end

    def self.encode_index_key(col_vals : Array(SQL::Value), rowid : Int64) : Bytes
      io = IO::Memory.new
      col_vals.each { |v| encode_index_val(io, v) }
      io.write(encode_key(rowid))
      io.to_slice
    end

    # Encode just the column-value prefix used for prefix scans.
    def self.encode_index_prefix(col_val : SQL::Value) : Bytes
      io = IO::Memory.new
      encode_index_val(io, col_val)
      io.to_slice
    end

    def self.encode_index_prefix(col_vals : Array(SQL::Value)) : Bytes
      io = IO::Memory.new
      col_vals.each { |v| encode_index_val(io, v) }
      io.to_slice
    end

    private def self.encode_index_val(io : IO, val : SQL::Value) : Nil
      case val
      when Int64
        io.write_bytes(val, IO::ByteFormat::BigEndian)
      when String
        io.write(val.to_slice)
        io.write_byte(0_u8)
      else
        raise DB::Error.new("unsupported index column type: #{val.class}")
      end
    end

    # Extract the rowid from the last 8 bytes of an index key.
    def self.decode_index_rowid(key : Bytes) : Int64
      if key.size < 8
        raise DB::Error.new("corrupt index key: need at least 8 bytes, got #{key.size}")
      end
      decode_key(key[key.size - 8, 8])
    end
  end
end
