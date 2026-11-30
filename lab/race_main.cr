require "./admin"
require "./race"

module Lab
  ROOT = File.expand_path("..", __DIR__)
end

log = ARGV.first? || Lab::Race.path
unless File.exists?(log)
  STDERR.puts "no race log at #{log}"
  exit 1
end
Lab::Race.print(log)
