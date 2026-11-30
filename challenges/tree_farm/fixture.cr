require "json"
require "../../lab/admin"

module TreeFarm
  ROWS              = 3
  TREES_PER_ROW     = 5
  ROW_SPACING       = 4
  TREE_SPACING      = 4
  FIRST_TREE_OFFSET = 4
  TRUNK_HEIGHT      = 5
  FAR_OFFSET        = FIRST_TREE_OFFSET + TREES_PER_ROW * TREE_SPACING
  LOG               = "minecraft:oak_log"
  LEAVES            = "minecraft:oak_leaves[persistent=true]"
  SAPLING           = "minecraft:oak_sapling"
  ITEMS             = {"minecraft:iron_axe" => 1, "minecraft:oak_sapling" => 32, "minecraft:bread" => 16}

  alias Cell = Tuple(Rosegold::Vec3i, String)

  struct Layout
    getter lane : Int32
    getter origin : Rosegold::Vec3i

    def initialize(@lane)
      @origin = Lab.origin(lane)
    end

    def entry_x : Int32
      origin.x + 2
    end

    def far_x : Int32
      entry_x + FAR_OFFSET
    end

    def row_zs : Array(Int32)
      (0...ROWS).map { |i| origin.z + 4 + i * ROW_SPACING }
    end

    def beam_y : Int32
      origin.y - 1
    end

    def home_row(x : Int32) : Array(Cell)
      (row_zs.first..row_zs.last).map { |z| {Rosegold::Vec3i.new(x, beam_y, z), "glass_pane"} }
    end

    def row_cells(z : Int32) : Array(Cell)
      (entry_x + 1..far_x - 1).map do |x|
        offset = x - entry_x - FIRST_TREE_OFFSET
        dirt = offset >= 0 && offset % TREE_SPACING == 0 && offset // TREE_SPACING < TREES_PER_ROW
        {Rosegold::Vec3i.new(x, beam_y, z), dirt ? "dirt" : "glass_pane"}
      end
    end

    def row_bases(z : Int32) : Array(Rosegold::Vec3i)
      row_cells(z).select { |_, block| block == "dirt" }.map { |cell, _| cell.up }
    end

    def beam : Array(Cell)
      home_row(entry_x) + home_row(far_x) + row_zs.flat_map { |z| row_cells(z) }
    end

    def bases : Array(Rosegold::Vec3i)
      row_zs.flat_map { |z| row_bases(z) }
    end

    def lane_start : Rosegold::Vec3i
      Rosegold::Vec3i.new(entry_x, origin.y, row_zs.first)
    end

    def box : Lab::Box
      Lab::Box.new(origin.plus(0, -3, row_zs.first - origin.z - 2), origin.plus(FAR_OFFSET + 4, 15, row_zs.last - origin.z + 2))
    end

    def floor_box : Lab::Box
      Lab::Box.new(box.min.down, Rosegold::Vec3i.new(box.max.x, box.min.y - 1, box.max.z))
    end

    def ground_box : Lab::Box
      Lab::Box.new(Rosegold::Vec3i.new(box.min.x - 1, box.min.y - 1, box.min.z), Rosegold::Vec3i.new(box.max.x + 1, origin.y - 1, box.max.z))
    end

    def to_json(json : JSON::Builder) : Nil
      cells = ->(list : Array(Cell)) { list.map { |cell, block| {"pos" => vec(cell), "block" => block} } }
      json.object do
        json.field "lane_start", vec(lane_start)
        json.field "axis", "+x"
        json.field "home_rows", {"entry" => cells.call(home_row(entry_x)), "far" => cells.call(home_row(far_x))}
        json.field "rows", row_zs.map { |z| {"cells" => cells.call(row_cells(z)), "trees" => row_bases(z).map { |base| {"base" => vec(base)} }} }
        json.field "trunk_height", TRUNK_HEIGHT
        json.field "species", "oak"
        json.field "soil", "dirt"
        json.field "bounds", {"min" => vec(box.min), "max" => vec(box.max)}
      end
    end

    def vec(v : Rosegold::Vec3i)
      [v.x, v.y, v.z]
    end

    def expected : Hash(Rosegold::Vec3i, String)
      cells = {} of Rosegold::Vec3i => String
      box.each { |cell| cells[cell] = "air" }
      beam.each { |cell, block| cells[cell] = block }
      bases.each do |base|
        canopy(base).each { |cell| cells[cell] = "oak_leaves" }
        TRUNK_HEIGHT.times { |dy| cells[base.up(dy)] = "oak_log" }
      end
      cells
    end

    def canopy(base : Rosegold::Vec3i) : Array(Rosegold::Vec3i)
      cells = [] of Rosegold::Vec3i
      {3 => 2, 4 => 2, 5 => 1, 6 => 1}.each do |dy, radius|
        (-radius..radius).each do |dx|
          (-radius..radius).each do |dz|
            next if dx.abs == radius && dz.abs == radius && (radius == 2 || dy == 6)
            cells << base.plus(dx, dy, dz)
          end
        end
      end
      cells
    end
  end

  def self.reset_world(admin : Lab::Admin, layout : Layout) : Nil
    box = layout.box
    ground = layout.ground_box
    admin.forceload(ground)
    admin.kill(box, "type=!minecraft:player")
    admin.chat "/fill #{ground.min.x} #{ground.min.y} #{ground.min.z} #{ground.max.x} #{ground.min.y} #{ground.max.z} minecraft:bedrock"
    admin.chat "/fill #{ground.min.x} #{ground.min.y + 1} #{ground.min.z} #{ground.max.x} #{ground.max.y - 1} #{ground.max.z} minecraft:dirt"
    admin.chat "/fill #{ground.min.x} #{ground.max.y} #{ground.min.z} #{ground.max.x} #{ground.max.y} #{ground.max.z} minecraft:grass_block"
    admin.fill(layout.floor_box, "minecraft:bedrock")
    admin.fill(box, "minecraft:air")
    solid = layout.beam.map { |cell, _| cell }.to_set
    layout.beam.each do |cell, block|
      if block == "glass_pane"
        sides = {"north" => cell.plus(0, 0, -1), "south" => cell.plus(0, 0, 1), "east" => cell.plus(1, 0, 0), "west" => cell.plus(-1, 0, 0)}
        state = sides.select { |_, neighbour| solid.includes?(neighbour) }.keys.map { |side| "#{side}=true" }.join(",")
        admin.chat "/setblock #{cell.x} #{cell.y} #{cell.z} minecraft:glass_pane[#{state}]"
      else
        admin.chat "/setblock #{cell.x} #{cell.y} #{cell.z} minecraft:#{block}"
      end
    end
    leaves = layout.bases.flat_map { |base| layout.canopy(base) }.to_set
    layout.bases.each do |base|
      layout.canopy(base).group_by(&.y).each_value do |layer|
        xs = layer.map(&.x)
        zs = layer.map(&.z)
        admin.chat "/fill #{xs.min} #{layer.first.y} #{zs.min} #{xs.max} #{layer.first.y} #{zs.max} #{LEAVES}"
        (xs.min..xs.max).each do |x|
          (zs.min..zs.max).each do |z|
            admin.chat "/setblock #{x} #{layer.first.y} #{z} minecraft:air" unless leaves.includes?(Rosegold::Vec3i.new(x, layer.first.y, z))
          end
        end
      end
      admin.fill(Lab::Box.new(base, base.up(TRUNK_HEIGHT - 1)), LOG)
    end
    verify_world(admin, layout)
    admin.kill(box, "type=!minecraft:player")
    label(admin, layout)
  end

  def self.label(admin : Lab::Admin, layout : Layout) : Nil
    tag = "lab_label_#{layout.lane}"
    o = layout.origin
    admin.chat "/kill @e[type=minecraft:text_display,tag=#{tag}]"
    text = Lab.lane_label(layout.lane)
    admin.command(%(/summon minecraft:text_display #{layout.entry_x + 0.5} #{o.y + 10} #{layout.row_zs[ROWS // 2] + 0.5} {text:"#{text}",billboard:"center",background:1073741824,Tags:["lab_label","#{tag}"],transformation:{left_rotation:[0f,0f,0f,1f],right_rotation:[0f,0f,0f,1f],translation:[0f,0f,0f],scale:[4f,4f,4f]}}), /Summoned new/)
    count = admin.command("/execute if entity @e[type=minecraft:text_display,tag=#{tag}]", /Test (passed|failed)(?:, count: (\d+))?/)
    raise Lab::CommandError.new("lane label #{tag} missing after summon") unless count[1] == "passed"
  end

  def self.verify_world(admin : Lab::Admin, layout : Layout) : Nil
    expected = layout.expected
    wrong = [] of String
    begin
      admin.wait_until("lane #{layout.lane} to match the fixture", 200) do
        wrong.clear
        expected.each do |cell, name|
          actual = admin.block_name(cell)
          wrong << "#{cell.x},#{cell.y},#{cell.z}=#{actual || "unloaded"} (want #{name})" unless actual == name
          break if wrong.size >= 5
        end
        wrong.empty?
      end
    rescue ex : Lab::CommandError
      raise Lab::CommandError.new("#{ex.message}: #{wrong.join(", ")}")
    end
  end

  def self.prepare_player(admin : Lab::Admin, layout : Layout, player : String) : Nil
    start = layout.lane_start
    admin.gamemode(player, "survival")
    admin.clear(player)
    ITEMS.each { |item, amount| admin.give(player, item, amount) }
    admin.chat "/effect clear #{player}"
    admin.command("/effect give #{player} minecraft:instant_health 1 10 true", /Applied effect .* to #{player}/)
    admin.command("/effect give #{player} minecraft:saturation 1 20 true", /Applied effect .* to #{player}/)
    admin.tp(player, start.x + 0.5, start.y, start.z + 0.5, -90, 0)
    admin.wait_until("#{player} at lane start", 100) do
      pos = admin.position(player)
      !pos.nil? && (pos[0] - start.x - 0.5).abs < 0.3 && (pos[2] - start.z - 0.5).abs < 0.3 && (pos[1] - start.y).abs < 0.6
    end
  end

  def self.cleanup(admin : Lab::Admin, layout : Layout) : Nil
    admin.fill(layout.box, "minecraft:air")
    admin.kill_items(layout.box)
  end
end
