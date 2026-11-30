require "json"
require "./names"

module Lab
  module Race
    def self.path : String
      ENV["RACE_LOG"]? || File.join(ROOT, "tmp", "race.jsonl")
    end

    def self.rows(log : String) : Array(JSON::Any)
      return [] of JSON::Any unless File.exists?(log)
      parse(File.read_lines(log))
    end

    private def self.parse(lines : Enumerable(String)) : Array(JSON::Any)
      lines.compact_map { |line| JSON.parse(line) rescue nil }.select(&.as_h?).to_a
    end

    # Rows written before reservations existed have no event; each was one finished run.
    def self.event(row : JSON::Any) : String
      row["event"]?.try(&.as_s?) || "legacy"
    end

    def self.reverify?(row : JSON::Any) : Bool
      row["reverify"]?.try(&.as_bool?) || false
    end

    def self.attempt_id(row : JSON::Any) : String?
      row["attempt_id"]?.try(&.as_s?)
    end

    def self.in_run_lane?(row : JSON::Any, lane : Int32, run_id : String?) : Bool
      row["lane"]?.try(&.as_i?) == lane && row["run_id"]?.try(&.as_s?) == run_id
    end

    # Charged builder attempts: reservations and legacy rows, minus attempts the harness
    # interrupted.
    def self.charged(rows : Array(JSON::Any)) : Int32
      builds = rows.reject { |row| reverify?(row) }
      interrupted = builds.select { |row| event(row) == "interrupted" }.compact_map { |row| attempt_id(row) }.to_set
      builds.count do |row|
        case event(row)
        when "started" then !interrupted.includes?(attempt_id(row) || "")
        when "legacy"  then true
        else                false
        end
      end
    end

    def self.builder_attempts(rows : Array(JSON::Any), lane : Int32, run_id : String?) : Int32
      charged(rows.select { |row| in_run_lane?(row, lane, run_id) })
    end

    def self.builder_attempts(lane : Int32, run_id : String?) : Int32
      builder_attempts(rows(path), lane, run_id)
    end

    def self.last_src_sha256(lane : Int32, run_id : String?) : String?
      rows(path).reverse_each do |row|
        next unless in_run_lane?(row, lane, run_id) && !reverify?(row) && event(row).in?("started", "legacy")
        return row["src_sha256"]?.try(&.as_s?)
      end
      nil
    end

    record Reservation, used : Int32, refused : Bool

    # The budget check and the `started` row share one lock, so two concurrent starts
    # cannot both take the last attempt.
    def self.reserve(lane : Int32, run_id : String?, reverify : Bool, limit : Int32, fields : Hash(String, JSON::Any)) : Reservation
      with_log do |file|
        rows = parse(file.each_line)
        used = builder_attempts(rows, lane, run_id)
        next Reservation.new(used, true) if !reverify && used >= limit
        checks = rows.count { |row| in_run_lane?(row, lane, run_id) && reverify?(row) && event(row) == "started" }
        number = reverify ? {"check" => checks + 1} : {"attempt" => used + 1}
        write(file, row("started", lane, run_id, reverify).merge(JSON.parse(number.to_json).as_h).merge(fields))
        Reservation.new(used, false)
      end
    end

    # Appends the attempt's one terminal row; returns false if it already has one.
    def self.finish(event : String, lane : Int32, run_id : String?, reverify : Bool, fields : Hash(String, JSON::Any),
                    log : String = path, builder : String = Lab.builder) : Bool
      id = fields["attempt_id"]?
      with_log(log) do |file|
        ended = id && parse(file.each_line).any? { |row| row["attempt_id"]? == id && event(row).in?("completed", "interrupted") }
        next false if ended
        write(file, row(event, lane, run_id, reverify, builder).merge(fields))
        true
      end
    end

    private def self.row(event : String, lane : Int32, run_id : String?, reverify : Bool, builder : String = Lab.builder) : Hash(String, JSON::Any)
      JSON.parse({
        "ts"       => Time.utc.to_rfc3339(fraction_digits: 3),
        "event"    => event,
        "run_id"   => run_id,
        "lane"     => lane,
        "name"     => Lab.lane_label(lane, builder),
        "builder"  => builder,
        "reverify" => reverify,
      }.to_json).as_h
    end

    private def self.with_log(log : String = path, &)
      Dir.mkdir_p(File.dirname(log))
      File.open(log, "a+") do |file|
        file.flock_exclusive do
          file.rewind
          yield file
        end
      end
    end

    private def self.write(file : File, entry : Hash(String, JSON::Any)) : Nil
      file.seek(0, IO::Seek::End)
      file.puts entry.to_json
      file.flush
    end

    record Standing, lane : Int64, name : String, builder : String, attempts : Int32, checks : Int32, check_passes : Int32,
      interrupted : Int32, running : Bool, first_pass : Time?, start : Time, last_reasons : Array(String) do
      def elapsed : Time::Span?
        first_pass.try { |pass| pass - start }
      end
    end

    def self.standings(log : String) : Array(Standing)
      lanes = {} of Int64 => Array(JSON::Any)
      rows(log).each do |entry|
        lane = entry["lane"]?.try(&.as_i64?) || next
        (lanes[lane] ||= [] of JSON::Any) << entry
      end
      lanes.map do |lane, entries|
        start = entries.compact_map { |entry| time(entry["started"]?) || time(entry["ts"]?) }.min
        builds, checks = entries.partition { |entry| !reverify?(entry) }
        results = ->(list : Array(JSON::Any)) { list.select { |entry| event(entry).in?("completed", "legacy") } }
        ended = entries.reject { |entry| event(entry) == "started" }.compact_map { |entry| attempt_id(entry) }.to_set
        running = entries.any? { |entry| event(entry) == "started" && !ended.includes?(attempt_id(entry) || "") }
        first_pass = results.call(builds).find { |entry| entry["pass"]?.try(&.as_bool?) }
        last_end = builds.reject { |entry| event(entry) == "started" }.last?
        reasons = if last_end && event(last_end) == "interrupted"
                    ["interrupted: #{last_end["reason"]?.try(&.as_s?) || "verify stopped"}"]
                  else
                    last_end.try(&.["reasons"]?).try(&.as_a?).try(&.map(&.to_s)) || [] of String
                  end
        last = builds.last? || entries.last
        Standing.new(lane, last["name"]?.try(&.as_s?) || "Lane #{lane}", last["builder"]?.try(&.as_s?) || "unknown",
          charged(builds), results.call(checks).size, results.call(checks).count { |entry| entry["pass"]?.try(&.as_bool?) },
          builds.count { |entry| event(entry) == "interrupted" }, running,
          first_pass.try { |entry| time(entry["ts"]?) }, start, reasons)
      end
    end

    private def self.time(value : JSON::Any?) : Time?
      value.try(&.as_s?).try { |text| Time.parse_rfc3339(text) }
    rescue Time::Format::Error
      nil
    end

    def self.print(log : String, io : IO = STDOUT) : Nil
      rows = standings(log).sort_by { |row| {row.elapsed ? 0 : 1, row.elapsed || Time::Span.zero, -row.attempts, row.lane} }
      io.puts "rank  author      builder              to first PASS  attempts  checks  viewer                  last failure"
      rows.each_with_index do |row, index|
        rank = row.elapsed ? (index + 1).to_s : "-"
        elapsed = row.elapsed.try { |span| format_span(span) } || (row.running ? "running" : "unfinished")
        failure = row.elapsed ? "" : row.last_reasons.join("; ")
        attempts = row.interrupted > 0 ? "#{row.attempts} +#{row.interrupted}i" : row.attempts.to_s
        io.puts "%-4s  %-10s  %-19s  %-13s  %-8s  %-6s  %-22s  %s" % {rank, row.name[0, 10], row.builder[0, 19], elapsed, attempts,
                                                                      "#{row.check_passes}/#{row.checks}", "http://127.0.0.1:#{25600 + row.lane}", failure}
      end
      io.puts "attempts: charged builder verify runs (+Ni interrupted, not charged); checks: independent re-verify passes/completed"
    end

    def self.format_span(span : Time::Span) : String
      total = span.total_seconds.to_i
      "%d:%02d:%02d" % {total // 3600, total % 3600 // 60, total % 60}
    end
  end
end
