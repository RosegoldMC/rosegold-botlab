require "./spec_helper"

private def field(value) : JSON::Any
  JSON.parse(value.to_json)
end

private def with_log(&)
  root = scratch_dir
  ENV["RACE_LOG"] = File.join(root, "race.jsonl")
  yield ENV["RACE_LOG"]
ensure
  ENV.delete("RACE_LOG")
  FileUtils.rm_rf(root) if root
end

private def reserve(lane, run, id, reverify = false, limit = 8)
  Lab::Race.reserve(lane, run, reverify, limit, {"attempt_id" => field(id)})
end

private def complete(lane, run, id, pass, reverify = false)
  Lab::Race.finish("completed", lane, run, reverify, {"attempt_id" => field(id), "pass" => field(pass), "reasons" => field(pass ? [] of String : ["logs left"])})
end

describe Lab::Race do
  it "charges builder reservations per run and lane, not reverifies or interruptions" do
    with_log do
      reserve(1, "r", "a").used.should eq(0)
      complete(1, "r", "a", false)
      reserve(1, "r", "b").used.should eq(1)
      Lab::Race.finish("interrupted", 1, "r", false, {"attempt_id" => field("b"), "reason" => field("killed")})
      reserve(1, "r", "check", reverify: true)
      complete(1, "r", "check", true, reverify: true)
      reserve(2, "r", "other")
      reserve(1, "other-run", "x")
      Lab::Race.builder_attempts(1, "r").should eq(1)
      Lab::Race.builder_attempts(2, "r").should eq(1)
    end
  end

  it "refuses at the limit inside the reservation lock and honors the limit given" do
    with_log do
      reserve(3, "r", "a", limit: 2).refused.should be_false
      reserve(3, "r", "b", limit: 2).refused.should be_false
      refused = reserve(3, "r", "c", limit: 2)
      refused.refused.should be_true
      refused.used.should eq(2)
      reserve(3, "r", "check", reverify: true, limit: 2).refused.should be_false
      Lab::Race.builder_attempts(3, "r").should eq(2)
    end
  end

  it "lets only the limit's worth of concurrent starts through" do
    with_log do
      done = Channel(Bool).new
      6.times { |i| spawn { done.send(reserve(4, "r", "c#{i}", limit: 3).refused) } }
      Array.new(6) { done.receive }.count(false).should eq(3)
    end
  end

  it "ranks by the builder's own first pass and counts checks separately" do
    with_log do |log|
      reserve(0, "r", "check", reverify: true)
      complete(0, "r", "check", true, reverify: true)
      reserve(0, "r", "a")
      complete(0, "r", "a", false)
      reserve(0, "r", "b")
      complete(0, "r", "b", true)
      reserve(5, "r", "z")
      reserve(2, "r", "only-check", reverify: true)
      complete(2, "r", "only-check", true, reverify: true)
      File.open(log, "a") { |file| file.puts({lane: 6, ts: Time.utc.to_rfc3339, started: Time.utc.to_rfc3339, pass: false, reasons: ["old"]}.to_json) }
      rows = Lab::Race.standings(log).to_h { |row| {row.lane, row} }
      rows[0].attempts.should eq(2)
      rows[0].checks.should eq(1)
      rows[0].check_passes.should eq(1)
      rows[0].first_pass.should_not be_nil
      rows[2].first_pass.should be_nil
      rows[2].attempts.should eq(0)
      rows[5].running.should be_true
      rows[5].first_pass.should be_nil
      rows[6].attempts.should eq(1)
      rows[6].last_reasons.should eq(["old"])
      io = IO::Memory.new
      Lab::Race.print(log, io)
      io.to_s.should contain("checks")
      io.to_s.should contain("running")
    end
  end

  it "writes one terminal row per attempt, to the saved log and builder" do
    with_log do |log|
      saved = "#{log}.saved"
      reserve(1, "r", "a")
      Lab::Race.finish("interrupted", 1, "r", false, {"attempt_id" => field("a")}, log: saved, builder: "terra-worker").should be_true
      Lab::Race.finish("interrupted", 1, "r", false, {"attempt_id" => field("a")}, log: saved, builder: "terra-worker").should be_false
      Lab::Race.finish("completed", 1, "r", false, {"attempt_id" => field("a")}, log: saved).should be_false
      rows = Lab::Race.rows(saved)
      rows.size.should eq(1)
      rows[0]["builder"].should eq("terra-worker")
      rows[0]["name"].should eq("Terra")
    end
  end
end
