require "spec"

module Lab
  ROOT = File.expand_path("..", __DIR__)
end

require "../lab/attempt"
require "../lab/race"

def scratch_dir : String
  path = File.join(Dir.tempdir, "botlab-spec-#{Random.rand(1_000_000_000)}")
  Dir.mkdir_p(path)
  path
end
