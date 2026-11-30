require "json"

module Lab
  module Lint
    record Hit, file : String, line : Int32, rule : String, text : String do
      include JSON::Serializable
    end

    ADMIN_COMMANDS = %w[fill setblock clone give tp teleport gamemode clear data execute summon kill effect item op deop gamerule time weather forceload place enchant xp experience attribute]
    ADMIN_LITERAL  = /\A\s*\/(#{ADMIN_COMMANDS.join("|")})\b/

    RAW_RULES = {
      "admin command" => /["'`]\s*\/(#{ADMIN_COMMANDS.join("|")})\b/,
      "harness files" => /\blab\/|challenges\/[^"']*(fixture|oracle)|\btmp\//,
      "lab identity"  => /labadmin|lab_lane/i,
      "viewer secret" => /VIEWER_SECRET|\bENV\.(each|to_h|keys|values|select|reject|map)\b/,
    }

    CODE_RULES = {
      "core Bot"               => /\bRosegold::Bot\b/,
      "core Client"            => /\bRosegold::Client\b/,
      "reopens Rosegold"       => /^\s*(class|module|struct|lib)\s+(::)?Rosegold\b/,
      "alias of core Rosegold" => /\balias\s+\w+\s*=\s*(::)?Rosegold\b(?!::CivMC)/,
      "raw client access"      => /\.client\b/,
      "world access"           => /\.world\b|\.(block_at|find_blocks?|nearest_entity|entities)\b|\b(block_at|find_blocks?|nearest_entity|entities)\s*\(/,
      "subprocess"             => /\bProcess\b|`[^`]*`|%x[({\[]|\bsystem\s*\(/,
      "network outside facade" => /\b(HTTP::Client|TCPSocket|UDPSocket|Socket)\b|\brcon\b|\bdocker\b/i,
    }

    ALLOWED_ENV = %w[SERVER_ADDRESS BOT_NAME LAYOUT_FILE GO_FILE VIEWER_PORT VIEWER_HOLD_SECONDS]
    ENV_KEY     = /\bENV(?:\[|\.fetch\(|\.has_key\?\(|\.\[\]\?\()\s*"(\d+)"/
    REQUIRE     = /(?:^|;)\s*require\s+"(\d+)"/

    # Splits a source file into per-line views. `code` drops comments. `bare` also replaces
    # each literal's text with its index into `literals`, keeping interpolated code, so code
    # rules see `"#{bot.world}"` but not `"entities"`.
    class Scanner
      OPENERS     = {'(' => ')', '[' => ']', '{' => '}', '<' => '>', '|' => '|'}
      REGEX_AFTER = "(,=~!|&;{[:?+-*<>^%"

      getter code = [] of String
      getter bare = [] of String
      getter literal_ids = [] of Array(Int32)
      getter literals = [] of String

      def initialize(source : String)
        @chars = source.chars
        @pos = 0
        @line_code = String::Builder.new
        @line_bare = String::Builder.new
        @line_ids = [] of Int32
        @heredocs = [] of {String, Bool, Int32}
        scan_code(false)
        flush
      end

      private def peek(offset = 0) : Char?
        @chars[@pos + offset]?
      end

      private def flush : Nil
        @code << @line_code.to_s
        @bare << @line_bare.to_s
        @literal_ids << @line_ids
        @line_code = String::Builder.new
        @line_bare = String::Builder.new
        @line_ids = [] of Int32
      end

      private def emit(text : Char | String) : Nil
        @line_code << text
        @line_bare << text
      end

      private def take : Char
        char = @chars[@pos]
        @pos += 1
        char
      end

      private def previous_significant : Char?
        index = @pos - 1
        while index >= 0
          char = @chars[index]
          return nil if char == '\n'
          return char unless char.whitespace?
          index -= 1
        end
        nil
      end

      private def operand_before? : Bool
        before = @pos > 0 ? @chars[@pos - 1] : nil
        !!before && (before.alphanumeric? || before.in?('_', ')', ']', '}'))
      end

      # Scans code to the end of the file, or to the `}` that closes an interpolation.
      private def scan_code(interpolation : Bool) : Nil
        depth = 0
        while char = peek
          case char
          when '\n'
            @pos += 1
            flush
            scan_heredocs
          when '#'
            while (next_char = peek) && next_char != '\n'
              @pos += 1
            end
          when '{'
            depth += 1
            emit(take)
          when '}'
            return if interpolation && depth == 0
            depth -= 1
            emit(take)
          when '"', '`'
            emit(take)
            scan_literal(char, char, true)
          when '\''
            scan_char
          when '%'
            scan_percent
          when '<'
            scan_heredoc_start
          when '/'
            before = previous_significant
            if before.nil? || REGEX_AFTER.includes?(before)
              emit(take)
              scan_literal('/', '/', true)
            else
              emit(take)
            end
          else
            emit(take)
          end
        end
      end

      private def scan_char : Nil
        close = if peek(1) == '\\'
                  (3..12).find { |offset| peek(offset) == '\'' }
                elsif peek(1) && peek(1) != '\n' && peek(2) == '\''
                  2
                end
        unless close
          emit(take)
          return
        end
        (close + 1).times { @line_code << take }
        @line_bare << "''"
      end

      private def scan_percent : Nil
        kind = peek(1)
        prefix = kind if kind && kind.in?('q', 'Q', 'w', 'i', 'r', 'x')
        open = peek(prefix ? 2 : 1)
        close = open.try { |char| OPENERS[char]? }
        if open.nil? || close.nil? || operand_before?
          emit(take)
          return
        end
        (prefix ? 3 : 2).times { emit(take) }
        scan_literal(open, close, prefix.nil? || prefix.in?('Q', 'r', 'x'))
      end

      # `<<-IDENT` always opens a heredoc in Crystal; its body starts on the next line.
      private def scan_heredoc_start : Nil
        quoted = peek(3) == '\''
        start = @pos + (quoted ? 4 : 3)
        finish = start
        while (char = @chars[finish]?) && (char.alphanumeric? || char == '_')
          finish += 1
        end
        if peek(1) != '<' || peek(2) != '-' || finish == start || !@chars[start].letter? && @chars[start] != '_' || (quoted && @chars[finish]? != '\'')
          emit(take)
          return
        end
        ident = @chars[start...finish].join
        (finish - @pos + (quoted ? 1 : 0)).times { @line_code << take }
        id = @literals.size
        @literals << ""
        @line_ids << id
        @line_bare << "<<-\"" << id << '"'
        @heredocs << {ident, !quoted, id}
      end

      private def scan_heredocs : Nil
        while heredoc = @heredocs.shift?
          ident, interpolates, id = heredoc
          content = String::Builder.new
          while peek
            line_end = (@pos...@chars.size).find { |index| @chars[index] == '\n' } || @chars.size
            if @chars[@pos...line_end].join.strip == ident
              (line_end - @pos).times { @line_code << take }
              break
            end
            while (char = peek) && char != '\n'
              if char == '\\'
                @line_code << take
                content << char
                if (escaped = peek) && escaped != '\n'
                  @line_code << take
                  content << escaped
                end
              elsif interpolates && char == '#' && peek(1) == '{'
                @pos += 2
                @line_code << "\#{"
                @line_bare << ' '
                scan_code(true)
                @line_code << take if peek == '}'
                @line_bare << ' '
                content << "\#{}"
              else
                @line_code << take
                content << char
              end
            end
            if peek == '\n'
              @pos += 1
              flush
              content << '\n'
            end
          end
          @literals[id] = content.to_s
        end
      end

      # Consumes a literal after its opening delimiter; nested delimiters and escapes stay
      # inside it, and `#{...}` is scanned as code.
      private def scan_literal(open : Char, close : Char, interpolates : Bool) : Nil
        id = @literals.size
        @literals << ""
        @line_ids << id
        @line_bare << id
        content = String::Builder.new
        depth = 0
        while char = peek
          if char == '\\'
            @line_code << take
            content << char
            if (escaped = peek) && escaped != '\n'
              @line_code << take
              content << escaped
            end
          elsif char == '\n'
            @pos += 1
            flush
            content << char
          elsif interpolates && char == '#' && peek(1) == '{'
            @pos += 2
            @line_code << "\#{"
            @line_bare << ' '
            scan_code(true)
            if peek == '}'
              @line_code << take
              @line_bare << ' '
            end
            content << "\#{}"
          elsif char == close && depth == 0
            emit(take)
            break
          else
            depth += 1 if open != close && char == open
            depth -= 1 if open != close && char == close
            @line_code << take
            content << char
          end
        end
        @literals[id] = content.to_s
      end
    end

    def self.files(root : String) : Array(String)
      all = Dir.glob(File.join(root, "src", "**", "*.cr")).sort
      starter = File.join(root, "src", "bot.cr")
      others = all.reject(&.==(starter))
      return all if others.size == all.size || others.any? { |path| requires_starter?(path, starter) }
      others
    end

    private def self.requires_starter?(path : String, starter : String) : Bool
      File.read(path).scan(/^\s*require\s+"(\.{1,2}\/[^"]*)"/m).any? do |match|
        target = File.expand_path(match[1], File.dirname(path))
        target = "#{target}.cr" unless target.ends_with?(".cr")
        target == starter
      end
    end

    def self.check(root : String) : Array(Hit)
      src = File.join(root, "src")
      hits = [] of Hit
      files(root).each do |path|
        relative = path.lchop(root).lchop('/')
        lines = File.read_lines(path)
        scan = Scanner.new(File.read(path))
        scan.code.each_with_index do |text, index|
          next if text.blank?
          bare = scan.bare[index]
          line = (lines[index]? || text).strip
          literal = ->(match : Regex::MatchData) { scan.literals[match[1].to_i]? || "" }
          hit = ->(rule : String) { hits << Hit.new(relative, index + 1, rule, line) }
          RAW_RULES.each { |rule, pattern| hit.call(rule) if pattern.matches?(text) }
          if !RAW_RULES["admin command"].matches?(text) && scan.literal_ids[index].any? { |id| ADMIN_LITERAL.matches?(scan.literals[id]) }
            hit.call("admin command")
          end
          CODE_RULES.each { |rule, pattern| hit.call(rule) if pattern.matches?(bare) }
          bare.scan(REQUIRE) do |match|
            target = literal.call(match)
            hit.call("core require") if target =~ /\Arosegold(\/.*)?\z/
            next unless target.starts_with?('.') || target.starts_with?('/')
            resolved = File.expand_path(target, File.dirname(path))
            hit.call("require outside src") unless resolved == src || resolved.starts_with?(src + "/")
          end
          if bare =~ /\boffline:|\bBot\.new\b/
            named = bare.scan(/offline:\s*ENV\[\s*"(\d+)"\s*\]/).any? { |match| literal.call(match) == "BOT_NAME" }
            hit.call("offline name not ENV[\"BOT_NAME\"]") unless named
          end
          allowed = bare.scan(ENV_KEY).count { |match| ALLOWED_ENV.includes?(literal.call(match)) }
          unless bare.scan(/\bENV\b/).size == allowed
            hit.call("environment other than #{ALLOWED_ENV.join(", ")}")
          end
        end
      end
      hits
    end
  end
end

if {"lint", "crystal-run-lint.tmp"}.includes?(File.basename(PROGRAM_NAME))
  root = ARGV.first? || File.expand_path("..", __DIR__)
  hits = Lab::Lint.check(root)
  if hits.empty?
    puts "lint ok"
  else
    hits.each { |hit| STDERR.puts "#{hit.file}:#{hit.line}: #{hit.rule}: #{hit.text}" }
    exit 1
  end
end
