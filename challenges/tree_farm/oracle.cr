require "./fixture"

module TreeFarm
  record Judgement, pass : Bool, checks : Hash(String, Bool), logs_remaining : Array(Array(Int32)),
    saplings_missing : Array(Hash(String, String | Array(Int32))), beam_damaged : Array(Hash(String, String | Array(Int32))),
    unloaded : Int32, leaves_remaining : Int32

  def self.judge(admin : Lab::Admin, layout : Layout) : Judgement
    admin.wait_loaded(layout.box)
    logs = [] of Array(Int32)
    leaves = 0
    unloaded = 0
    layout.box.each do |cell|
      name = admin.block_name(cell)
      if name.nil?
        unloaded += 1
      elsif name.ends_with?("_log")
        logs << [cell.x, cell.y, cell.z]
      elsif name.ends_with?("_leaves")
        leaves += 1
      end
    end
    missing = layout.bases.compact_map do |base|
      name = admin.block_name(base)
      next if name == "oak_sapling"
      {"base" => [base.x, base.y, base.z], "found" => name || "unloaded"}
    end
    damaged = layout.beam.compact_map do |cell, block|
      name = admin.block_name(cell)
      next if name == block
      {"cell" => [cell.x, cell.y, cell.z], "want" => block, "found" => name || "unloaded"}
    end
    checks = {
      "lane_loaded"      => unloaded == 0,
      "no_logs_in_box"   => logs.empty? && unloaded == 0,
      "saplings_planted" => missing.empty?,
      "beam_intact"      => damaged.empty?,
    }
    Judgement.new(checks.values.all?, checks, logs, missing, damaged, unloaded, leaves)
  end
end
