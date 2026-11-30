require "rosegold"
require "./names"

module Lab
  SURFACE_Y   = -60
  PARK_HEIGHT =  40

  class CommandError < Exception; end

  class CommandTimeout < CommandError; end

  def self.lane_spacing : Int32
    (ENV["LAB_LANE_SPACING"]? || "13").to_i
  end

  def self.lane_columns : Int32
    (ENV["LAB_LANE_COLUMNS"]? || "2").to_i.clamp(1, LANES)
  end

  # Lanes sit in a grid so the whole farm fits one overhead view. A lane box spans 29 blocks along x.
  def self.column_spacing : Int32
    (ENV["LAB_COLUMN_SPACING"]? || "32").to_i
  end

  def self.origin(lane : Int32) : Rosegold::Vec3i
    Rosegold::Vec3i.new((lane % lane_columns) * column_spacing, SURFACE_Y, (lane // lane_columns) * lane_spacing)
  end

  def self.parse_address(address : String) : Tuple(String, Int32)
    host, _, port = address.rpartition(':')
    host.empty? ? {address, 25565} : {host, port.to_i}
  end

  record Box, min : Rosegold::Vec3i, max : Rosegold::Vec3i do
    def each(&)
      (min.x..max.x).each do |x|
        (min.y..max.y).each do |y|
          (min.z..max.z).each { |z| yield Rosegold::Vec3i.new(x, y, z) }
        end
      end
    end

    def to_s(io : IO) : Nil
      io << min.x << ' ' << min.y << ' ' << min.z << ' ' << max.x << ' ' << max.y << ' ' << max.z
    end
  end

  class Admin
    getter lane : Int32
    getter name : String
    getter bot : Rosegold::Bot
    @messages = [] of String

    def initialize(@lane, address : String)
      @name = "labadmin#{lane}"
      host, port = Lab.parse_address(address)
      client = Rosegold::Client.new(host, port, offline: {uuid: Lab.offline_uuid(@name), username: @name})
      @bot = Rosegold::Bot.new(client)
      client.on(Rosegold::Clientbound::SystemChatMessage) do |packet|
        text = packet.message.to_s
        @messages << text unless packet.overlay? || text.starts_with?('[')
      end
    end

    def connect : self
      @bot.client.join_game
      chat "/gamemode spectator"
      wait_until("#{@name} in spectator mode", 100) { @bot.gamemode == 3 }
      park
      self
    end

    def disconnect : Nil
      @bot.disconnect("lab admin done") if @bot.connected?
    end

    def park_position : Rosegold::Vec3d
      o = Lab.origin(lane)
      Rosegold::Vec3d.new(o.x + 14.5, SURFACE_Y + PARK_HEIGHT, o.z + 8.5)
    end

    def park : Nil
      target = park_position
      chat "/tp #{@name} #{target.x} #{target.y} #{target.z} 0 90"
      wait_until("admin parked at #{target}", 200) { (@bot.location - target).length < 1 }
    end

    def chat(message : String) : Nil
      @bot.chat message
    end

    def command(message : String, expect : Regex, ticks : Int32 = 100) : Regex::MatchData
      @messages.clear
      chat message
      found = nil
      wait_until("feedback for #{message.inspect}", ticks) do
        found = @messages.each.compact_map { |line| expect.match(line) }.first?
        !found.nil?
      end
      found.not_nil!
    rescue ex : CommandError
      raise CommandError.new("#{ex.message}; got #{@messages.last(3).inspect}")
    end

    def wait_until(what : String, ticks : Int32, &) : Nil
      ticks.times do
        return if yield
        raise CommandError.new("admin disconnected while waiting for #{what}") unless @bot.connected?
        @bot.wait_tick
      end
      raise CommandTimeout.new("timed out after #{ticks} ticks waiting for #{what}") unless yield
    end

    def block_name(position : Rosegold::Vec3i) : String?
      @bot.block_at(position).try(&.name)
    end

    def block_at(position : Rosegold::Vec3i)
      @bot.block_at(position)
    end

    def forceload(box : Box) : Nil
      chat "/forceload add #{box.min.x} #{box.min.z} #{box.max.x} #{box.max.z}"
      wait_loaded(box)
    end

    def wait_loaded(box : Box, ticks : Int32 = 400) : Nil
      corners = [box.min.x, box.max.x].flat_map { |x| [box.min.z, box.max.z].map { |z| Rosegold::Vec3i.new(x, box.min.y, z) } }
      wait_until("chunks loaded for #{box}", ticks) { corners.all? { |cell| @bot.block_at(cell) } }
    end

    def fill(box : Box, block : String, ticks : Int32 = 200) : Nil
      chat "/fill #{box} #{block}"
      expect_blocks(box, block, ticks)
    end

    def setblock(position : Rosegold::Vec3i, block : String, ticks : Int32 = 100) : Nil
      chat "/setblock #{position.x} #{position.y} #{position.z} #{block}"
      expect_blocks(Box.new(position, position), block, ticks)
    end

    def expect_blocks(box : Box, block : String, ticks : Int32) : Nil
      name = block.sub(/\[.*\z/, "").lchop("minecraft:")
      wrong = [] of String
      begin
        wait_until("#{block} in #{box}", ticks) do
          wrong.clear
          box.each do |cell|
            actual = block_name(cell)
            wrong << "#{cell.x},#{cell.y},#{cell.z}=#{actual || "unloaded"}" unless actual == name
            break if wrong.size >= 5
          end
          wrong.empty?
        end
      rescue ex : CommandError
        raise CommandError.new("#{ex.message}: #{wrong.join(", ")}")
      end
    end

    def kill_items(box : Box) : Nil
      kill(box, "type=minecraft:item")
    end

    def kill(box : Box, filter : String) : Nil
      dx = box.max.x - box.min.x + 1
      dy = box.max.y - box.min.y + 1
      dz = box.max.z - box.min.z + 1
      chat "/kill @e[#{filter},x=#{box.min.x},y=#{box.min.y},z=#{box.min.z},dx=#{dx},dy=#{dy},dz=#{dz}]"
    end

    def online?(player : String) : Bool
      @bot.client.player_list.values.any? { |entry| entry.name == player }
    end

    def gamemode(player : String, mode : String) : Nil
      chat "/gamemode #{mode} #{player}"
      5.times do
        return if command("/execute if entity @a[name=#{player},gamemode=#{mode}]", /Test (passed|failed)/)[1] == "passed"
        @bot.wait_ticks(5)
      end
      raise CommandError.new("#{player} is not in #{mode} mode")
    end

    def clear(player : String) : Nil
      command("/clear #{player}", /#{player}/)
    end

    def count(player : String, item : String) : Int32
      match = command("/clear #{player} #{item} 0", /(?:Found (\d+) matching item|No items were found).*#{player}/)
      match[1]?.try(&.to_i) || 0
    end

    def give(player : String, item : String, amount : Int32) : Nil
      command("/give #{player} #{item} #{amount}", /Gave #{amount} .* to #{player}/)
      have = count(player, item)
      raise CommandError.new("#{player} has #{have} #{item}, expected #{amount}") unless have == amount
    end

    def tp(player : String, x, y, z, yaw = 0, pitch = 0) : Nil
      command("/tp #{player} #{x} #{y} #{z} #{yaw} #{pitch}", /Teleported #{player}/)
    end

    def position(player : String) : Array(Float64)?
      match = command("/data get entity #{player} Pos", /#{player} has the following entity data: \[(.*)\]/)
      match[1].split(',').map { |value| value.strip.rchop('d').to_f }
    rescue CommandError
      nil
    end
  end
end
