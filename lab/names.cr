require "uuid"
require "digest/md5"

module Lab
  LANES      = 8
  LANE_NAMES = {"haiku" => 0, "sonnet" => 1, "luna" => 2, "terra" => 3, "sol" => 4, "opus" => 5, "terra-b" => 6, "reference" => 7, "grok" => 7}

  def self.slot(value : String) : Int32?
    name = value.downcase
    number = LANE_NAMES[name]? || name.lchop("lane").to_i?
    number if number && 0 <= number < LANES
  end

  def self.lane_name(slot : Int32) : String
    LANE_NAMES.key_for?(slot) || "lab_lane#{slot}"
  end

  def self.builder : String
    ENV["BUILDER"]?.presence || "reference"
  end

  def self.author(builder : String = self.builder) : String
    short = builder.downcase.sub(/-(worker|scout|reviewer|architect|fixer)\z/, "").tr("-", "_").gsub(/[^a-z0-9_]/, "")
    short.empty? ? "reference" : short[0, 16]
  end

  def self.username(slot : Int32, builder : String = self.builder) : String
    "#{author(builder)[0, 13]}_#{slot}"
  end

  def self.lane_label(slot : Int32, builder : String = self.builder) : String
    author(builder).split('_').reject(&.empty?).map(&.capitalize).join(' ')
  end

  def self.offline_uuid(name : String) : String
    bytes = Digest::MD5.digest("OfflinePlayer:#{name}")
    bytes[6] = (bytes[6] & 0x0f) | 0x30
    bytes[8] = (bytes[8] & 0x3f) | 0x80
    UUID.new(bytes).to_s
  end
end
