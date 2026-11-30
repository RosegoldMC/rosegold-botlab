require "json"
require "file_utils"
require "option_parser"
require "random/secure"
require "./admin"
require "./attempt"
require "./lint"
require "./race"
require "../challenges/tree_farm/oracle"

lib LibC
  fun setsid : PidT
end

module Lab
  ROOT = File.expand_path("..", __DIR__)

  class LaneStatus
    ACTIVE = ["reserving", "reserved", "linting", "building", "resetting", "waiting for join", "viewer pairing", "running", "judging"]

    getter path : String
    getter data : Hash(String, JSON::Any)

    def initialize(lane_dir : String, @data = {} of String => JSON::Any)
      @path = File.join(lane_dir, "status.json")
    end

    def self.load(lane_dir : String) : LaneStatus?
      Attempt.read_json(File.join(lane_dir, "status.json")).try { |data| new(lane_dir, data) }
    end

    def []?(key : String) : JSON::Any?
      @data[key]?
    end

    def phase : String?
      @data["phase"]?.try(&.as_s?)
    end

    def update(fields : Hash(String, JSON::Any)) : Bool
      @data.merge!(fields)
      @data["updated_at"] = JSON::Any.new(Time.utc.to_rfc3339(fraction_digits: 3))
      Attempt.write_atomic(path, @data.to_json)
      true
    rescue ex : File::Error
      Verify.log("could not write #{path}: #{ex.message}")
      false
    end

    def phase(name : String) : Nil
      update({"phase" => JSON::Any.new(name)})
    end

    def child(role : String, pid : Int64?) : Nil
      update({"#{role}_pid" => JSON::Any.new(pid)})
    end

    def active? : Bool
      ACTIVE.includes?(phase)
    end
  end

  class Verify
    JOIN_TIMEOUT = 120.seconds
    MID_AFTER    = 15.seconds
    MID_TRIES    = 4

    getter challenge : String
    getter lane : Int32
    getter keep : Bool
    getter timeout : Int32
    getter frames : Int32
    getter address : String
    getter dir : String
    getter bot_name : String
    getter attempt_dir : String
    property status : LaneStatus? = nil
    @checks = {} of String => Bool
    @reasons = [] of String
    @result = {} of String => JSON::Any
    @log : File? = nil
    @done_at : Time::Instant? = nil
    @go_at : Time::Instant? = nil
    @axe_damage : Int32? = nil
    @axe_present : Bool? = nil
    @screenshots = [] of String
    @snap_errors = [] of String
    @process : Process? = nil
    @compiler : Process? = nil
    @waited = false
    @cancelled = false
    @spawning = false

    class Cancelled < Exception; end

    # Every child goes through here, so a cancelled run starts nothing new and abort can
    # tell whether a spawn is still in flight.
    private def launch(role : String, &) : Process
      raise Cancelled.new("verify was interrupted") if @cancelled
      @spawning = true
      process = yield
      @status.try(&.child(role, process.pid))
      process
    ensure
      @spawning = false
    end

    def initialize(@challenge, @lane, @keep, @timeout, @frames, @address, @attempt_dir = "")
      @dir = File.join(ROOT, "tmp", "lanes", lane.to_s)
      @bot_name = Lab.username(lane)
    end

    def self.log(message : String) : Nil
      STDERR.puts "[verify] #{message}"
    end

    def log(message) : Nil
      Verify.log(message)
    end

    private def phase(name : String) : Nil
      @status.try(&.phase(name))
    end

    def fail(check : String, reason : String) : Nil
      @checks[check] = false
      @reasons << reason
    end

    def run : Bool
      started = Time.instant
      Dir.mkdir_p(dir)
      Attempt.clear_live(dir)

      phase "linting"
      lint_hits = Lint.check(attempt_dir)
      @result["lint"] = JSON.parse(lint_hits.to_json)
      if lint_hits.empty?
        @checks["lint"] = true
        exercise if compile
      else
        fail("lint", "lint: #{lint_hits.size} forbidden pattern(s); not built or run")
        @result["compile"] = JSON::Any.new("skipped: lint failed")
      end
      @result["duration_s"] = JSON::Any.new((Time.instant - started).total_seconds.round(1))
      pass = @checks.values.all? && @checks.fetch("oracle", false)
      log_path = File.join(dir, "bot.log")
      if !pass && File.exists?(log_path)
        @result["bot_log_tail"] = JSON.parse(File.read_lines(log_path).last(15).to_json)
      end
      pass
    end

    # Builds the attempt's snapshot, not the live src/, from a fixed per-lane path so the
    # Crystal cache is reused between attempts.
    private def compile : Bool
      unless File.exists?(File.join(attempt_dir, "src", "#{challenge}.cr"))
        @result["compile"] = JSON::Any.new("missing src/#{challenge}.cr")
        fail("compile", "compile: src/#{challenge}.cr does not exist")
        return false
      end
      build = File.join(dir, "build")
      FileUtils.rm_rf(build)
      Dir.mkdir_p(build)
      Attempt.snapshot(attempt_dir, build)
      phase "building"
      log "building src/#{challenge}.cr from #{attempt_dir}"
      output = IO::Memory.new
      started = Time.instant
      compiler = launch("build") do
        @compiler = Process.new("crystal", ["build", File.join(build, "src", "#{challenge}.cr"), "-o", File.join(dir, "bot")], chdir: ROOT, output: output, error: output)
      end
      status = compiler.wait
      @compiler = nil
      @status.try(&.child("build", nil))
      @result["build_s"] = JSON::Any.new((Time.instant - started).total_seconds.round(1))
      text = output.to_s.gsub("#{build}/src/", "src/").gsub("#{build.lchop("#{ROOT}/")}/src/", "src/")
      if status.success?
        @result["compile"] = JSON::Any.new("ok")
        @checks["compile"] = true
        true
      else
        @result["compile"] = JSON::Any.new(text)
        fail("compile", "compile: #{first_compile_error(text)}")
        false
      end
    end

    private def first_compile_error(output : String) : String
      lines = output.lines.map(&.strip)
      error = lines.find(&.starts_with?("Error:")) || lines.find(&.includes?("Error")) || lines.find(&.presence) || "crystal build failed"
      location = lines.select(&.starts_with?("In ")).last?.try(&.lchop("In "))
      location ? "#{location}: #{error}" : error
    end

    private def exercise : Nil
      layout = TreeFarm::Layout.new(lane)
      admin = Admin.new(lane, address)
      begin
        phase "resetting"
        log "connecting #{admin.name}"
        admin.connect
        log "resetting #{Lab.lane_name(lane)}"
        TreeFarm.reset_world(admin, layout)
        layout_file = File.join(dir, "layout.json")
        File.write(layout_file, layout.to_pretty_json)
        @checks["fixture"] = true
        admin.wait_until("stale #{bot_name} to leave", 200) { !admin.online?(bot_name) }
        run_bot(admin, layout, layout_file)
        phase "judging"
        log "judging"
        admin.bot.wait_ticks(10)
        judgement = TreeFarm.judge(admin, layout)
        @checks["oracle"] = judgement.pass
        judgement.checks.each do |name, ok|
          @checks[name] = ok
          @reasons << name unless ok
        end
        @result["logs_remaining"] = JSON.parse(judgement.logs_remaining.to_json)
        @result["saplings_missing"] = JSON.parse(judgement.saplings_missing.to_json)
        @result["beam_damaged"] = JSON.parse(judgement.beam_damaged.to_json)
        @result["leaves_remaining"] = JSON::Any.new(judgement.leaves_remaining.to_i64)
        logs_cut = layout.bases.size * TreeFarm::TRUNK_HEIGHT - judgement.logs_remaining.size
        @result["logs_cut"] = JSON::Any.new(logs_cut.to_i64)
        @result["axe_present"] = JSON::Any.new(@axe_present)
        @result["axe_damage"] = JSON::Any.new(@axe_damage.try(&.to_i64))
        @result["wasted_durability"] = JSON::Any.new(@axe_damage.try { |damage| (damage - logs_cut).to_i64 })
      rescue ex : Cancelled
        raise ex
      rescue ex
        fail("harness", "harness: #{ex.class}: #{ex.message}")
      ensure
        begin
          TreeFarm.cleanup(admin, layout) if !keep && admin.bot.connected?
        rescue ex
          log "cleanup failed: #{ex.message}"
        end
        admin.disconnect rescue nil
      end
    end

    @exit : {Process::Status, Time::Instant}? = nil

    private def run_bot(admin : Admin, layout : TreeFarm::Layout, layout_file : String) : Nil
      go_file = File.join(dir, "go")
      secret = Random::Secure.hex(32)
      port = 25600 + lane
      env = {
        "SERVER_ADDRESS"         => address,
        "BOT_NAME"               => bot_name,
        "LAYOUT_FILE"            => layout_file,
        "GO_FILE"                => go_file,
        "VIEWER_PORT"            => port.to_s,
        "ROSEGOLD_VIEWER_SECRET" => secret,
        "VIEWER_HOLD_SECONDS"    => "20",
      }
      log_path = File.join(dir, "bot.log")
      @result["bot_log"] = JSON::Any.new(log_path)
      log_file = File.open(log_path, "w")
      log_file.sync = true
      @log = log_file
      # Our own pipes: Process#wait closes pipes it owns, which would cut the output tail.
      out_read, out_write = IO.pipe
      err_read, err_write = IO.pipe
      process = launch("bot") do
        @process = Process.new(File.join(dir, "bot"), env: env, chdir: ROOT, output: out_write, error: err_write)
      end
      out_write.close
      err_write.close
      drained = Channel(Nil).new(2)
      spawn { pump(err_read) { }; drained.send(nil) }
      spawn { pump(out_read) { |line| @done_at ||= Time.instant if line.strip == "DONE" }; drained.send(nil) }
      spawn do
        status = process.wait
        @waited = true
        @status.try(&.child("bot", nil))
        at = Time.instant
        drain_until = at + 5.seconds
        2.times do
          select
          when drained.receive
          when timeout({drain_until - Time.instant, Time::Span.zero}.max)
            log "bot output still open 5s after exit (a child process holds it); closing"
            out_read.close rescue nil
            err_read.close rescue nil
            break
          end
        end
        @exit = {status, at}
      end
      deadline = nil
      begin
        phase "waiting for join"
        log "waiting for #{bot_name} to join"
        join_deadline = Time.instant + JOIN_TIMEOUT
        begin
          admin.wait_until("#{bot_name} to join", (JOIN_TIMEOUT.total_seconds * 20).to_i + 200) { @exit || admin.online?(bot_name) || Time.instant > join_deadline }
        rescue CommandTimeout
        end
        if admin.online?(bot_name) && !@exit && Time.instant < join_deadline
          @checks["joined"] = true
          TreeFarm.prepare_player(admin, layout, bot_name)
          File.write(go_file, "")
          go_at = Time.instant
          @go_at = go_at
          deadline = go_at + timeout.seconds
          log "go (#{Lab.lane_name(lane)})"
          supervise(admin, deadline, port, secret)
        elsif @exit
          fail("joined", "bot exited before joining the server")
        else
          fail("joined", "bot did not join within #{JOIN_TIMEOUT.total_seconds.to_i}s")
        end
      ensure
        stop(process)
        @snaps.each(&.receive)
        stop_eye
        log_file.close
      end
      status, exited_at = @exit || {nil, nil}
      timed_out = exited_at.nil? || (deadline ? exited_at > deadline : false)
      exit_code = status.try { |value| value.normal_exit? ? value.exit_code : nil }
      @result["timed_out"] = JSON::Any.new(timed_out)
      @result["bot_exit"] = JSON::Any.new(exit_code.try(&.to_i64))
      @result["done_signal"] = JSON::Any.new(!@done_at.nil?)
      finished_at = @done_at || exited_at
      went = @go_at
      run_s = went && finished_at ? (finished_at - went).total_seconds.round(1) : nil
      @result["run_s"] = JSON::Any.new(run_s)
      frames_dir = File.join(dir, "frames")
      frame_count = Dir.exists?(frames_dir) ? Dir.glob(File.join(frames_dir, "*.png")).size : 0
      record_evidence(run_s, frame_count) if went
      @result["screenshots"] = JSON.parse(@screenshots.to_json)
      @result["screenshot_errors"] = JSON.parse(@snap_errors.to_json)
      @result["screenshot_notes"] = JSON.parse(@shot_notes.to_json) unless @shot_notes.empty?
      @result["frames"] = JSON.parse({"dir" => frames_dir, "count" => frame_count, "every_s" => frames}.to_json)
      return unless @checks["joined"]?
      if timed_out
        fail("finished", "bot timed out after #{timeout}s")
      else
        @checks["finished"] = true
      end
      @checks["done_signal"] = !@done_at.nil?
      @checks["bot_exit"] = status.try(&.success?) || false
      return if timed_out
      if !@done_at && !status.try(&.success?)
        @reasons << "crashed: #{crash_line}"
      elsif !@done_at
        @reasons << "bot exited 0 without printing DONE"
      elsif !status.try(&.success?)
        @reasons << "bot exited with #{exit_code || status || "no status"} after DONE"
      end
    end

    private def crash_line : String
      lines = File.read_lines(File.join(dir, "bot.log")).map(&.strip).reject(&.empty?)
      line = lines.reverse.find(&.starts_with?("Unhandled exception")) ||
             lines.reverse.find { |text| text =~ /Exception|Error/ && !text.includes?(" INFO ") } ||
             lines.last?
      line || "no output"
    rescue IO::Error
      "no bot.log"
    end

    private def stop(process : Process) : Nil
      return if @exit
      wait_exit(6.seconds) if @waited
      return if @waited
      process.terminate rescue nil
      return if wait_exit(5.seconds) || @waited
      process.terminate(graceful: false) rescue nil
      wait_exit(10.seconds)
    end

    private def wait_exit(span : Time::Span) : Bool
      limit = Time.instant + span
      until @exit || Time.instant > limit
        sleep 100.milliseconds
      end
      !@exit.nil?
    end

    # Stops every child this run started (compiler, bot, viewer session) and waits up to
    # five seconds for them, so the lane is free before the interruption is published.
    def abort : Nil
      @cancelled = true
      limit = Time.instant + 10.seconds
      loop do
        children = [@compiler, (@process unless @waited), @eye].compact.select { |child| Process.exists?(child.pid) }
        break if children.empty? && !@spawning
        break if Time.instant > limit
        children.each { |child| Attempt.kill_tree(child.pid.to_i64) }
        sleep 100.milliseconds
      end
    end

    @viewer_down = Time::Span.zero
    @viewer_first_connected : Time::Span? = nil
    @viewer_reconnects = 0
    @mid_pending : Channel(String?)? = nil
    @mid_errors = [] of String
    @mid_tries = 0

    private def eye_state : String
      eye = Attempt.read_json(File.join(dir, "eye.json")) || return "absent"
      updated = eye["updated"]?.try(&.as_i64?) || 0_i64
      return "stale" if Time.utc.to_unix_ms - updated > 5000
      eye["state"]?.try(&.as_s?) || "unknown"
    end

    private def supervise(admin : Admin, deadline : Time::Instant, port : Int32, secret : String) : Nil
      went = Time.instant
      url = "http://127.0.0.1:#{port}"
      File.write(File.join(dir, "viewer_secret"), secret, perm: 0o600)
      start_eye(url, secret)
      phase "viewer pairing"
      log "#{Lab.lane_name(lane)}: viewer #{url}; bin/peek --lane #{Lab.lane_name(lane)} for a screenshot now; frames in #{File.join(dir, "frames")}"
      mid_done = false
      mid_next = went + MID_AFTER
      reported = false
      polled = Time.instant
      last_tick = Time.instant
      was_connected = false
      until @exit || Time.instant > deadline
        sleep 250.milliseconds
        now = Time.instant
        connected = eye_state == "connected"
        if connected && @viewer_first_connected.nil?
          @viewer_first_connected = now - went
          phase "running"
        elsif connected && !was_connected
          @viewer_reconnects += 1
        elsif !connected && @viewer_first_connected
          @viewer_down += now - last_tick
        end
        was_connected = connected
        last_tick = now
        if now - polled > 2.seconds || (@done_at && !reported)
          polled = now
          poll_axe(admin)
        end
        if pending = @mid_pending
          select
          when error = pending.receive
            @mid_pending = nil
            if error
              @mid_errors << error
              mid_done = true if @mid_tries >= MID_TRIES
              mid_next = Time.instant + 5.seconds
            else
              mid_done = true
            end
          else
          end
        elsif !mid_done && @done_at.nil? && connected && now >= mid_next
          @mid_tries += 1
          @mid_pending = request_shot("mid", record_error: false, fallback: false, request: "mid-#{@mid_tries}")
        end
        if @done_at && !reported && !@exit
          reported = true
          request_shot("done")
          report_done(admin)
        end
      end
    end

    # Runs after every requested shot has answered, so a pending mid result is ready.
    private def record_evidence(run_s : Float64?, frame_count : Int32) : Nil
      if pending = @mid_pending
        select
        when error = pending.receive
          @mid_errors << error if error
        else
        end
      end
      shot = ->(label : String) { @screenshots.any? { |path| File.basename(path).starts_with?("#{label}.") } }
      unless shot.call("mid")
        @snap_errors << if !@mid_errors.empty?
          "mid: #{@mid_errors.last} (#{@mid_tries} tries)"
        elsif @viewer_first_connected
          "mid: bot finished before the shot was due"
        else
          "mid: viewer never connected during the run"
        end
      end
      issues = [] of String
      issues << "no mid screenshot" unless shot.call("mid")
      issues << "no done screenshot" unless shot.call("done")
      issues << "done screenshot is a stale frame" if @shot_notes.any?(&.starts_with?("done:"))
      expected = run_s && frames > 0 ? (run_s / frames).floor.to_i : nil
      issues << "#{frame_count} of ~#{expected} frames" if expected && expected > 0 && frame_count < expected * 0.7
      down_s = @viewer_down.total_seconds.round(1)
      issues << "viewer down #{down_s}s of #{run_s}s after connecting" if run_s && run_s > 0 && down_s > {run_s * 0.1, 5.0}.max
      first = @viewer_first_connected.try(&.total_seconds.round(1))
      issues << (first ? "viewer took #{first}s to connect" : "viewer never connected") if first.nil? || first > 30
      quality = if issues.empty?
                  "good"
                elsif @screenshots.empty? && frame_count == 0
                  "none"
                else
                  "degraded"
                end
      @result["evidence_quality"] = JSON::Any.new(quality)
      @result["evidence_issues"] = JSON.parse(issues.to_json)
      @result["viewer"] = JSON.parse({
        "first_connected_s"    => @viewer_first_connected.try(&.total_seconds.round(1)),
        "down_after_connect_s" => down_s,
        "reconnects"           => @viewer_reconnects,
        "mid_tries"            => @mid_tries,
      }.to_json)
    end

    # Harness-side observation for the durability stat; the bot never sees it.
    private def poll_axe(admin : Admin) : Nil
      return unless admin.online?(bot_name)
      match = admin.command(%(/data get entity #{bot_name} Inventory[{id:"minecraft:iron_axe"}].components."minecraft:damage"),
        /has the following entity data: (\d+)|Found no elements/, 40)
      if damage = match[1]?
        @axe_present = true
        @axe_damage = damage.to_i
      else
        present = admin.command(%(/execute if data entity #{bot_name} Inventory[{id:"minecraft:iron_axe"}]), /Test (passed|failed)/, 40)[1] == "passed"
        @axe_present = present
        @axe_damage = 0 if present && @axe_damage.nil?
      end
    rescue Lab::CommandError
    end

    @eye : Process? = nil
    @eye_log : File? = nil

    private def start_eye(url : String, secret : String) : Nil
      eye_log = File.open(File.join(dir, "eye.log"), "w")
      @eye_log = eye_log
      launch("eye") do
        @eye = Process.new("node", [File.join(ROOT, "lab", "snap.mjs"), "--session", dir, url, frames.to_s],
          env: {"SNAP_SECRET" => secret}, chdir: ROOT, output: eye_log, error: eye_log)
      end
    rescue ex : Cancelled
      raise ex
    rescue ex
      @snap_errors << "viewer session: #{ex.message}"
    end

    private def stop_eye : Nil
      eye = @eye || return
      finished = Channel(Nil).new(1)
      spawn { eye.wait rescue nil; finished.send(nil) }
      eye.terminate rescue nil
      select
      when finished.receive
      when timeout(10.seconds)
        eye.terminate(graceful: false) rescue nil
        select
        when finished.receive
        when timeout(5.seconds)
        end
      end
      @eye_log.try(&.close)
      @eye = nil
      @status.try(&.child("eye", nil))
    end

    @snaps = [] of Channel(Nil)

    @shot_notes = [] of String

    private def request_shot(label : String, record_error : Bool = true, fallback : Bool = true, request : String = label) : Channel(String?)
      result = Channel(String?).new(1)
      done = Channel(Nil).new(1)
      @snaps << done
      spawn do
        error = nil
        begin
          peek = File.join(dir, "peek")
          png = File.join(dir, "#{label}.png")
          Dir.mkdir_p(peek)
          %w[ok err].each { |suffix| File.delete?(File.join(peek, "#{request}.#{suffix}")) }
          File.write(File.join(peek, "#{request}.req"), {out: png, fallback: fallback}.to_json)
          deadline = Time.instant + 30.seconds
          answered = false
          until answered || Time.instant > deadline
            if File.exists?(ok = File.join(peek, "#{request}.ok"))
              answer = JSON.parse(File.read(ok))
              @screenshots << answer["path"].as_s
              if stale = answer["stale_s"]?
                @shot_notes << "#{label}: last live frame, #{stale}s old (#{answer["reason"]?})"
              end
              answered = true
            elsif File.exists?(err = File.join(peek, "#{request}.err"))
              error = JSON.parse(File.read(err))["error"].to_s
              answered = true
            else
              sleep 250.milliseconds
            end
          end
          unless answered
            File.delete?(File.join(peek, "#{request}.req"))
            error = "no screenshot within 30s"
          end
        rescue ex
          error = ex.message.to_s
        end
        @snap_errors << "#{label}: #{error}" if error && record_error
        result.send(error)
        done.send(nil)
      end
      result
    end

    private def report_done(admin : Admin) : Nil
      @result["logs_in_inventory"] = JSON::Any.new(admin.count(bot_name, "#minecraft:logs").to_i64)
      @result["saplings_in_inventory"] = JSON::Any.new(admin.count(bot_name, "minecraft:oak_sapling").to_i64)
      if pos = admin.position(bot_name)
        @result["bot_final_position"] = JSON.parse(pos.map(&.round(2)).to_json)
      end
    rescue ex : CommandError
      @result["done_report_error"] = JSON::Any.new(ex.message.to_s)
    end

    private def pump(io : IO, &) : Nil
      io.each_line(chomp: false) do |line|
        @log.try(&.print(line))
        yield line
      end
    rescue IO::Error
    end

    def verdict(pass : Bool) : Hash(String, JSON::Any)
      {
        "challenge"        => JSON::Any.new(challenge),
        "lane"             => JSON::Any.new(Lab.lane_name(lane)),
        "slot"             => JSON::Any.new(lane.to_i64),
        "builder"          => JSON::Any.new(Lab.builder),
        "bot"              => JSON::Any.new(bot_name),
        "pass"             => JSON::Any.new(pass),
        "checks"           => JSON.parse(@checks.to_json),
        "lint"             => @result["lint"]? || JSON.parse("[]"),
        "compile"          => @result["compile"]? || JSON::Any.new(nil),
        "bot_exit"         => @result["bot_exit"]? || JSON::Any.new(nil),
        "timed_out"        => @result["timed_out"]? || JSON::Any.new(false),
        "duration_s"       => @result["duration_s"]? || JSON::Any.new(nil),
        "logs_remaining"   => @result["logs_remaining"]? || JSON.parse("[]"),
        "saplings_missing" => @result["saplings_missing"]? || JSON.parse("[]"),
        "screenshots"      => @result["screenshots"]? || JSON.parse("[]"),
        "bot_log"          => @result["bot_log"]? || JSON::Any.new(nil),
      }.merge(@result.reject { |key, _| %w[lint compile bot_exit timed_out duration_s logs_remaining saplings_missing screenshots bot_log].includes?(key) })
    end

    def check_world : String
      Dir.mkdir_p(dir)
      layout = TreeFarm::Layout.new(lane)
      admin = Admin.new(lane, address)
      checks = {} of String => Bool
      errors = [] of String
      begin
        admin.connect
        begin
          TreeFarm.reset_world(admin, layout)
          checks["reset_beam_trunks_canopy_label"] = true
        rescue ex
          checks["reset_beam_trunks_canopy_label"] = false
          errors << "reset: #{ex.message}"
        end
        floor = [] of String
        layout.floor_box.each { |cell| floor << "#{cell.x},#{cell.y},#{cell.z}" unless admin.block_name(cell) == "bedrock" }
        checks["catch_floor"] = floor.empty?
        errors << "catch floor not bedrock at #{floor.first(5).join(" ")}" unless floor.empty?
        expected = JSON.parse(layout.to_json)
        layout_file = File.join(dir, "layout.json")
        File.write(layout_file, layout.to_pretty_json)
        written = JSON.parse(File.read(layout_file))
        checks["layout_json_matches_fixture"] = written == expected
        wrong = [] of String
        cells = written["home_rows"].as_h.values.flat_map(&.as_a) + written["rows"].as_a.flat_map { |row| row["cells"].as_a }
        cells.each do |cell|
          pos = cell["pos"].as_a.map(&.as_i)
          actual = admin.block_name(Rosegold::Vec3i.new(pos[0], pos[1], pos[2]))
          wrong << "#{pos.join(",")}=#{actual || "unloaded"} (want #{cell["block"]})" unless actual == cell["block"].as_s
        end
        written["rows"].as_a.flat_map { |row| row["trees"].as_a }.each do |tree|
          base = tree["base"].as_a.map(&.as_i)
          written["trunk_height"].as_i.times do |dy|
            actual = admin.block_name(Rosegold::Vec3i.new(base[0], base[1] + dy, base[2]))
            wrong << "#{base[0]},#{base[1] + dy},#{base[2]}=#{actual || "unloaded"} (want oak_log)" unless actual == "oak_log"
          end
        end
        checks["world_matches_layout_json"] = wrong.empty?
        errors << "layout vs world: #{wrong.first(5).join(", ")}" unless wrong.empty?
        trunks = layout.bases.flat_map { |base| (0...TreeFarm::TRUNK_HEIGHT).map { |dy| base.up(dy) } }.to_set
        bare = layout.bases.flat_map { |base| layout.canopy(base) }.reject { |cell| trunks.includes?(cell) || admin.block_name(cell) == "oak_leaves" }
        checks["canopy"] = bare.empty?
        errors << "canopy missing at #{bare.first(5).map { |c| "#{c.x},#{c.y},#{c.z}" }.join(" ")}" unless bare.empty?
      rescue ex
        checks["connected"] = false
        errors << "harness: #{ex.class}: #{ex.message}"
      ensure
        admin.disconnect rescue nil
      end
      {"check_world" => true, "lane" => Lab.lane_name(lane), "slot" => lane, "ok" => !checks.empty? && checks.values.all?, "checks" => checks, "errors" => errors}.to_json
    end

    def duration : Float64
      @result["duration_s"]?.try(&.as_f?) || 0.0
    end

    def reasons : Array(String)
      @reasons.uniq
    end
  end

  # One reserved attempt: reservation, foreground or detached run, and its completed or
  # interrupted ending.
  module Session
    def self.any(value) : JSON::Any
      JSON.parse(value.to_json)
    end

    def self.lane_dir(lane : Int32) : String
      File.join(ROOT, "tmp", "lanes", lane.to_s)
    end

    def self.finished?(verdict : Hash(String, JSON::Any)?, attempt_id : JSON::Any?) : Bool
      return false unless verdict && attempt_id && verdict["attempt_id"]? == attempt_id
      verdict["status"]?.try(&.as_s?).in?("completed", "interrupted")
    end

    def self.print_result(verdict : Hash(String, JSON::Any), io : IO = STDOUT) : Int32
      io.puts verdict.to_json
      used = verdict["attempts_used"]?.try(&.as_i?)
      limit = verdict["attempt_limit"]?.try(&.as_i?)
      if used && limit && !verdict["reverify"]?.try(&.as_bool?)
        io.puts "attempts used: #{used} of #{limit}; #{{limit - used, 0}.max} left"
      end
      unless verdict["pass"]?.try(&.as_bool?)
        evidence = [] of String
        if dir = verdict["frames"]?.try(&.["dir"]?).try(&.as_s?)
          evidence.concat(Dir.glob(File.join(dir, "*.png")).sort.reverse) if Dir.exists?(dir)
        end
        verdict["screenshots"]?.try(&.as_a?).try(&.each { |shot| shot.as_s?.try { |path| evidence << path } })
        unless evidence.empty?
          io.puts "open all of these, in order; the first is the newest frame, nearest when the bot stopped:"
          evidence.each { |path| io.puts "  #{path}" }
        end
      end
      io.puts verdict["summary"]?.try(&.as_s?) || "FAIL: no summary"
      verdict["pass"]?.try(&.as_bool?) ? 0 : 1
    end

    def self.refuse(lane : Int32, used : Int32, limit : Int32) : Int32
      STDERR.puts "attempt budget used: lane #{Lab.lane_name(lane)} has #{used} of #{limit} attempts in #{Race.path}; no more verify runs"
      refusal = {"refused" => "attempt budget", "lane" => Lab.lane_name(lane), "slot" => lane, "builder" => Lab.builder, "attempts_used" => used, "attempt_limit" => limit}
      LaneStatus.new(lane_dir(lane)).update(any(refusal.merge({"phase" => "refused", "pid" => nil, "lock_path" => lock_path(lane)})).as_h)
      puts refusal.to_json
      puts "REFUSED: attempt budget used (#{used}/#{limit})"
      3
    end

    class_property held_lock : IO::FileDescriptor? = nil

    def self.lock_path(lane : Int32) : String
      saved = LaneStatus.load(lane_dir(lane)).try(&.[]?("lock_path")).try(&.as_s?)
      saved || File.join(ENV["LAB_LOCK_DIR"]? || "/tmp", "rosegold-botlab-lane#{lane}.lock")
    end

    def self.result_path(attempt_dir : String) : String
      File.join(attempt_dir, "result.json")
    end

    # Publishes a completed attempt to the race log, both verdict copies and status. A
    # dead run's saved result is replayed through here, so every sink agrees.
    def self.publish(status : LaneStatus, verdict : Hash(String, JSON::Any)) : Bool
      data = status.data
      lane = data["slot"]?.try(&.as_i?) || 0
      attempt_dir = data["attempt_dir"]?.try(&.as_s?) || ""
      recorded = begin
        Race.finish("completed", lane, data["run_id"]?.try(&.as_s?), data["reverify"]?.try(&.as_bool?) || false,
          verdict.select("attempt_id", "attempt_dir", "src_sha256", "started_at").merge({
            "pass" => verdict["pass"]? || any(false), "duration_s" => verdict["duration_s"]? || any(nil), "reasons" => verdict["reasons"]? || any([] of String),
          }), log: data["race_log"]?.try(&.as_s?) || Race.path, builder: data["builder"]?.try(&.as_s?) || Lab.builder)
        true
      rescue ex
        Verify.log("could not append to race log: #{ex.message}; the attempt stays open for recovery")
        false
      end
      Attempt.archive(lane_dir(lane), attempt_dir, verdict)
      status.update({"phase" => any("finished"), "pass" => verdict["pass"]? || any(false), "finished_at" => verdict["finished_at"]? || any(nil)}) if recorded
      recorded
    end

    # The lane flock is held by every live verify of the lane (a detached run inherits it),
    # so getting it proves no run is in progress.
    def self.try_lock(lane : Int32) : File?
      file = File.open(lock_path(lane), "w")
      begin
        file.flock_exclusive(blocking: false)
        file
      rescue IO::Error
        file.close
        nil
      end
    end

    # Records an attempt that ended without a verdict. The race row goes first, to the log
    # and builder saved at reservation, so a crash here never leaves the attempt charged.
    def self.interrupt(status : LaneStatus, reason : String) : Hash(String, JSON::Any)
      data = status.data
      attempt_dir = data["attempt_dir"]?.try(&.as_s?) || ""
      lane = data["slot"]?.try(&.as_i?) || 0
      verdict = data.select("attempt_id", "run_id", "challenge", "lane", "slot", "builder", "reverify", "attempt_dir", "src_sha256", "started_at", "attempts_used", "attempt_limit")
      data["attempts_used"]?.try(&.as_i?).try { |used| verdict["attempts_used"] = any(used - 1) }
      recorded = false
      verdict.merge!({"status" => any("interrupted"), "pass" => any(false), "reason" => any(reason), "phase_at_interrupt" => any(status.phase),
                      "summary" => any("FAIL: interrupted: #{reason}")})
      begin
        Race.finish("interrupted", lane, data["run_id"]?.try(&.as_s?), data["reverify"]?.try(&.as_bool?) || false,
          verdict.select("attempt_id", "attempt_dir", "src_sha256").merge({"reason" => any(reason)}),
          log: data["race_log"]?.try(&.as_s?) || Race.path, builder: data["builder"]?.try(&.as_s?) || Lab.builder)
        recorded = true
      rescue ex
        Verify.log("could not append the interruption to the race log: #{ex.message}; the attempt stays open for recovery")
      end
      begin
        Attempt.write_atomic(File.join(attempt_dir, "verdict.json"), Attempt.rebase(verdict, lane_dir(lane), attempt_dir, relative: true).to_json) if Dir.exists?(attempt_dir)
        Attempt.write_atomic(File.join(lane_dir(lane), "verdict.json"), verdict.to_json)
      rescue ex
        Verify.log("could not write the interrupted verdict: #{ex.message}")
      end
      status.update({"phase" => any("interrupted"), "finished_at" => any(Time.utc.to_rfc3339)}) if recorded
      verdict
    end

    # Kills what a dead run left behind. A recorded pid is trusted only while its command
    # line still names this lane, so a recycled pid is left alone.
    def self.kill_leftovers(status : LaneStatus) : Nil
      lane_path = lane_dir(status["slot"]?.try(&.as_i?) || 0)
      %w[build bot eye].each do |role|
        pid = status["#{role}_pid"]?.try(&.as_i64?) || next
        output = IO::Memory.new
        Process.run("ps", ["-o", "command=", "-p", pid.to_s], output: output) rescue next
        command = output.to_s
        Attempt.kill_tree(pid) if command.includes?("#{lane_path}/") || command.split.includes?(lane_path)
      end
    end

    # Call only while holding the lane lock. Returns true if it closed out a dead attempt.
    def self.reap(lane : Int32) : Bool
      status = LaneStatus.load(lane_dir(lane)) || return false
      return false unless status.active?
      if (dir = status["attempt_dir"]?.try(&.as_s?)) && (result = Attempt.read_json(result_path(dir))) && result["attempt_id"]? == status["attempt_id"]?
        Verify.log("attempt #{status["attempt_id"]?} finished but was not fully published; publishing its saved result")
        kill_leftovers(status)
        publish(status, result)
        return true
      end
      Verify.log("attempt #{status["attempt_id"]?} died without a verdict; recording it as interrupted")
      kill_leftovers(status)
      interrupt(status, "verify process #{status["pid"]?} exited without a verdict")
      true
    end

    def self.wait(lane : Int32, max : Int32) : Int32
      dir = lane_dir(lane)
      limit = Time.instant + max.seconds
      loop do
        status = LaneStatus.load(dir)
        unless status
          STDERR.puts "no verify attempt on lane #{Lab.lane_name(lane)}; start one with bin/verify <challenge> --lane #{Lab.lane_name(lane)} --start"
          return 2
        end
        if status.phase == "refused"
          puts status.data.select("refused", "lane", "slot", "builder", "attempts_used", "attempt_limit").to_json
          puts "REFUSED: attempt budget used (#{status["attempts_used"]?}/#{status["attempt_limit"]?})"
          return 3
        end
        verdict = Attempt.read_json(File.join(dir, "verdict.json"))
        if finished?(verdict, status["attempt_id"]?)
          # A finished verdict with an open status means its race row is not written yet.
          if status.active? && (lock = try_lock(lane))
            begin
              reap(lane)
            ensure
              lock.close
            end
          end
          return print_result(verdict.not_nil!)
        end
        unless status.active?
          STDERR.puts "attempt #{status["attempt_id"]?} ended (#{status.phase}) but tmp/lanes/#{lane}/verdict.json is not its verdict"
          return 1
        end
        if lock = try_lock(lane)
          begin
            reap(lane)
          ensure
            lock.close
          end
          next
        end
        remaining = limit - Time.instant
        if remaining <= Time::Span.zero
          puts "STILL RUNNING attempt #{status["attempt_id"]?.try(&.as_s?)} phase #{status.phase}"
          return 4
        end
        sleep({remaining, 2.seconds}.min)
      end
    end
  end
end

Log.setup(:warn)
lane = 0
keep = false
timeout = 900
frames = 10
check_world = false
start = false
wait = false
max_wait = 540
run_attempt = nil
reverify = ENV["LAB_REVERIFY"]? == "1"
address = ENV["LAB_SERVER"]? || "127.0.0.1:#{ENV["LAB_PORT"]? || 25565}"
challenge = nil
arguments = ARGV.dup
parser = OptionParser.parse do |opts|
  opts.banner = "usage: bin/verify <challenge> --lane N [--start | --wait [--max SECONDS]] [--keep] [--timeout SECONDS] [--frames SECONDS] [--check-world] [--reverify]"
  opts.on("--lane NAME", "#{Lab::LANE_NAMES.keys.join(", ")}, or a slot 0-7") { |value| lane = Lab.slot(value) || -1 }
  opts.on("--start", "reserve an attempt, run it detached, print `attempt <id>` and exit") { start = true }
  opts.on("--wait", "wait for the lane's current attempt; prints STILL RUNNING and exits 4 if it is not done within --max") { wait = true }
  opts.on("--max SECONDS", "how long --wait blocks (default 540)") { |value| max_wait = value.to_i }
  opts.on("--keep", "leave the lane as the bot left it") { keep = true }
  opts.on("--timeout SECONDS", "bot wall-clock limit from GO (default 900)") { |value| timeout = value.to_i }
  opts.on("--frames SECONDS", "save a viewer frame this often; 0 disables (default 10)") { |value| frames = value.to_i }
  opts.on("--check-world", "reset the lane and check the world against the fixture, then exit") { check_world = true }
  opts.on("--reverify", "an independent re-run: not counted against the attempt budget") { reverify = true }
  opts.on("--run-attempt DIR", "internal: run a reserved attempt (used by --start)") { |value| run_attempt = value }
  opts.on("-h", "--help", "show help") { puts opts; exit 0 }
  opts.unknown_args { |args| challenge = args.first? }
end
name = challenge
unless name && name == "tree_farm" && (0...Lab::LANES).includes?(lane) && !(start && wait)
  STDERR.puts parser
  STDERR.puts "known challenges: tree_farm; lanes: #{Lab::LANE_NAMES.keys.join(", ")}, or a slot 0-7; --start and --wait are separate calls"
  exit 2
end

exit Lab::Session.wait(lane, max_wait) if wait

dir = Lab::Session.lane_dir(lane)
Dir.mkdir_p(dir)
run_id = ENV["RUN_ID"]?.presence
limit = (ENV["ATTEMPT_LIMIT"]? || "8").to_i

if attempt = run_attempt
  if LibC.setsid == -1
    STDERR.puts "[verify] setsid failed (#{Errno.value}); not running detached"
    exit 2
  end
  unless fd = ENV["LAB_LOCK_FD"]?.try(&.to_i?)
    STDERR.puts "[verify] --run-attempt needs the lane lock from --start"
    exit 2
  end
  Lab::Session.held_lock = IO::FileDescriptor.new(fd, close_on_finalize: false).tap(&.close_on_exec = true)
  status = Lab::LaneStatus.load(dir)
  unless status && status["attempt_dir"]?.try(&.as_s?) == attempt
    STDERR.puts "[verify] #{attempt} is not lane #{lane}'s reserved attempt (#{status.try(&.[]?("attempt_dir")) || "no status"})"
    exit 2
  end
  exit 2 unless status.update({"pid" => Lab::Session.any(Process.pid), "session_leader" => Lab::Session.any(true)})
else
  lock = Lab::Session.try_lock(lane)
  unless lock
    current = Lab::LaneStatus.load(dir)
    STDERR.puts "#{Lab.lane_name(lane)} is already being verified (lock #{Lab::Session.lock_path(lane)}#{current.try { |s| "; attempt #{s["attempt_id"]?} phase #{s.phase}" }}); use bin/verify --wait or pick another lane"
    exit 2
  end
  Lab::Session.reap(lane)
  if Lab::LaneStatus.load(dir).try(&.active?)
    STDERR.puts "the lane's previous attempt could not be recorded in its race log (#{Lab::LaneStatus.load(dir).try(&.[]?("race_log"))}); fix that before starting another"
    exit 2
  end

  host, port = Lab.parse_address(address)
  begin
    TCPSocket.new(host, port, connect_timeout: 3.seconds).close
  rescue ex
    STDERR.puts "server #{address} unreachable (#{ex.message}); run bin/server up"
    exit 2
  end

  if check_world
    report = Lab::Verify.new(name, lane, keep, timeout, frames, address).check_world
    puts report
    ok = JSON.parse(report)["ok"].as_bool
    puts ok ? "WORLD OK" : "WORLD FAIL"
    exit ok ? 0 : 1
  end

  number, attempt = Lab::Attempt.reserve_dir(dir)
  Lab::Attempt.snapshot(Lab::ROOT, attempt)
  sha = Lab::Attempt.sha256(attempt)
  attempt_id = "#{lane}-#{number}-#{Random::Secure.hex(3)}"
  unless reverify
    STDERR.puts "[verify] cwd #{Dir.current}; src sha256 #{sha[0, 12]}"
    if Lab::Race.last_src_sha256(lane, run_id) == sha
      STDERR.puts "[verify] warning: src/ is identical to your previous attempt; this run spends an attempt on unchanged code"
    end
  end
  any = ->(value : String | Int32 | Int64 | Bool | Nil) { Lab::Session.any(value) }
  fields = {
    "attempt_id" => any.call(attempt_id), "run_id" => any.call(run_id), "builder" => any.call(Lab.builder), "challenge" => any.call(name),
    "lane" => any.call(Lab.lane_name(lane)), "slot" => any.call(lane), "reverify" => any.call(reverify), "attempt_dir" => any.call(attempt),
    "src_sha256" => any.call(sha), "started_at" => any.call(Time.utc.to_rfc3339(fraction_digits: 3)), "attempt_limit" => any.call(limit),
    "race_log" => any.call(File.expand_path(Lab::Race.path)), "detached" => any.call(start),
    "lock_path" => any.call(File.expand_path(lock.path)),
  }
  status = Lab::LaneStatus.new(dir, fields.merge({"phase" => any.call("reserving"), "pid" => any.call(Process.pid)}))
  unless status.update({} of String => JSON::Any)
    FileUtils.rm_rf(attempt)
    STDERR.puts "[verify] could not write #{status.path}; nothing was reserved"
    exit 2
  end
  Lab::Attempt.write_atomic(File.join(dir, "verdict.json"), fields.merge({"status" => any.call("running")}).to_json)
  reservation = Lab::Race.reserve(lane, run_id, reverify, limit, {"attempt_id" => any.call(attempt_id), "attempt_dir" => any.call(attempt), "src_sha256" => any.call(sha)})
  if reservation.refused
    FileUtils.rm_rf(attempt)
    exit Lab::Session.refuse(lane, reservation.used, limit)
  end
  used = {"attempts_used" => any.call(reservation.used + 1)}
  status.update(used.merge({"phase" => any.call("reserved")}))
  Lab::Attempt.write_atomic(File.join(dir, "verdict.json"), fields.merge(used).merge({"status" => any.call("running")}).to_json)

  if start
    args = arguments.reject { |arg| arg == "--start" } + ["--run-attempt", attempt]
    log = File.open(File.join(attempt, "verify.log"), "w")
    lock.close_on_exec = false
    child = Process.new(Process.executable_path || PROGRAM_NAME, args, env: {"LAB_LOCK_FD" => lock.fd.to_s},
      input: File.open(File::NULL), output: log, error: log)
    lock.close_on_exec = true
    handoff = Time.instant + 10.seconds
    acked = false
    until acked || child.terminated? || Time.instant > handoff
      sleep 100.milliseconds
      acked = Lab::LaneStatus.load(dir).try(&.[]?("pid").try(&.as_i64?)) == child.pid
    end
    unless acked
      child.terminate(graceful: false) rescue nil
      Lab::Session.interrupt(Lab::LaneStatus.load(dir) || status, "detached run did not start; see #{attempt}/verify.log")
      STDERR.puts "[verify] the detached run did not start; see #{File.join(attempt, "verify.log")}"
      exit 2
    end
    puts "attempt #{attempt_id}"
    exit 0
  end
end

verify = Lab::Verify.new(name, lane, keep, timeout, frames, address, attempt)
verify.status = status
interrupted = false
finalizing = false
{Signal::INT, Signal::TERM, Signal::HUP}.each do |signal|
  signal.trap do
    if finalizing
      STDERR.puts "[verify] #{signal} while writing the verdict; finishing first"
      next
    end
    next if interrupted
    interrupted = true
    verify.abort
    Lab::Session.interrupt(status, "verify received #{signal}")
    STDERR.puts "[verify] interrupted by #{signal}"
    exit 130
  end
end

pass = begin
  verify.run
rescue Lab::Verify::Cancelled
  false
end
sleep if interrupted
finalizing = true
reasons = verify.reasons
summary = pass ? "PASS" : "FAIL: #{reasons.empty? ? "oracle did not pass" : reasons.join("; ")}"
verdict = verify.verdict(pass).merge(status.data.select("attempt_id", "attempt_dir", "src_sha256", "run_id", "reverify", "started_at", "attempts_used", "attempt_limit"))
verdict.merge!({"status" => Lab::Session.any("completed"), "summary" => Lab::Session.any(summary), "finished_at" => Lab::Session.any(Time.utc.to_rfc3339(fraction_digits: 3))})
verdict = Lab::Attempt.rebase(verdict, dir, attempt, relative: false)
verdict["reasons"] = Lab::Session.any(reasons)
Lab::Attempt.write_atomic(Lab::Session.result_path(attempt), verdict.to_json)
Lab::Session.publish(status, verdict)
code = Lab::Session.print_result(verdict)
if pass && verdict["evidence_quality"]?.try(&.as_s?) == "none"
  STDERR.puts "WARNING: no viewer frames; the bot must call start_viewer on VIEWER_PORT"
end
exit code
