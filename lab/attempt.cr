require "json"
require "file_utils"
require "digest/sha256"

module Lab
  module Attempt
    ARTIFACTS  = %w[bot.log layout.json eye.log mid.png done.png mid.jpg done.jpg]
    PATH_KEYS  = %w[bot_log attempt_dir]
    LIVE_FILES = %w[go bot.log layout.json viewer_secret live.jpg eye.json eye.log mid.png done.png mid.jpg done.jpg]

    def self.write_atomic(path : String, content : String) : Nil
      temp = "#{path}.#{Process.pid}.tmp"
      File.write(temp, content)
      File.rename(temp, path)
    end

    def self.read_json(path : String) : Hash(String, JSON::Any)?
      JSON.parse(File.read(path)).as_h?
    rescue File::Error | JSON::ParseException
      nil
    end

    # SIGKILLs a process and its descendants, children first: wrappers such as a version
    # manager's `crystal` shim would otherwise orphan the real compiler.
    def self.kill_tree(pid : Int64) : Nil
      output = IO::Memory.new
      Process.run("pgrep", ["-P", pid.to_s], output: output) rescue nil
      output.to_s.split.compact_map(&.to_i64?).each { |child| kill_tree(child) }
      Process.signal(Signal::KILL, pid) rescue nil
    end

    # Numbers are claimed with an exclusive mkdir, so concurrent reservations never share one.
    def self.reserve_dir(lane_dir : String) : {Int32, String}
      root = File.join(lane_dir, "attempts")
      Dir.mkdir_p(root)
      number = Dir.children(root).compact_map(&.to_i?).max? || 0
      loop do
        number += 1
        path = File.join(root, number.to_s)
        begin
          Dir.mkdir(path)
          return {number, path}
        rescue File::AlreadyExistsError
        end
      end
    end

    def self.snapshot(root : String, target : String) : Nil
      source = File.join(root, "src")
      FileUtils.cp_r(source, File.join(target, "src")) if Dir.exists?(source)
    end

    def self.sha256(root : String) : String
      digest = Digest::SHA256.new
      Dir.glob(File.join(root, "src", "**", "*")).select { |path| File.file?(path) }.sort.each do |path|
        digest << path.lchop(root) << "\0" << File.read(path) << "\0"
      end
      digest.hexfinal
    end

    def self.clear_live(lane_dir : String) : Nil
      LIVE_FILES.each { |name| File.delete?(File.join(lane_dir, name)) }
      %w[frames peek].each { |sub| FileUtils.rm_rf(File.join(lane_dir, sub)) }
    end

    # Points artifact paths at the attempt's own copies: relative inside the archive,
    # absolute in the lane's verdict.json, so neither goes stale when the next run starts.
    def self.rebase(verdict : Hash(String, JSON::Any), lane_dir : String, attempt_dir : String, relative : Bool) : Hash(String, JSON::Any)
      result = verdict.dup
      PATH_KEYS.each { |key| result[key] = move(result[key], lane_dir, attempt_dir, relative) if result.has_key?(key) }
      result["screenshots"]?.try(&.as_a?).try { |shots| result["screenshots"] = JSON::Any.new(shots.map { |shot| move(shot, lane_dir, attempt_dir, relative) }) }
      result["frames"]?.try(&.as_h?).try do |frames|
        frames = frames.dup
        frames["dir"] = move(frames["dir"], lane_dir, attempt_dir, relative) if frames.has_key?("dir")
        result["frames"] = JSON::Any.new(frames)
      end
      result
    end

    private def self.move(value : JSON::Any, lane_dir : String, attempt_dir : String, relative : Bool) : JSON::Any
      path = value.as_s? || return value
      rest = if path == attempt_dir || path == lane_dir
               ""
             elsif path.starts_with?("#{attempt_dir}/")
               path.lchop("#{attempt_dir}/")
             elsif path.starts_with?("#{lane_dir}/")
               path.lchop("#{lane_dir}/")
             else
               return value
             end
      return JSON::Any.new(rest.empty? ? "." : rest) if relative
      JSON::Any.new(rest.empty? ? attempt_dir : File.join(attempt_dir, rest))
    end

    def self.archive(lane_dir : String, attempt_dir : String, verdict : Hash(String, JSON::Any)) : String
      ARTIFACTS.each do |name|
        source = File.join(lane_dir, name)
        FileUtils.cp(source, File.join(attempt_dir, name)) if File.exists?(source)
      end
      frames = File.join(lane_dir, "frames")
      if Dir.exists?(frames)
        FileUtils.rm_rf(File.join(attempt_dir, "frames"))
        FileUtils.cp_r(frames, File.join(attempt_dir, "frames"))
      end
      write_atomic(File.join(attempt_dir, "verdict.json"), rebase(verdict, lane_dir, attempt_dir, relative: true).to_json)
      live = rebase(verdict, lane_dir, attempt_dir, relative: false).to_json
      write_atomic(File.join(lane_dir, "verdict.json"), live)
      live
    end
  end
end
