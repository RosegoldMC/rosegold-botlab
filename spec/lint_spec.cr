require "./spec_helper"
require "../lab/lint"

private def rules(source : String) : Array(String)
  root = scratch_dir
  Dir.mkdir_p(File.join(root, "src"))
  File.write(File.join(root, "src", "main.cr"), source)
  Lab::Lint.check(root).map(&.rule)
ensure
  FileUtils.rm_rf(root) if root
end

describe Lab::Lint do
  it "flags world access inside an interpolation" do
    rules(%q(puts "#{bot.world}")).should contain("world access")
    rules(%q(puts "a #{"b"} #{bot.client.x}")).should contain("raw client access")
  end

  it "ignores rule words in plain and percent literals" do
    rules(%q(puts "entities")).should be_empty
    rules(%q(puts %q(.entities))).should be_empty
    rules(%q(puts %Q(.world #{1}))).should be_empty
    rules(%q(puts %(.client))).should be_empty
    rules(%q(label = %w[.world entities])).should be_empty
  end

  it "flags code after a literal that contains a comment sign or quote" do
    rules(%q(x = %q(# "); bot.world)).should contain("world access")
    rules(%q(c = '"'; bot.world)).should contain("world access")
  end

  it "flags interpolation inside a percent literal that interpolates" do
    rules(%q(puts %Q(#{bot.world}))).should contain("world access")
  end

  it "flags a core require but not the facade" do
    rules(%q(require "rosegold")).should contain("core require")
    rules(%q(require "rosegold/bot")).should contain("core require")
    rules(%q(require "rosegold-civmc")).should be_empty
    rules(%q(puts %q(; require "rosegold"))).should be_empty
  end

  it "flags an alias of core Rosegold" do
    rules("alias Core = Rosegold").should contain("alias of core Rosegold")
    rules("alias Facade = Rosegold::CivMC").should be_empty
  end

  it "checks the offline name only in code" do
    rules(%q(puts "offline: yes")).should be_empty
    rules(%q(bot = Rosegold::CivMC::Bot.new(ENV["SERVER_ADDRESS"], offline: ENV["BOT_NAME"]))).should be_empty
    rules(%q(bot = Rosegold::CivMC::Bot.new(ENV["SERVER_ADDRESS"], offline: "steve"))).should contain(%q(offline name not ENV["BOT_NAME"]))
  end

  it "requires the offline name on every Bot.new" do
    rules(%q(bot = Rosegold::CivMC::Bot.new(ENV["SERVER_ADDRESS"]))).should contain(%q(offline name not ENV["BOT_NAME"]))
    rules(%q(bot = Rosegold::CivMC::Bot.new)).should contain(%q(offline name not ENV["BOT_NAME"]))
    rules(%q(puts "Bot.new")).should be_empty
  end

  it "skips the starter src/bot.cr unless another source requires it" do
    root = scratch_dir
    begin
      Dir.mkdir_p(File.join(root, "src"))
      File.write(File.join(root, "src", "bot.cr"), %q(bot = Rosegold::CivMC::Bot.new(ENV["SERVER_ADDRESS"])))
      File.write(File.join(root, "src", "farm.cr"), %q(puts 1))
      Lab::Lint.check(root).should be_empty
      File.write(File.join(root, "src", "farm.cr"), %q(require "./bot"))
      Lab::Lint.check(root).map(&.rule).should contain(%q(offline name not ENV["BOT_NAME"]))
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "checks environment keys, including interpolated ones" do
    rules(%q(puts "ENV is fine")).should be_empty
    rules(%q(x = ENV["HOME"])).should contain("environment other than #{Lab::Lint::ALLOWED_ENV.join(", ")}")
    rules(%q(x = ENV["#{"BOT_NAME"}"])).should_not be_empty
    rules(%q(x = %q(ENV["BOT_NAME"]); y = ENV["HOME"])).should_not be_empty
  end

  it "flags admin commands in any literal" do
    rules(%q(bot.chat "/give @s diamond")).should contain("admin command")
    rules(%q(bot.chat %q(/tp 0 0 0))).should contain("admin command")
    rules(%q(bot.chat "hello /give")).should be_empty
  end

  it "flags subprocesses in backticks and %x" do
    rules("x = `ls`").should contain("subprocess")
    rules("x = %x(ls)").should contain("subprocess")
  end

  it "keeps comments out and line numbers aligned across multi-line literals" do
    rules("# bot.world\nputs 1").should be_empty
    root = scratch_dir
    Dir.mkdir_p(File.join(root, "src"))
    File.write(File.join(root, "src", "main.cr"), "x = \"a\n.world\"\nbot.world\n")
    Lab::Lint.check(root).map { |hit| {hit.line, hit.rule} }.should eq([{3, "world access"}])
    FileUtils.rm_rf(root)
  end

  it "treats heredoc text as a literal and its interpolation as code" do
    rules("x = <<-EOS\n  bot.world entities\n  EOS\nputs x").should be_empty
    rules("x = <<-'EOS'\n  \#{bot.world}\n  EOS").should be_empty
    rules("x = <<-EOS\n  \#{bot.world}\n  EOS").should contain("world access")
    rules("bot.chat <<-EOS\n/give @s diamond\nEOS").should contain("admin command")
    root = scratch_dir
    Dir.mkdir_p(File.join(root, "src"))
    File.write(File.join(root, "src", "main.cr"), "puts(<<-A, <<-B)\n.world\nA\n.client\nB\nbot.world\n")
    Lab::Lint.check(root).map { |hit| {hit.line, hit.rule} }.should eq([{6, "world access"}])
    FileUtils.rm_rf(root)
  end

  it "keeps a shift operator as code" do
    rules("a = [] of Int32\na << -1; bot.world").should contain("world access")
  end

  it "treats a division as code, not a regex" do
    rules("x = a / 2; bot.world; y = b / 3").should contain("world access")
    rules(%q(x = /.world/)).should be_empty
    rules(%q(puts(/.world/))).should be_empty
    rules("x = a /b; bot.world; c = d/ e").should contain("world access")
  end
end
