require "./trash_panda_db"

data_dir = ARGV[0]? || begin
  dirs = Dir.glob("/tmp/raft-data-hammer-*/raft_snapshot.db")
  abort "No snapshot files found" if dirs.empty?
  File.dirname(dirs.first)
end

snap_path   = File.join(data_dir, "raft_snapshot.db")
meta_path   = File.join(data_dir, "raft_snapshot.json")
state_path  = File.join(data_dir, "raft_state.json")
log_path    = File.join(data_dir, "raft_log.jsonl")

pointer_path = File.join(data_dir, "raft_snapshot.pointer.json")
if File.exists?(pointer_path)
  pointer = JSON.parse(File.read(pointer_path))
  gen_db = pointer["db_file"]?.try(&.as_s?)
  if gen_db && File.basename(gen_db) == gen_db
    snap_path = File.join(data_dir, gen_db)
    gen_meta_path = snap_path.sub(/\.db\z/, ".json")
    meta_path = gen_meta_path if File.exists?(gen_meta_path)
  end
  resolved_members = pointer["members"]?
  puts "  members: #{resolved_members}" if resolved_members
end

puts "=== Snapshot ==="
puts "  db: #{File.size(snap_path)} bytes" if File.exists?(snap_path)
puts "  json: #{JSON.parse(File.read(meta_path))}" if File.exists?(meta_path)

puts "\n=== State ==="
puts "  #{JSON.parse(File.read(state_path))}" if File.exists?(state_path)

puts "\n=== Log ==="
if File.exists?(log_path)
  lines = File.read_lines(log_path)
  puts "  entries: #{lines.size}"
  lines.first(2).each_with_index do |e, i|
    p = JSON.parse(e)
    puts "  [#{i}] idx=#{p["index"]} term=#{p["term"]} type=#{p["type"]?} sql=#{p["sql"]?.to_s[0,80]}"
  end
  puts "  ..."
  tail = lines.last(2)
  tail_start = lines.size - tail.size
  tail.each_with_index do |e, i|
    idx = tail_start + i
    p = JSON.parse(e)
    puts "  [#{idx}] idx=#{p["index"]} term=#{p["term"]} type=#{p["type"]?} sql=#{p["sql"]?.to_s[0,80]}"
  end
end

puts "\n=== Opening snapshot DB ==="
begin
  # Pager has no read-only mode: it opens r+b, replays (and can checkpoint
  # over) the WAL, and deletes stale VACUUM temp files next to the DB, so
  # opening the live snapshot in place could mutate a running node's files.
  # Inspect a throwaway copy of the snapshot (plus its WAL, if any) instead.
  tmp_dir  = File.join(Dir.tempdir, "tpdb_check_snapshot_#{Process.pid}_#{Random.rand(0xFFFFFF).to_s(16)}")
  tmp_path = File.join(tmp_dir, "raft_snapshot.db")
  begin
    Dir.mkdir_p(tmp_dir)
    raise "snapshot file not found: #{snap_path}" unless File.exists?(snap_path)
    File.copy(snap_path, tmp_path)
    File.copy("#{snap_path}-wal", "#{tmp_path}-wal") if File.exists?("#{snap_path}-wal")
    pager = TrashPandaDB::Storage::Pager.new(tmp_path)
    begin
      db = TrashPandaDB::SQL::Database.new(pager)
      table_names = db.tables.keys.sort!
      puts "  Tables: #{table_names.empty? ? "(none)" : table_names.join(", ")}"
      table_names.each do |tbl|
        quoted = "\"#{tbl.gsub("\"", "\"\"")}\""
        begin
          c = db.execute("SELECT COUNT(*) FROM #{quoted}", [] of TrashPandaDB::SQL::Value)
          case c
          when TrashPandaDB::SQL::QueryResult
            puts "  #{tbl} rows: #{c.rows[0][0]}"
          else
            puts "  #{tbl}: no rows returned"
          end
        rescue ex
          puts "  #{tbl}: error - #{ex.message}"
        end
      end
    ensure
      pager.close rescue nil
    end
  ensure
    Dir.glob(File.join(tmp_dir, "*")).each { |f| File.delete(f) rescue nil }
    Dir.delete(tmp_dir) rescue nil
  end
rescue ex
  puts "  Error opening snapshot: #{ex.class}: #{ex.message}"
end
