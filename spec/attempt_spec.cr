require "./spec_helper"

private def run_attempt(lane_dir : String, label : String) : String
  Lab::Attempt.clear_live(lane_dir)
  _, attempt = Lab::Attempt.reserve_dir(lane_dir)
  Dir.mkdir_p(File.join(lane_dir, "frames"))
  File.write(File.join(lane_dir, "bot.log"), "log of #{label}\n")
  File.write(File.join(lane_dir, "mid.png"), "mid of #{label}")
  File.write(File.join(lane_dir, "frames", "001.png"), "frame of #{label}")
  verdict = {
    "attempt_id"  => JSON::Any.new(label),
    "attempt_dir" => JSON::Any.new(attempt),
    "bot_log"     => JSON::Any.new(File.join(lane_dir, "bot.log")),
    "screenshots" => JSON.parse([File.join(lane_dir, "mid.png")].to_json),
    "frames"      => JSON.parse({"dir" => File.join(lane_dir, "frames"), "count" => 1}.to_json),
  }
  Lab::Attempt.archive(lane_dir, attempt, Lab::Attempt.rebase(verdict, lane_dir, attempt, relative: false))
  attempt
end

describe Lab::Attempt do
  it "keeps each archived verdict pointing at its own files after the next attempt" do
    root = scratch_dir
    lane_dir = File.join(root, "tmp", "lanes", "7")
    Dir.mkdir_p(File.join(root, "src"))
    File.write(File.join(root, "src", "tree_farm.cr"), "puts 1\n")

    first = run_attempt(lane_dir, "first")
    second = run_attempt(lane_dir, "second")
    first.should_not eq(second)

    archived = JSON.parse(File.read(File.join(first, "verdict.json")))
    archived["attempt_id"].should eq("first")
    archived["bot_log"].should eq("bot.log")
    archived["attempt_dir"].should eq(".")
    archived["frames"]["dir"].should eq("frames")
    File.read(File.join(first, archived["bot_log"].as_s)).should eq("log of first\n")
    File.read(File.join(first, archived["screenshots"][0].as_s)).should eq("mid of first")
    File.read(File.join(first, archived["frames"]["dir"].as_s, "001.png")).should eq("frame of first")

    live = JSON.parse(File.read(File.join(lane_dir, "verdict.json")))
    live["attempt_id"].should eq("second")
    live["bot_log"].should eq(File.join(second, "bot.log"))
    File.read(live["screenshots"][0].as_s).should eq("mid of second")
  ensure
    FileUtils.rm_rf(root) if root
  end

  it "snapshots src once, without nesting, and hashes the snapshot like the live tree" do
    root = scratch_dir
    Dir.mkdir_p(File.join(root, "src", "lib"))
    File.write(File.join(root, "src", "tree_farm.cr"), "puts 1\n")
    File.write(File.join(root, "src", "lib", "helper.cr"), "x = 1\n")
    _, attempt = Lab::Attempt.reserve_dir(File.join(root, "lane"))
    Lab::Attempt.snapshot(root, attempt)
    Dir.exists?(File.join(attempt, "src", "src")).should be_false
    File.exists?(File.join(attempt, "src", "lib", "helper.cr")).should be_true
    Lab::Attempt.sha256(attempt).should eq(Lab::Attempt.sha256(root))
    File.write(File.join(root, "src", "tree_farm.cr"), "puts 2\n")
    Lab::Attempt.sha256(attempt).should_not eq(Lab::Attempt.sha256(root))
  ensure
    FileUtils.rm_rf(root) if root
  end

  it "never hands two concurrent reservations the same attempt directory" do
    root = scratch_dir
    done = Channel(String).new
    8.times { spawn { done.send(Lab::Attempt.reserve_dir(root)[1]) } }
    Array.new(8) { done.receive }.uniq.size.should eq(8)
  ensure
    FileUtils.rm_rf(root) if root
  end
end
