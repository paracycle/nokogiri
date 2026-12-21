#!/usr/bin/env ruby
# frozen_string_literal: true

# Standalone, portable html5lib-tests full conformance runner for Nokogiri.
#
# Runs all 4 official html5lib-tests suites:
#   1. tokenizer/*.test          (Pure-Ruby Nokogiri::Pure::Html5::Tokenizer — token stream & parse errors)
#   2. tree-construction/**/*.dat (Pure-Ruby vs Native libgumbo vs WHATWG #document + errors)
#   3. encoding/**/*.dat         (Pure-Ruby vs Native HTML5 prescan/reencode & HTML4::EncodingReader)
#   4. serializer/*.test         (Pure-Ruby vs Native HTML5::Document#to_html vs html5lib expected)
#
# 100% portable: zero hardcoded user/machine paths.
#
# Usage:
#   ruby scripts/run_html5lib_conformance.rb [options]
#   ruby scripts/run_html5lib_conformance.rb --dir=/path/to/html5lib-tests --suite=all --json=/tmp/out.json
#   HTML5LIB_TESTS_DIR=/path/to/html5lib-tests ruby scripts/run_html5lib_conformance.rb --suite=tokenizer,tree

require "base64"
require "json"
require "open3"
require "optparse"
require "rbconfig"
require "tempfile"
require "time"

ROOT = File.expand_path("..", __dir__)
PURE_LIB = File.join(ROOT, "lib")
ALL_SUITES = %w[tokenizer tree encoding serializer].freeze

# Official WHATWG Encoding Standard label -> canonical name mapping (lowercase).
# https://encoding.spec.whatwg.org/#names-and-labels
WHATWG_ENCODING_LABELS = {
  # UTF-8
  "unicode-1-1-utf-8" => "utf-8",
  "unicode11utf8" => "utf-8",
  "unicode20utf8" => "utf-8",
  "utf-8" => "utf-8",
  "utf8" => "utf-8",
  "x-unicode20utf8" => "utf-8",
  # IBM866
  "866" => "ibm866",
  "cp866" => "ibm866",
  "csibm866" => "ibm866",
  "ibm866" => "ibm866",
  # ISO-8859-2
  "csisolatin2" => "iso-8859-2",
  "iso-8859-2" => "iso-8859-2",
  "iso-ir-101" => "iso-8859-2",
  "iso8859-2" => "iso-8859-2",
  "iso88592" => "iso-8859-2",
  "iso_8859-2" => "iso-8859-2",
  "iso_8859-2:1987" => "iso-8859-2",
  "l2" => "iso-8859-2",
  "latin2" => "iso-8859-2",
  # ISO-8859-3
  "csisolatin3" => "iso-8859-3",
  "iso-8859-3" => "iso-8859-3",
  "iso-ir-109" => "iso-8859-3",
  "iso8859-3" => "iso-8859-3",
  "iso88593" => "iso-8859-3",
  "iso_8859-3" => "iso-8859-3",
  "iso_8859-3:1988" => "iso-8859-3",
  "l3" => "iso-8859-3",
  "latin3" => "iso-8859-3",
  # ISO-8859-4
  "csisolatin4" => "iso-8859-4",
  "iso-8859-4" => "iso-8859-4",
  "iso-ir-110" => "iso-8859-4",
  "iso8859-4" => "iso-8859-4",
  "iso88594" => "iso-8859-4",
  "iso_8859-4" => "iso-8859-4",
  "iso_8859-4:1988" => "iso-8859-4",
  "l4" => "iso-8859-4",
  "latin4" => "iso-8859-4",
  # ISO-8859-5
  "csisolatincyrillic" => "iso-8859-5",
  "cyrillic" => "iso-8859-5",
  "iso-8859-5" => "iso-8859-5",
  "iso-ir-144" => "iso-8859-5",
  "iso8859-5" => "iso-8859-5",
  "iso88595" => "iso-8859-5",
  "iso_8859-5" => "iso-8859-5",
  "iso_8859-5:1988" => "iso-8859-5",
  # ISO-8859-6
  "arabic" => "iso-8859-6",
  "asmo-708" => "iso-8859-6",
  "csiso88596e" => "iso-8859-6",
  "csiso88596i" => "iso-8859-6",
  "csisolatinarabic" => "iso-8859-6",
  "ecma-114" => "iso-8859-6",
  "iso-8859-6" => "iso-8859-6",
  "iso-8859-6-e" => "iso-8859-6",
  "iso-8859-6-i" => "iso-8859-6",
  "iso-ir-127" => "iso-8859-6",
  "iso8859-6" => "iso-8859-6",
  "iso88596" => "iso-8859-6",
  "iso_8859-6" => "iso-8859-6",
  "iso_8859-6:1987" => "iso-8859-6",
  # ISO-8859-7
  "csisolatingreek" => "iso-8859-7",
  "ecma-118" => "iso-8859-7",
  "elot_928" => "iso-8859-7",
  "greek" => "iso-8859-7",
  "greek8" => "iso-8859-7",
  "iso-8859-7" => "iso-8859-7",
  "iso-ir-126" => "iso-8859-7",
  "iso8859-7" => "iso-8859-7",
  "iso88597" => "iso-8859-7",
  "iso_8859-7" => "iso-8859-7",
  "iso_8859-7:1987" => "iso-8859-7",
  "sun_eu_greek" => "iso-8859-7",
  # ISO-8859-8 / ISO-8859-8-I
  "csiso88598e" => "iso-8859-8",
  "csisolatinhebrew" => "iso-8859-8",
  "hebrew" => "iso-8859-8",
  "iso-8859-8" => "iso-8859-8",
  "iso-8859-8-e" => "iso-8859-8",
  "iso-ir-138" => "iso-8859-8",
  "iso8859-8" => "iso-8859-8",
  "iso88598" => "iso-8859-8",
  "iso_8859-8" => "iso-8859-8",
  "iso_8859-8:1988" => "iso-8859-8",
  "visual" => "iso-8859-8",
  "csiso88598i" => "iso-8859-8-i",
  "iso-8859-8-i" => "iso-8859-8-i",
  "logical" => "iso-8859-8-i",
  # ISO-8859-10 / 13 / 14 / 15 / 16
  "csisolatin6" => "iso-8859-10",
  "iso-8859-10" => "iso-8859-10",
  "iso-ir-157" => "iso-8859-10",
  "iso8859-10" => "iso-8859-10",
  "iso885910" => "iso-8859-10",
  "l6" => "iso-8859-10",
  "latin6" => "iso-8859-10",
  "iso-8859-13" => "iso-8859-13",
  "iso8859-13" => "iso-8859-13",
  "iso885913" => "iso-8859-13",
  "iso-8859-14" => "iso-8859-14",
  "iso8859-14" => "iso-8859-14",
  "iso885914" => "iso-8859-14",
  "csisolatin9" => "iso-8859-15",
  "iso-8859-15" => "iso-8859-15",
  "iso8859-15" => "iso-8859-15",
  "iso885915" => "iso-8859-15",
  "iso_8859-15" => "iso-8859-15",
  "l9" => "iso-8859-15",
  "iso-8859-16" => "iso-8859-16",
  # KOI8-R / KOI8-U
  "cskoi8r" => "koi8-r",
  "koi" => "koi8-r",
  "koi8" => "koi8-r",
  "koi8-r" => "koi8-r",
  "koi8_r" => "koi8-r",
  "koi8-ru" => "koi8-u",
  "koi8-u" => "koi8-u",
  # macintosh
  "csmacintosh" => "macintosh",
  "mac" => "macintosh",
  "macintosh" => "macintosh",
  "macroman" => "macintosh",
  "x-mac-roman" => "macintosh",
  # windows-874 / 1250..1258
  "dos-874" => "windows-874",
  "iso-8859-11" => "windows-874",
  "iso8859-11" => "windows-874",
  "iso885911" => "windows-874",
  "tis-620" => "windows-874",
  "windows-874" => "windows-874",
  "cp1250" => "windows-1250",
  "windows-1250" => "windows-1250",
  "x-cp1250" => "windows-1250",
  "cp1251" => "windows-1251",
  "windows-1251" => "windows-1251",
  "x-cp1251" => "windows-1251",
  "ansi_x3.4-1968" => "windows-1252",
  "ascii" => "windows-1252",
  "cp1252" => "windows-1252",
  "cp819" => "windows-1252",
  "csisolatin1" => "windows-1252",
  "ibm819" => "windows-1252",
  "iso-8859-1" => "windows-1252",
  "iso-ir-100" => "windows-1252",
  "iso8859-1" => "windows-1252",
  "iso88591" => "windows-1252",
  "iso_8859-1" => "windows-1252",
  "iso_8859-1:1987" => "windows-1252",
  "l1" => "windows-1252",
  "latin1" => "windows-1252",
  "us-ascii" => "windows-1252",
  "windows-1252" => "windows-1252",
  "x-cp1252" => "windows-1252",
  "cp1253" => "windows-1253",
  "windows-1253" => "windows-1253",
  "x-cp1253" => "windows-1253",
  "cp1254" => "windows-1254",
  "csisolatin5" => "windows-1254",
  "iso-8859-9" => "windows-1254",
  "iso-ir-148" => "windows-1254",
  "iso8859-9" => "windows-1254",
  "iso88599" => "windows-1254",
  "iso_8859-9" => "windows-1254",
  "iso_8859-9:1989" => "windows-1254",
  "l5" => "windows-1254",
  "latin5" => "windows-1254",
  "windows-1254" => "windows-1254",
  "x-cp1254" => "windows-1254",
  "cp1255" => "windows-1255",
  "windows-1255" => "windows-1255",
  "x-cp1255" => "windows-1255",
  "cp1256" => "windows-1256",
  "windows-1256" => "windows-1256",
  "x-cp1256" => "windows-1256",
  "cp1257" => "windows-1257",
  "windows-1257" => "windows-1257",
  "x-cp1257" => "windows-1257",
  "cp1258" => "windows-1258",
  "windows-1258" => "windows-1258",
  "x-cp1258" => "windows-1258",
  "x-mac-cyrillic" => "x-mac-cyrillic",
  "x-mac-ukrainian" => "x-mac-cyrillic",
  "maccyrillic" => "x-mac-cyrillic",
  # CJK
  "chinese" => "gbk",
  "csgb2312" => "gbk",
  "csiso58gb231280" => "gbk",
  "gb2312" => "gbk",
  "gb_2312" => "gbk",
  "gb_2312-80" => "gbk",
  "gbk" => "gbk",
  "iso-ir-58" => "gbk",
  "x-gbk" => "gbk",
  "gb18030" => "gb18030",
  "big5" => "big5",
  "big5-hkscs" => "big5",
  "cn-big5" => "big5",
  "csbig5" => "big5",
  "x-x-big5" => "big5",
  "cseucpkdfmtjapanese" => "euc-jp",
  "euc-jp" => "euc-jp",
  "x-euc-jp" => "euc-jp",
  "csiso2022jp" => "iso-2022-jp",
  "iso-2022-jp" => "iso-2022-jp",
  "csshiftjis" => "shift_jis",
  "ms932" => "shift_jis",
  "ms_kanji" => "shift_jis",
  "shift-jis" => "shift_jis",
  "shift_jis" => "shift_jis",
  "sjis" => "shift_jis",
  "windows-31j" => "shift_jis",
  "x-sjis" => "shift_jis",
  "cseuckr" => "euc-kr",
  "csksc56011987" => "euc-kr",
  "euc-kr" => "euc-kr",
  "iso-ir-149" => "euc-kr",
  "korean" => "euc-kr",
  "ks_c_5601-1987" => "euc-kr",
  "ks_c_5601-1989" => "euc-kr",
  "ksc5601" => "euc-kr",
  "ksc_5601" => "euc-kr",
  "windows-949" => "euc-kr",
  # UTF-16
  "utf-16be" => "utf-16be",
  "utf-16" => "utf-16le",
  "utf-16le" => "utf-16le",
  "unicodefffe" => "utf-16be",
  "unicodefeff" => "utf-16le",
}.freeze

def normalize_whatwg_label(name)
  return nil if name.nil?
  key = name.to_s.strip.downcase
  WHATWG_ENCODING_LABELS[key] || key
end

def default_suite_dir
  env_dir = ENV["HTML5LIB_TESTS_DIR"]
  return File.expand_path(env_dir) if env_dir && !env_dir.empty?

  candidates = [
    File.join(ROOT, "test", "html5lib-tests"),
    File.expand_path("../nokogiri-upstream/test/html5lib-tests", ROOT),
    File.expand_path("../src/nokogiri-upstream/test/html5lib-tests", ROOT),
    File.expand_path("src/nokogiri-upstream/test/html5lib-tests", File.dirname(ROOT)),
    File.expand_path("../html5lib-tests", ROOT),
    File.expand_path("src/html5lib-tests", File.dirname(ROOT)),
  ]
  candidates.find { |p| Dir.exist?(p) } || candidates.first
end

# Convert a possibly invalid UTF-8 string (e.g., WTF-8 unpaired surrogates or raw binary)
# into a strictly valid UTF-8 display string safe for JSON serialization.
def json_safe(obj)
  case obj
  when String
    if obj.encoding == Encoding::UTF_8 && obj.valid_encoding?
      obj
    else
      # Convert WTF-8 3-byte surrogates ED A0..BF 80..BF into \uXXXX escapes; other invalid bytes to \xHH
      out = +""
      bytes = obj.bytes
      i = 0
      len = bytes.length
      while i < len
        b0 = bytes[i]
        if b0 < 0x80
          out << b0.chr(Encoding::UTF_8)
          i += 1
        elsif b0 == 0xED && i + 2 < len && (bytes[i + 1] & 0xE0) == 0xA0 && (bytes[i + 2] & 0xC0) == 0x80
          cp = ((b0 & 0x0F) << 12) | ((bytes[i + 1] & 0x3F) << 6) | (bytes[i + 2] & 0x3F)
          out << format("\\u%04X", cp)
          i += 3
        else
          # Try to consume a valid UTF-8 sequence starting at i
          seq_len = if (b0 & 0xE0) == 0xC0 then 2
                    elsif (b0 & 0xF0) == 0xE0 then 3
                    elsif (b0 & 0xF8) == 0xF0 then 4
                    else 1
                    end
          slice = obj.byteslice(i, seq_len).force_encoding(Encoding::UTF_8)
          if seq_len > 1 && slice.bytesize == seq_len && slice.valid_encoding?
            out << slice
            i += seq_len
          else
            out << format("\\x%02X", b0)
            i += 1
          end
        end
      end
      out
    end
  when Array
    obj.map { |v| json_safe(v) }
  when Hash
    h = {}
    obj.each { |k, v| h[json_safe(k.to_s)] = json_safe(v) }
    h
  else
    obj
  end
end

# Unescape \uXXXX sequences (used when html5lib doubleEscaped: true).
# Unpaired UTF-16 surrogates (0xD800..0xDFFF) are encoded as 3-byte WTF-8
# tagged UTF-8 so byte-oriented Ruby code can process them without RangeError.
def unescape_double_escaped(obj)
  case obj
  when String
    out = +""
    out.force_encoding(Encoding::BINARY)
    i = 0
    len = obj.bytesize
    while i < len
      if obj.getbyte(i) == 92 && i + 5 < len && obj.getbyte(i + 1) == 117 # \u
        hex = obj.byteslice(i + 2, 4)
        if /\A[0-9a-fA-F]{4}\z/.match?(hex)
          cp = hex.to_i(16)
          if cp >= 0xD800 && cp <= 0xDFFF
            out << [0xE0 | (cp >> 12), 0x80 | ((cp >> 6) & 0x3F), 0x80 | (cp & 0x3F)].pack("C*")
          else
            out << [cp].pack("U").b
          end
          i += 6
          next
        end
      end
      out << obj.byteslice(i, 1)
      i += 1
    end
    out.force_encoding(Encoding::UTF_8)
  when Array
    obj.map { |v| unescape_double_escaped(v) }
  when Hash
    h = {}
    obj.each { |k, v| h[unescape_double_escaped(k)] = unescape_double_escaped(v) }
    h
  else
    obj
  end
end

def parse_tree_construction_file(path)
  raw = File.binread(path).force_encoding(Encoding::UTF_8)
  chunks = raw.split("\n\n#data\n", -1)
  chunks[0] = chunks[0].sub(/\A#data\n/, "")
  chunks[-1] = chunks[-1].sub(/\n\z/, "")

  tests = []
  chunks.each_with_index do |chunk, idx|
    next if chunk.empty?

    err_match = /(?:^#errors\n|\n#errors\n)/.match(chunk)
    raise "Missing #errors in #{path} case ##{idx}" unless err_match

    data = chunk[0...err_match.begin(0)]
    rest = chunk[err_match.end(0)..-1]

    # Parse sections in order: #errors, optional #new-errors, optional #document-fragment,
    # optional #script-on/#script-off, #document
    lines = rest.split("\n", -1)
    pos = 0
    errors = []
    while pos < lines.length && !%w[#new-errors #document-fragment #script-on #script-off #document].include?(lines[pos])
      errors << lines[pos]
      pos += 1
    end

    new_errors = []
    if lines[pos] == "#new-errors"
      pos += 1
      while pos < lines.length && !%w[#document-fragment #script-on #script-off #document].include?(lines[pos])
        new_errors << lines[pos]
        pos += 1
      end
    end

    context = nil
    if lines[pos] == "#document-fragment"
      context = lines[pos + 1].split(" ", 2)
      pos += 2
    end

    script_mode = :both
    if lines[pos] == "#script-on"
      script_mode = :on
      pos += 1
    elsif lines[pos] == "#script-off"
      script_mode = :off
      pos += 1
    end

    raise "Expected #document in #{path} case ##{idx}, got #{lines[pos].inspect}" unless lines[pos] == "#document"

    expected_doc = lines[(pos + 1)..-1].join("\n")
    tests << {
      index: idx,
      data: data,
      errors: errors,
      new_errors: new_errors,
      context: context,
      script_mode: script_mode,
      expected_document: expected_doc,
    }
  end
  tests
end

def parse_encoding_dat_file(path)
  raw = File.binread(path)
  parts = raw.split(/\n#data\n|\A#data\n/)
  parts.shift if parts.first == ""
  tests = []
  parts.each_with_index do |part, idx|
    m = /\A(.*)\n#encoding\n([^\r\n]+)/m.match(part)
    raise "Bad encoding test format in #{path} case ##{idx}" unless m
    tests << {
      index: idx,
      data_bin: m[1].b,
      expected_raw: m[2].strip,
      expected_whatwg: normalize_whatwg_label(m[2].strip),
    }
  end
  tests
end

# ============================================================================
# WORKER EXECUTION (runs inside pure-Ruby or native Nokogiri subprocess)
# ============================================================================

module Worker
  def self.load_nokogiri!(mode)
    if mode == "pure"
      $LOAD_PATH.unshift(PURE_LIB) unless $LOAD_PATH.include?(PURE_LIB)
      if defined?(Gem)
        version_file = File.join(PURE_LIB, "nokogiri", "version", "constant.rb")
        version_file = File.join(PURE_LIB, "nokogiri", "version.rb") unless File.exist?(version_file)
        pure_version = if File.exist?(version_file)
          File.read(version_file)[/VERSION\s*=\s*"([^"]+)"/, 1] || "1.20.0.dev"
        else
          "1.20.0.dev"
        end
        gemspec_path = File.join(ROOT, "nokogiri.gemspec")
        gemspec_path = File.join(ROOT, "nokogiri-pure.gemspec") unless File.exist?(gemspec_path)
        spec = Gem::Specification.new do |s|
          s.name = "nokogiri"
          s.version = pure_version
          s.summary = "nokogiri-pure"
          s.authors = ["nokogiri-pure"]
          s.require_paths = ["lib"]
        end
        spec.loaded_from = gemspec_path
        spec.instance_variable_set(:@full_gem_path, ROOT)
        Gem.loaded_specs["nokogiri"] = spec
      end
    end

    require "nokogiri"
    is_pure = Nokogiri.respond_to?(:pure_ruby?) && Nokogiri.pure_ruby?
    if mode == "pure" && !is_pure
      raise "Expected pure-Ruby Nokogiri, but loaded native Nokogiri #{Nokogiri::VERSION}"
    elsif mode == "native" && is_pure
      raise "Expected native Nokogiri, but loaded pure-Ruby Nokogiri"
    end
  end

  # ---- 1. Tokenizer Suite (Pure-Ruby only) ----

  class TokenizerCollector
    attr_reader :tokens, :errors

    def initialize
      @tokens = []
      @errors = []
    end

    def stopped?
      false
    end

    def in_foreign_content?
      false
    end

    def on_doctype(name, public_id, system_id, force_quirks, _line, _col)
      @tokens << ["DOCTYPE", name, public_id, system_id, !force_quirks]
    end

    def on_start_tag(_tag_id, tag_name, self_closing, attrs, attr_len, _line, _col)
      attr_hash = {}
      i = 0
      while i < attr_len
        k = attrs[i * 2]
        v = attrs[i * 2 + 1]
        attr_hash[k] = v unless attr_hash.key?(k)
        i += 1
      end
      if self_closing
        @tokens << ["StartTag", tag_name, attr_hash, true]
      else
        @tokens << ["StartTag", tag_name, attr_hash]
      end
    end

    def on_end_tag(_tag_id, tag_name, _line, _col)
      @tokens << ["EndTag", tag_name]
    end

    def on_comment(data, _line, _col)
      @tokens << ["Comment", data.dup]
    end

    def on_characters(string, _all_ws, _line, _col)
      return if string.nil? || string.empty?
      append_char_token(string)
    end

    def on_null_char(_line, _col)
      append_char_token("\u0000")
    end

    def on_cdata(data, _line, _col)
      return if data.nil? || data.empty?
      append_char_token(data)
    end

    def on_eof(_line, _col)
      nil
    end

    def record_error(code, _message, line, col)
      @errors << { "code" => code, "line" => line, "col" => col }
    end

    private

    def append_char_token(str)
      if !@tokens.empty? && @tokens[-1][0] == "Character"
        @tokens[-1][1] = @tokens[-1][1] + str
      else
        @tokens << ["Character", +str]
      end
    end
  end

  def self.run_tokenizer_suite(suite_dir, file_filter: nil)
    tok_dir = File.join(suite_dir, "tokenizer")
    return { "available" => false, "reason" => "Directory not found: #{tok_dir}" } unless Dir.exist?(tok_dir)

    th = Nokogiri::Pure::Html5::TokenizerHelpers
    state_map = {
      "Data state" => th::STATE_DATA,
      "RCDATA state" => th::STATE_RCDATA,
      "RAWTEXT state" => th::STATE_RAWTEXT,
      "Script data state" => th::STATE_SCRIPT_DATA,
      "PLAINTEXT state" => th::STATE_PLAINTEXT,
      "CDATA section state" => th::STATE_CDATA_SECTION,
    }

    files = Dir.glob(File.join(tok_dir, "*.test")).sort
    files = files.select { |f| File.basename(f).include?(file_filter) } if file_filter

    file_results = []
    all_token_failures = []
    all_error_failures = []

    files.each do |path|
      basename = File.basename(path)
      raw = JSON.parse(File.read(path, encoding: "UTF-8"))
      is_xml_violation = raw.key?("xmlViolationTests")
      tests = raw["tests"] || raw["xmlViolationTests"] || []

      total_runs = 0
      token_pass = 0
      token_fail = 0
      crashes = 0
      err_exact_pass = 0
      err_codes_pass = 0
      err_count_pass = 0
      err_fail = 0

      tests.each_with_index do |t, tidx|
        double_esc = t["doubleEscaped"] == true
        input = double_esc ? unescape_double_escaped(t["input"]) : t["input"]
        expected_tokens = double_esc ? unescape_double_escaped(t["output"]) : t["output"]
        expected_errors = t["errors"] || []
        states = t["initialStates"] || ["Data state"]
        last_start_tag = t["lastStartTag"]

        states.each do |state_name|
          total_runs += 1
          state_id = state_map[state_name]
          unless state_id
            crashes += 1
            token_fail += 1
            all_token_failures << {
              "file" => basename,
              "xml_violation" => is_xml_violation,
              "index" => tidx,
              "state" => state_name,
              "description" => t["description"],
              "input" => json_safe(input),
              "error" => "Unknown initialState: #{state_name}",
            }
            next
          end

          collector = TokenizerCollector.new
          begin
            tok = Nokogiri::Pure::Html5::Tokenizer.new(input, collector, -1, true)
            tok.state = state_id
            tok.instance_variable_set(:@last_start_tag_name, last_start_tag) if last_start_tag
            tok.run

            actual_tokens = collector.tokens
            actual_errors = collector.errors

            if actual_tokens == expected_tokens
              token_pass += 1
            else
              token_fail += 1
              all_token_failures << {
                "file" => basename,
                "xml_violation" => is_xml_violation,
                "index" => tidx,
                "state" => state_name,
                "last_start_tag" => last_start_tag,
                "double_escaped" => double_esc,
                "description" => t["description"],
                "input" => json_safe(input),
                "expected" => json_safe(expected_tokens),
                "actual" => json_safe(actual_tokens),
              }
            end

            exp_codes = expected_errors.map { |e| e["code"] }
            act_codes = actual_errors.map { |e| e["code"] }
            exact_ok = (actual_errors == expected_errors)
            codes_ok = (act_codes == exp_codes)
            count_ok = (actual_errors.length == expected_errors.length)

            err_exact_pass += 1 if exact_ok
            err_codes_pass += 1 if codes_ok
            err_count_pass += 1 if count_ok
            unless exact_ok
              err_fail += 1
              all_error_failures << {
                "file" => basename,
                "xml_violation" => is_xml_violation,
                "index" => tidx,
                "state" => state_name,
                "description" => t["description"],
                "input" => json_safe(input),
                "codes_match" => codes_ok,
                "count_match" => count_ok,
                "expected_errors" => expected_errors,
                "actual_errors" => actual_errors,
              }
            end
          rescue Exception => e # rubocop:disable Lint/RescueException
            crashes += 1
            token_fail += 1
            err_fail += 1
            all_token_failures << {
              "file" => basename,
              "xml_violation" => is_xml_violation,
              "index" => tidx,
              "state" => state_name,
              "last_start_tag" => last_start_tag,
              "description" => t["description"],
              "input" => json_safe(input),
              "crash" => "#{e.class}: #{e.message}",
              "backtrace" => (e.backtrace || []).first(3),
            }
          end
        end
      end

      file_results << {
        "file" => basename,
        "xml_violation" => is_xml_violation,
        "test_objects" => tests.length,
        "total" => total_runs,
        "token_pass" => token_pass,
        "token_fail" => token_fail,
        "crashes" => crashes,
        "error_exact_pass" => err_exact_pass,
        "error_codes_pass" => err_codes_pass,
        "error_count_pass" => err_count_pass,
        "error_fail" => err_fail,
      }
    end

    {
      "available" => true,
      "files" => file_results,
      "token_failures" => all_token_failures,
      "error_failures" => all_error_failures,
    }
  end

  # ---- 2. Tree-Construction Suite (Pure-Ruby & Native) ----

  def self.dump_html5lib_tree(root)
    lines = []
    root.children.each { |child| dump_node(child, 0, lines) }
    lines.join("\n")
  end

  def self.dump_node(node, depth, lines)
    indent = "  " * depth
    case node.type
    when Nokogiri::XML::Node::DTD_NODE
      pub = node.external_id
      sys = node.system_id
      if (pub && !pub.empty?) || (sys && !sys.empty?)
        lines << "| #{indent}<!DOCTYPE #{node.name} \"#{pub || ""}\" \"#{sys || ""}\">"
      else
        lines << "| #{indent}<!DOCTYPE #{node.name}>"
      end
    when Nokogiri::XML::Node::ELEMENT_NODE
      ns_prefix = case node.namespace&.prefix
                  when "svg" then "svg "
                  when "math" then "math "
                  else ""
                  end
      lines << "| #{indent}<#{ns_prefix}#{node.name}>"
      child_indent = "  " * (depth + 1)

      attrs = node.attribute_nodes.map do |a|
        ap = a.namespace&.prefix
        aname = (ap && !ap.empty?) ? "#{ap} #{a.name}" : a.name
        [aname, a.value.to_s]
      end
      attrs.sort_by! { |k, _| k.encode(Encoding::UTF_16BE) }
      attrs.each do |k, v|
        lines << "| #{child_indent}#{k}=\"#{v}\""
      end

      if ns_prefix.empty? && node.name == "template"
        lines << "| #{child_indent}content"
        node.children.each { |c| dump_node(c, depth + 2, lines) }
      else
        node.children.each { |c| dump_node(c, depth + 1, lines) }
      end
    when Nokogiri::XML::Node::TEXT_NODE, Nokogiri::XML::Node::CDATA_SECTION_NODE
      lines << "| #{indent}\"#{node.content}\""
    when Nokogiri::XML::Node::COMMENT_NODE
      lines << "| #{indent}<!-- #{node.content} -->"
    when Nokogiri::XML::Node::PI_NODE
      lines << "| #{indent}<?#{node.name} #{node.content}>"
    else
      lines << "| #{indent}<UNKNOWN_NODE_TYPE:#{node.type}>"
    end
  end

  NEW_ERROR_REGEX = /\A\((?<line>\d+):(?<column>\d+)(?:-\d+:\d+)?\) (?<code>.*)\z/.freeze

  def self.check_new_errors(doc_errors, expected_new_errors)
    return true if expected_new_errors.empty?

    actual = doc_errors.map { |e| { line: e.line, column: e.column, code: e.str1 } }
    actual.reject! { |e| e[:code] == "generic-parser" }
    expected_new_errors.each do |err|
      m = NEW_ERROR_REGEX.match(err)
      return false unless m
      line = m[:line].to_i
      col = m[:column].to_i
      code = m[:code]
      idx = actual.index { |e| e[:line] == line && e[:code] == code && e[:column] <= col }
      return false unless idx == 0
      actual.delete_at(idx)
    end
    true
  end

  def self.parse_tree_case(tc, script_on:, with_node: false)
    options = {
      max_errors: -1,
      max_tree_depth: -1,
      max_attributes: -1,
      parse_noscript_content_as_text: script_on,
    }
    if tc[:context]
      if with_node
        if tc[:context].length > 1
          base = Nokogiri::HTML5::Document.parse("<!DOCTYPE html><math></math><svg></svg>", **options)
          foreign_el = base.at_css(tc[:context].first)
          ctx_node = foreign_el.add_child("<#{tc[:context].last}></#{tc[:context].last}>").first
          Nokogiri::HTML5::DocumentFragment.new(base, tc[:data], ctx_node, **options)
        else
          base = Nokogiri::HTML5::Document.new
          ctx_node = base.create_element(tc[:context].first)
          Nokogiri::HTML5::DocumentFragment.new(base, tc[:data], ctx_node, **options)
        end
      else
        base = Nokogiri::HTML5::Document.new
        ctx = tc[:context].join(":")
        Nokogiri::HTML5::DocumentFragment.new(base, tc[:data], ctx, **options)
      end
    else
      Nokogiri::HTML5.parse(tc[:data], **options)
    end
  end

  def self.run_tree_suite(suite_dir, file_filter: nil)
    tc_dir = File.join(suite_dir, "tree-construction")
    return { "available" => false, "reason" => "Directory not found: #{tc_dir}" } unless Dir.exist?(tc_dir)

    files = Dir.glob(File.join(tc_dir, "**", "*.dat")).sort
    files = files.select { |f| f.sub("#{tc_dir}/", "").include?(file_filter) } if file_filter

    file_results = []
    cases_out = {} # key "rel#idx#script_on|off" => result hash

    files.each do |path|
      rel = path.sub("#{tc_dir}/", "")
      is_scripted = rel.start_with?("scripted/")
      tests = parse_tree_construction_file(path)

      total_runs = 0
      tree_pass = 0
      tree_fail = 0
      crashes = 0
      err_count_pass = 0
      new_err_pass = 0
      new_err_total = 0
      frag_node_runs = 0
      frag_node_pass = 0
      frag_node_diff = 0

      tests.each do |tc|
        modes = case tc[:script_mode]
                when :off then [false]
                when :on then [true]
                else [false, true]
                end

        modes.each do |script_on|
          total_runs += 1
          case_key = "#{rel}##{tc[:index]}##{script_on ? "script_on" : "script_off"}"
          begin
            doc = parse_tree_case(tc, script_on: script_on, with_node: false)
            actual_tree = dump_html5lib_tree(doc)
            ok = (actual_tree == tc[:expected_document])
            if ok
              tree_pass += 1
            else
              tree_fail += 1
            end

            ec_ok = (doc.errors.length == tc[:errors].length)
            err_count_pass += 1 if ec_ok

            ne_ok = nil
            unless tc[:new_errors].empty?
              new_err_total += 1
              ne_ok = check_new_errors(doc.errors, tc[:new_errors])
              new_err_pass += 1 if ne_ok
            end

            # For fragment tests, also verify element-node context mode matches string context mode
            node_ctx_ok = nil
            node_ctx_tree = nil
            if tc[:context]
              frag_node_runs += 1
              doc_n = parse_tree_case(tc, script_on: script_on, with_node: true)
              node_ctx_tree = dump_html5lib_tree(doc_n)
              node_ctx_ok = (node_ctx_tree == tc[:expected_document])
              frag_node_pass += 1 if node_ctx_ok
              frag_node_diff += 1 if node_ctx_tree != actual_tree
            end

            cases_out[case_key] = {
              "file" => rel,
              "scripted" => is_scripted,
              "index" => tc[:index],
              "script_on" => script_on,
              "context" => tc[:context]&.join(" "),
              "tree_ok" => ok,
              "err_count_ok" => ec_ok,
              "exp_err_count" => tc[:errors].length,
              "act_err_count" => doc.errors.length,
              "new_err_ok" => ne_ok,
              "node_ctx_ok" => node_ctx_ok,
              "node_ctx_diff" => (node_ctx_tree && node_ctx_tree != actual_tree),
              "actual_tree" => ok ? nil : json_safe(actual_tree),
              "expected_tree" => ok ? nil : json_safe(tc[:expected_document]),
              "data" => ok && ec_ok && ne_ok != false && node_ctx_ok != false ? nil : json_safe(tc[:data]),
              "act_errors" => ec_ok && ne_ok != false ? nil : doc.errors.first(10).map { |e| "#{e.line}:#{e.column} #{e.str1}" },
              "exp_new_errors" => ne_ok == false ? tc[:new_errors] : nil,
            }
          rescue Exception => e # rubocop:disable Lint/RescueException
            crashes += 1
            tree_fail += 1
            cases_out[case_key] = {
              "file" => rel,
              "scripted" => is_scripted,
              "index" => tc[:index],
              "script_on" => script_on,
              "context" => tc[:context]&.join(" "),
              "tree_ok" => false,
              "crash" => "#{e.class}: #{e.message}",
              "backtrace" => (e.backtrace || []).first(3),
              "data" => json_safe(tc[:data]),
              "expected_tree" => json_safe(tc[:expected_document]),
            }
          end
        end
      end

      file_results << {
        "file" => rel,
        "scripted" => is_scripted,
        "test_cases" => tests.length,
        "total_runs" => total_runs,
        "tree_pass" => tree_pass,
        "tree_fail" => tree_fail,
        "crashes" => crashes,
        "err_count_pass" => err_count_pass,
        "new_err_pass" => new_err_pass,
        "new_err_total" => new_err_total,
        "frag_node_runs" => frag_node_runs,
        "frag_node_pass" => frag_node_pass,
        "frag_node_diff" => frag_node_diff,
      }
    end

    {
      "available" => true,
      "files" => file_results,
      "cases" => cases_out,
    }
  end

  # ---- 3. Encoding Suite (Pure-Ruby & Native) ----

  class ProbeString < String
    def initialize(str, log)
      super(str)
      @log = log
    end

    def dup
      ProbeString.new(String.instance_method(:dup).bind_call(self), @log)
    end

    def force_encoding(enc)
      @log << enc.to_s
      super
    end
  end

  class ProbeIO
    def initialize(bytes, log)
      @bytes = bytes
      @log = log
    end

    def read(*_)
      ProbeString.new(@bytes.b, @log)
    end
  end

  def self.run_encoding_suite(suite_dir, file_filter: nil)
    enc_dir = File.join(suite_dir, "encoding")
    return { "available" => false, "reason" => "Directory not found: #{enc_dir}" } unless Dir.exist?(enc_dir)

    dat_files = Dir.glob(File.join(enc_dir, "**", "*.dat")).sort
    chardet_files = Dir.glob(File.join(enc_dir, "chardet", "*.txt")).sort
    all_files = dat_files + chardet_files
    all_files = all_files.select { |f| f.sub("#{enc_dir}/", "").include?(file_filter) } if file_filter

    file_results = []
    cases_out = {}

    all_files.each do |path|
      rel = path.sub("#{enc_dir}/", "")
      is_scripted = rel.start_with?("scripted/")
      is_chardet = rel.start_with?("chardet/")

      if is_chardet
        raw_bytes = File.binread(path)
        expected = rel.include?("big5") ? "big5" : "unknown"
        log = []
        parse_err = nil
        begin
          Nokogiri::HTML5.parse(ProbeIO.new(raw_bytes, log))
        rescue Exception => e # rubocop:disable Lint/RescueException
          parse_err = "#{e.class}: #{e.message}"
        end
        detected_raw = log.last
        detected_whatwg = normalize_whatwg_label(detected_raw)
        strict_ok = parse_err.nil? && detected_raw && detected_raw.downcase == expected
        label_ok = (detected_whatwg == expected)

        er_raw = begin
          Nokogiri::HTML4::EncodingReader.detect_encoding(raw_bytes)
        rescue Exception => e # rubocop:disable Lint/RescueException
          "ERROR:#{e.class}"
        end
        er_whatwg = er_raw ? normalize_whatwg_label(er_raw) : "windows-1252"

        cases_out["#{rel}#0"] = {
          "file" => rel,
          "scripted" => false,
          "chardet" => true,
          "index" => 0,
          "expected" => expected,
          "html5_detected_raw" => detected_raw,
          "html5_detected_whatwg" => detected_whatwg,
          "html5_strict_ok" => strict_ok,
          "html5_label_ok" => label_ok,
          "html5_parse_error" => parse_err,
          "er_detected_raw" => er_raw,
          "er_detected_whatwg" => er_whatwg,
          "er_ok" => (er_whatwg == expected),
          "data_preview" => "(binary #{raw_bytes.bytesize} bytes, Big5 text)",
        }

        file_results << {
          "file" => rel,
          "scripted" => false,
          "chardet" => true,
          "total" => 1,
          "html5_strict_pass" => strict_ok ? 1 : 0,
          "html5_label_pass" => label_ok ? 1 : 0,
          "html5_parse_crashes" => parse_err ? 1 : 0,
          "er_pass" => (er_whatwg == expected) ? 1 : 0,
        }
        next
      end

      tests = parse_encoding_dat_file(path)
      strict_pass = 0
      label_pass = 0
      parse_crashes = 0
      er_pass = 0

      tests.each do |tc|
        log = []
        parse_err = nil
        begin
          Nokogiri::HTML5.parse(ProbeIO.new(tc[:data_bin], log))
        rescue Exception => e # rubocop:disable Lint/RescueException
          parse_err = "#{e.class}: #{e.message}"
        end

        # If force_encoding raised ArgumentError on the first attempt (e.g. bogus charset),
        # reencode rescues and calls force_encoding(Encoding::ISO_8859_1), so log.last is the effective encoding!
        effective_raw = log.last
        effective_ruby_name = begin
          effective_raw ? Encoding.find(effective_raw).name : nil
        rescue ArgumentError
          effective_raw
        end
        effective_whatwg = normalize_whatwg_label(effective_ruby_name || effective_raw)

        # Strict: Ruby encoding actually matches WHATWG canonical encoding (e.g. Windows-1252, NOT ISO-8859-1) AND no crash
        strict_ok = parse_err.nil? && !effective_ruby_name.nil? && effective_ruby_name.downcase == tc[:expected_whatwg]
        # Label-equivalent: WHATWG label mapping matches expected (even if ISO-8859-1 vs Windows-1252, or invalid-byte transcode error)
        label_ok = (effective_whatwg == tc[:expected_whatwg])

        strict_pass += 1 if strict_ok
        label_pass += 1 if label_ok
        parse_crashes += 1 if parse_err

        # Also test Nokogiri::HTML4::EncodingReader.detect_encoding
        er_raw = begin
          Nokogiri::HTML4::EncodingReader.detect_encoding(tc[:data_bin])
        rescue Exception => e # rubocop:disable Lint/RescueException
          "ERROR:#{e.class}:#{e.message}"
        end
        er_effective = if er_raw.nil?
          # Check BOM just as standard HTML5 does, else default windows-1252
          b = tc[:data_bin].byteslice(0, 3)&.bytes || []
          if b[0..2] == [0xEF, 0xBB, 0xBF]
            "utf-8"
          elsif b[0..1] == [0xFE, 0xFF]
            "utf-16be"
          elsif b[0..1] == [0xFF, 0xFE]
            "utf-16le"
          else
            "windows-1252"
          end
        else
          # If EncodingReader returned a bogus encoding not in WHATWG, fallback to windows-1252
          WHATWG_ENCODING_LABELS[er_raw.to_s.strip.downcase] || "windows-1252"
        end
        er_ok = (er_effective == tc[:expected_whatwg])
        er_pass += 1 if er_ok

        preview = tc[:data_bin].bytesize > 180 ? "#{tc[:data_bin].byteslice(0, 120)}...(#{tc[:data_bin].bytesize}B)" : tc[:data_bin]
        cases_out["#{rel}##{tc[:index]}"] = {
          "file" => rel,
          "scripted" => is_scripted,
          "chardet" => false,
          "index" => tc[:index],
          "expected" => tc[:expected_whatwg],
          "html5_force_log" => log,
          "html5_detected_raw" => effective_ruby_name || effective_raw,
          "html5_detected_whatwg" => effective_whatwg,
          "html5_strict_ok" => strict_ok,
          "html5_label_ok" => label_ok,
          "html5_parse_error" => parse_err,
          "er_detected_raw" => er_raw,
          "er_detected_whatwg" => er_effective,
          "er_ok" => er_ok,
          "data_preview" => json_safe(preview),
        }
      end

      file_results << {
        "file" => rel,
        "scripted" => is_scripted,
        "chardet" => false,
        "total" => tests.length,
        "html5_strict_pass" => strict_pass,
        "html5_label_pass" => label_pass,
        "html5_parse_crashes" => parse_crashes,
        "er_pass" => er_pass,
      }
    end

    {
      "available" => true,
      "files" => file_results,
      "cases" => cases_out,
    }
  end

  # ---- 4. Serializer Suite (Pure-Ruby & Native) ----

  VOID_ELEMENTS = %w[
    area base basefont bgsound br col embed frame hr img input keygen link meta param source track wbr
  ].freeze

  PYTHON_ONLY_SERIALIZER_OPTS = %w[
    inject_meta_charset strip_whitespace quote_char quote_attr_values
    use_trailing_solidus minimize_boolean_attributes escape_lt_in_attrs escape_rcdata
  ].freeze

  def self.build_serializer_dom(tokens)
    # Determine whether the token stream can be represented cleanly as a Nokogiri HTML5 DOM
    # (note: html5lib serializer inputs are token streams, so orphan EndTags cannot form a DOM)
    has_doctype = tokens.any? { |t| t[0] == "Doctype" }
    doc = Nokogiri::HTML5::Document.new
    doc.internal_subset&.unlink

    container = if has_doctype
      doc
    else
      Nokogiri::HTML5::DocumentFragment.new(doc)
    end

    stack = [container]
    orphan_end_tags = 0
    unclosed_start_tags = 0

    tokens.each do |tok|
      kind = tok[0]
      case kind
      when "Doctype"
        name = tok[1].to_s
        pub = tok[2]
        sys = tok[3]
        pub = nil if pub == ""
        sys = nil if sys == ""
        doc.create_internal_subset(name, pub, sys)
      when "StartTag", "EmptyTag"
        if kind == "EmptyTag"
          ns = nil
          tag_name = tok[1]
          raw_attrs = tok[2]
        else
          ns = tok[1]
          tag_name = tok[2]
          raw_attrs = tok[3]
        end

        el = doc.create_element(tag_name)
        if ns == "http://www.w3.org/2000/svg"
          el.add_namespace_definition("svg", ns)
          el.namespace = el.namespace_definitions.find { |n| n.href == ns }
        elsif ns == "http://www.w3.org/1998/Math/MathML"
          el.add_namespace_definition("math", ns)
          el.namespace = el.namespace_definitions.find { |n| n.href == ns }
        end

        if raw_attrs.is_a?(Array)
          raw_attrs.each do |a|
            aname = a["name"]
            aval = a["value"].to_s
            ans = a["namespace"]
            if ans
              prefix = case ans
                       when "http://www.w3.org/1999/xlink" then "xlink"
                       when "http://www.w3.org/XML/1998/namespace" then "xml"
                       when "http://www.w3.org/2000/xmlns/" then "xmlns"
                       else nil
                       end
              if prefix
                el["#{prefix}:#{aname}"] = aval
              else
                el[aname] = aval
              end
            else
              el[aname] = aval
            end
          end
        elsif raw_attrs.is_a?(Hash)
          raw_attrs.each { |k, v| el[k.to_s] = v.to_s }
        end

        stack[-1].add_child(el)
        if kind == "StartTag" && !VOID_ELEMENTS.include?(tag_name)
          stack.push(el)
        end
      when "EndTag"
        tag_name = tok[2] || tok[1]
        if stack.length > 1 && stack[-1].name == tag_name
          stack.pop
        else
          orphan_end_tags += 1
        end
      when "Characters"
        stack[-1].add_child(doc.create_text_node(tok[1].to_s))
      when "Comment"
        stack[-1].add_child(doc.create_comment(tok[1].to_s))
      end
    end

    unclosed_start_tags = stack.length - 1
    {
      node: container,
      orphan_end_tags: orphan_end_tags,
      unclosed_start_tags: unclosed_start_tags,
    }
  end

  def self.run_serializer_suite(suite_dir, file_filter: nil)
    ser_dir = File.join(suite_dir, "serializer")
    return { "available" => false, "reason" => "Directory not found: #{ser_dir}" } unless Dir.exist?(ser_dir)

    files = Dir.glob(File.join(ser_dir, "*.test")).sort
    files = files.select { |f| File.basename(f).include?(file_filter) } if file_filter

    file_results = []
    cases_out = {}

    files.each do |path|
      basename = File.basename(path)
      raw = JSON.parse(File.read(path, encoding: "UTF-8"))
      tests = raw["tests"] || []

      total = tests.length
      dom_built = 0
      orphan_skipped = 0
      python_opt_count = 0
      optional_tag_count = 0
      applicable_count = 0
      exact_expected_match = 0
      open_tag_expected_match = 0
      xhtml_match = 0
      xhtml_total = 0
      crashes = 0

      tests.each_with_index do |t, idx|
        opts = t["options"] || {}
        has_python_opt = (opts.keys & PYTHON_ONLY_SERIALIZER_OPTS).any?
        is_optional_tags = (basename == "optionaltags.test")
        expected_list = t["expected"] || []
        xhtml_list = t["xhtml"]

        category = if has_python_opt
          python_opt_count += 1
          "python_option"
        elsif is_optional_tags
          optional_tag_count += 1
          "optional_tag_omission"
        else
          applicable_count += 1
          "applicable_core"
        end

        case_key = "#{basename}##{idx}"
        begin
          built = build_serializer_dom(t["input"])
          if built[:orphan_end_tags] > 0
            orphan_skipped += 1
            cases_out[case_key] = {
              "file" => basename,
              "index" => idx,
              "category" => category,
              "description" => t["description"],
              "options" => opts,
              "dom_representable" => false,
              "reason" => "orphan EndTag token(s) in stream (#{built[:orphan_end_tags]})",
              "expected" => expected_list,
            }
            next
          end

          dom_built += 1
          ser_opts = {}
          ser_opts[:encoding] = opts["encoding"] if opts["encoding"]
          actual_html = ser_opts.empty? ? built[:node].to_html : built[:node].serialize(ser_opts)
          actual_html_utf8 = actual_html.encoding == Encoding::UTF_8 ? actual_html : actual_html.encode(Encoding::UTF_8)

          exact_ok = expected_list.include?(actual_html_utf8)
          exact_expected_match += 1 if exact_ok

          # For single unclosed StartTag tests (e.g. core.test attribute tests), Nokogiri emits
          # `<span title="..."></span>` while html5lib token serializer emits `<span title=...>`.
          # Strip the matching synthetic trailing `</tag>` purely for diagnostic comparison!
          stripped = actual_html_utf8
          if built[:unclosed_start_tags] == 1 && t["input"].length == 1 && t["input"][0][0] == "StartTag"
            tag = t["input"][0][2]
            stripped = actual_html_utf8.sub(/<\/#{Regexp.escape(tag)}>\z/, "")
          elsif built[:unclosed_start_tags] == 1 && t["input"].length == 2 && t["input"][0][0] == "StartTag" && t["input"][1][0] == "Characters"
            tag = t["input"][0][2]
            stripped = actual_html_utf8.sub(/<\/#{Regexp.escape(tag)}>\z/, "")
          end
          open_ok = exact_ok || expected_list.include?(stripped)
          open_tag_expected_match += 1 if open_ok

          xhtml_actual = nil
          xhtml_ok = nil
          if xhtml_list
            xhtml_total += 1
            xhtml_actual = built[:node].serialize(save_with: Nokogiri::XML::Node::SaveOptions::AS_XHTML)
            xhtml_ok = xhtml_list.include?(xhtml_actual)
            xhtml_match += 1 if xhtml_ok
          end

          cases_out[case_key] = {
            "file" => basename,
            "index" => idx,
            "category" => category,
            "description" => t["description"],
            "options" => opts,
            "dom_representable" => true,
            "unclosed_start_tags" => built[:unclosed_start_tags],
            "actual_html" => json_safe(actual_html_utf8),
            "stripped_html" => json_safe(stripped),
            "expected" => expected_list,
            "exact_expected_ok" => exact_ok,
            "open_tag_expected_ok" => open_ok,
            "xhtml_expected" => xhtml_list,
            "xhtml_actual" => xhtml_actual ? json_safe(xhtml_actual) : nil,
            "xhtml_ok" => xhtml_ok,
          }
        rescue Exception => e # rubocop:disable Lint/RescueException
          crashes += 1
          cases_out[case_key] = {
            "file" => basename,
            "index" => idx,
            "category" => category,
            "description" => t["description"],
            "options" => opts,
            "dom_representable" => false,
            "crash" => "#{e.class}: #{e.message}",
            "expected" => expected_list,
          }
        end
      end

      file_results << {
        "file" => basename,
        "total" => total,
        "dom_built" => dom_built,
        "orphan_skipped" => orphan_skipped,
        "applicable_core" => applicable_count,
        "python_option" => python_opt_count,
        "optional_tag_omission" => optional_tag_count,
        "exact_expected_match" => exact_expected_match,
        "open_tag_expected_match" => open_tag_expected_match,
        "xhtml_match" => xhtml_match,
        "xhtml_total" => xhtml_total,
        "crashes" => crashes,
      }
    end

    {
      "available" => true,
      "files" => file_results,
      "cases" => cases_out,
    }
  end

  def self.run!(mode:, suite_dir:, suites:, out_path:, file_filter:)
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    load_nokogiri!(mode)

    result = {
      "mode" => mode,
      "ruby_description" => RUBY_DESCRIPTION,
      "nokogiri_version" => Nokogiri::VERSION,
      "pure_ruby" => Nokogiri.respond_to?(:pure_ruby?) && Nokogiri.pure_ruby?,
      "libgumbo" => Nokogiri::VERSION_INFO.dig("other_libraries", "libgumbo"),
      "suites" => {},
    }

    if suites.include?("tokenizer") && mode == "pure"
      result["suites"]["tokenizer"] = run_tokenizer_suite(suite_dir, file_filter: file_filter)
    end
    if suites.include?("tree")
      result["suites"]["tree"] = run_tree_suite(suite_dir, file_filter: file_filter)
    end
    if suites.include?("encoding")
      result["suites"]["encoding"] = run_encoding_suite(suite_dir, file_filter: file_filter)
    end
    if suites.include?("serializer")
      result["suites"]["serializer"] = run_serializer_suite(suite_dir, file_filter: file_filter)
    end

    result["elapsed_sec"] = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0).round(3)
    File.write(out_path, JSON.generate(result))
  end
end

# ============================================================================
# ORCHESTRATOR & REPORT ANALYSIS
# ============================================================================

module Orchestrator
  def self.supports_zjit?(ruby_bin)
    _out, _err, st = Open3.capture3(ruby_bin, "--zjit", "-e", "exit 0")
    st.success?
  rescue StandardError
    false
  end

  def self.spawn_worker(ruby_bin:, jit_flags:, mode:, suite_dir:, suites:, file_filter:)
    tmp = Tempfile.new(["html5lib_#{mode}_", ".json"])
    tmp_path = tmp.path
    tmp.close

    cmd = [ruby_bin, *jit_flags]
    cmd << "-I#{PURE_LIB}" if mode == "pure"
    cmd << __FILE__
    cmd << "--worker=#{mode}"
    cmd << "--dir=#{suite_dir}"
    cmd << "--suite=#{suites.join(",")}"
    cmd << "--worker-out=#{tmp_path}"
    cmd << "--file=#{file_filter}" if file_filter

    stdout, stderr, status = Open3.capture3(*cmd)
    if !status.success? && mode == "native" && stderr =~ /lib(?:e)?xslt\.so/
      nix_lib = Dir.glob("/nix/store/*-libxslt-*/lib").select { |d| File.exist?(File.join(d, "libexslt.so.0")) }.sort.last
      if nix_lib
        cur_ld = ENV["LD_LIBRARY_PATH"].to_s
        merged = cur_ld.empty? ? nix_lib : "#{nix_lib}:#{cur_ld}"
        stdout, stderr, status = Open3.capture3({ "LD_LIBRARY_PATH" => merged }, *cmd)
      end
    end
    unless status.success?
      return {
        "available" => false,
        "error" => "Worker #{mode} exited #{status.exitstatus}",
        "stdout" => stdout.lines.last(15).join,
        "stderr" => stderr.lines.last(20).join,
      }
    end

    data = JSON.parse(File.read(tmp_path, encoding: "UTF-8"))
    data["available"] = true
    data
  rescue StandardError => e
    { "available" => false, "error" => "#{e.class}: #{e.message}" }
  ensure
    File.unlink(tmp_path) if tmp_path && File.exist?(tmp_path)
  end

  # ---- Failure clustering helpers ----

  def self.classify_tokenizer_token_failure(f)
    return "crash: #{f["crash"]}" if f["crash"]

    inp = f["input"].to_s
    exp = f["expected"] || []
    act = f["actual"] || []
    state = f["state"]
    desc = f["description"].to_s

    return "leading U+FEFF (BOM) stripped by tokenizer" if inp.start_with?("\uFEFF") && act.first&.first == "Character" && !act.first[1].start_with?("\uFEFF")
    return "ProcessingInstruction tokens (2026 html5lib-tests master)" if exp.any? { |t| t[0] == "ProcessingInstruction" }
    return "unpaired UTF-16 surrogates in input stream" if f["file"] == "unicodeCharsProblematic.test" && inp.include?("\\uD")
    return "CDATA section NUL/bracket/EOF handling" if state == "CDATA section state"
    return "DOCTYPE token name/public/system/force-quirks" if exp.any? { |t| t[0] == "DOCTYPE" } || act.any? { |t| t[0] == "DOCTYPE" }
    return "comment state (bogus/abrupt/nested/--!>/EOF)" if exp.any? { |t| t[0] == "Comment" } || act.any? { |t| t[0] == "Comment" }
    return "named/numeric character reference decoding" if f["file"] == "entities.test" || f["file"] == "namedEntities.test" || f["file"] == "numericEntities.test" || inp.include?("&")
    return "Script data escaped/double-escaped state" if state == "Script data state"
    return "RCDATA/RAWTEXT/PLAINTEXT state & end-tag matching" if state != "Data state"
    return "StartTag/EndTag/attribute parsing" if exp.any? { |t| t[0] == "StartTag" || t[0] == "EndTag" } || act.any? { |t| t[0] == "StartTag" || t[0] == "EndTag" }
    "other (#{f["file"]}: #{desc[0, 40]})"
  end

  def self.classify_tokenizer_error_failure(f)
    exp = f["expected_errors"] || []
    act = f["actual_errors"] || []
    exp_codes = exp.map { |e| e["code"] }
    act_codes = act.map { |e| e["code"] }

    return "line/col position mismatch only (exact code sequence matches)" if f["codes_match"]

    missing = exp_codes - act_codes
    extra = act_codes - exp_codes
    if !missing.empty? && extra.empty?
      "missing error code(s): #{missing.uniq.sort.join(", ")}"
    elsif missing.empty? && !extra.empty?
      "extra error code(s): #{extra.uniq.sort.join(", ")}"
    elsif !missing.empty? && !extra.empty?
      "different error code(s): expected [#{missing.uniq.sort.join(",")}] vs got [#{extra.uniq.sort.join(",")}]"
    else
      "error count/order mismatch: expected #{exp_codes.inspect} vs got #{act_codes.inspect}"
    end
  end

  def self.first_diff_line(expected, actual)
    el = expected.to_s.split("\n", -1)
    al = actual.to_s.split("\n", -1)
    max = [el.length, al.length].max
    max.times do |i|
      next if el[i] == al[i]
      return "L#{i + 1}: exp=#{el[i].inspect} vs act=#{al[i].inspect}"
    end
    "identical"
  end

  def self.classify_encoding_failure(c)
    return "HTML5 parse crash (#{c["html5_parse_error"]&.split(":")&.first})" if c["html5_parse_error"]
    return "chardet (no <meta> tag, statistical Big5 detection not implemented)" if c["chardet"]
    return "scripted document.write('<meta>') (no JS engine)" if c["scripted"]
    if c["html5_label_ok"] && !c["html5_strict_ok"]
      return "ISO-8859-1 used instead of Windows-1252 (Ruby distinguishes 0x80-0x9F)"
    end
    preview = c["data_preview"].to_s
    if preview.include?("UTF-16")
      return "<meta charset=UTF-16*> not mapped to UTF-8 per WHATWG prescan"
    elsif preview.include?("characters xxx") || preview.include?("multi-script test")
      return "<meta> past 1024-byte prescan window (or comment stripping)"
    elsif preview.include?("http-equiv") || preview.include?("content=")
      return "meta http-equiv/content attribute validation bug"
    elsif preview.include?("<script") || preview.include?("<style")
      return "<meta> inside <script>/<style> or comment"
    elsif preview.include?("charset")
      return "malformed/unquoted/split <meta charset> attribute parsing"
    end
    "other encoding prescan mismatch (exp=#{c["expected"]} got=#{c["html5_detected_raw"]})"
  end

  def self.pct(num, den)
    return "n/a" if den.nil? || den == 0
    format("%.2f%%", (num.to_f / den) * 100.0)
  end

  def self.cluster_items(items, max_samples: 2, &classifier)
    groups = Hash.new { |h, k| h[k] = [] }
    items.each { |item| groups[classifier.call(item)] << item }
    groups.sort_by { |k, v| [-v.length, k] }.map do |reason, list|
      {
        "cluster" => reason,
        "count" => list.length,
        "samples" => list.first(max_samples),
      }
    end
  end

  def self.build_combined_report(suite_dir:, suites:, pure:, native:, max_samples:)
    report = {
      "generated_at" => Time.now.utc.iso8601,
      "suite_dir" => suite_dir,
      "suites_requested" => suites,
      "pure" => {
        "available" => pure["available"],
        "ruby" => pure["ruby_description"],
        "nokogiri_version" => pure["nokogiri_version"],
        "elapsed_sec" => pure["elapsed_sec"],
        "error" => pure["error"],
      },
      "native" => native ? {
        "available" => native["available"],
        "ruby" => native["ruby_description"],
        "nokogiri_version" => native["nokogiri_version"],
        "libgumbo" => native["libgumbo"],
        "elapsed_sec" => native["elapsed_sec"],
        "error" => native["error"],
      } : { "available" => false, "skipped" => true },
      "results" => {},
    }

    # --- 1. Tokenizer ---
    if suites.include?("tokenizer") && pure["available"] && pure.dig("suites", "tokenizer", "available")
      tok = pure["suites"]["tokenizer"]
      std_files = tok["files"].reject { |f| f["xml_violation"] }
      xml_files = tok["files"].select { |f| f["xml_violation"] }

      std_token_failures = tok["token_failures"].reject { |f| f["xml_violation"] }
      std_error_failures = tok["error_failures"].reject { |f| f["xml_violation"] }

      std_total = std_files.sum { |f| f["total"] }
      std_tok_pass = std_files.sum { |f| f["token_pass"] }
      std_tok_fail = std_files.sum { |f| f["token_fail"] }
      std_crashes = std_files.sum { |f| f["crashes"] }
      std_err_exact = std_files.sum { |f| f["error_exact_pass"] }
      std_err_codes = std_files.sum { |f| f["error_codes_pass"] }
      std_err_count = std_files.sum { |f| f["error_count_pass"] }

      report["results"]["tokenizer"] = {
        "standard_summary" => {
          "files" => std_files.length,
          "total_runs" => std_total,
          "token_pass" => std_tok_pass,
          "token_fail" => std_tok_fail,
          "crashes" => std_crashes,
          "token_pass_pct" => pct(std_tok_pass, std_total),
          "error_exact_pass" => std_err_exact,
          "error_exact_pct" => pct(std_err_exact, std_total),
          "error_codes_pass" => std_err_codes,
          "error_codes_pct" => pct(std_err_codes, std_total),
          "error_count_pass" => std_err_count,
          "error_count_pct" => pct(std_err_count, std_total),
        },
        "xml_violation_summary" => xml_files.first,
        "files" => tok["files"],
        "token_failure_clusters" => cluster_items(std_token_failures, max_samples: max_samples) { |f| classify_tokenizer_token_failure(f) },
        "error_failure_clusters" => cluster_items(std_error_failures, max_samples: max_samples) { |f| classify_tokenizer_error_failure(f) },
        "all_token_failures" => tok["token_failures"],
      }
    end

    # --- 2. Tree-Construction ---
    if suites.include?("tree") && pure["available"] && pure.dig("suites", "tree", "available")
      pt = pure["suites"]["tree"]
      nt = (native && native["available"]) ? native.dig("suites", "tree") : nil

      native_files_by_name = nt ? nt["files"].each_with_object({}) { |f, h| h[f["file"]] = f } : {}
      merged_files = pt["files"].map do |pf|
        nf = native_files_by_name[pf["file"]]
        row = pf.dup
        if nf
          row["native_tree_pass"] = nf["tree_pass"]
          row["native_tree_fail"] = nf["tree_fail"]
          row["native_crashes"] = nf["crashes"]
          row["native_err_count_pass"] = nf["err_count_pass"]
          row["native_new_err_pass"] = nf["new_err_pass"]
          row["native_frag_node_pass"] = nf["frag_node_pass"]
        end
        row
      end

      pure_only_fails = []
      native_only_fails = []
      both_fails = []
      pure_vs_native_tree_diffs = []
      pure_err_only_diffs = []
      pure_new_err_fails = []

      pt["cases"].each do |key, pc|
        next if pc["scripted"]
        nc = nt ? nt["cases"][key] : nil
        p_ok = pc["tree_ok"]
        n_ok = nc ? nc["tree_ok"] : nil

        if !p_ok && n_ok == true
          pure_only_fails << pc.merge("key" => key, "diff" => first_diff_line(pc["expected_tree"], pc["actual_tree"]))
        elsif p_ok && n_ok == false
          native_only_fails << nc.merge("key" => key, "diff" => first_diff_line(nc["expected_tree"], nc["actual_tree"]))
        elsif !p_ok && (n_ok == false || n_ok.nil?)
          both_fails << pc.merge(
            "key" => key,
            "diff" => first_diff_line(pc["expected_tree"], pc["actual_tree"]),
            "native_actual_tree" => nc&.dig("actual_tree"),
            "pure_matches_native" => nc ? (pc["actual_tree"] == nc["actual_tree"]) : nil,
          )
        end

        if nc && pc["actual_tree"] != nc["actual_tree"]
          pure_vs_native_tree_diffs << {
            "key" => key,
            "file" => pc["file"],
            "index" => pc["index"],
            "script_on" => pc["script_on"],
            "context" => pc["context"],
            "pure_ok" => p_ok,
            "native_ok" => n_ok,
            "data" => pc["data"] || nc["data"],
            "expected_tree" => pc["expected_tree"] || nc["expected_tree"],
            "pure_tree" => pc["actual_tree"],
            "native_tree" => nc["actual_tree"],
          }
        end

        if p_ok && pc["err_count_ok"] == false
          pure_err_only_diffs << pc.merge("key" => key, "native_err_count_ok" => nc&.dig("err_count_ok"), "native_act_err_count" => nc&.dig("act_err_count"))
        end
        if pc["new_err_ok"] == false
          pure_new_err_fails << pc.merge("key" => key, "native_new_err_ok" => nc&.dig("new_err_ok"))
        end
      end

      std_files = merged_files.reject { |f| f["scripted"] }
      scr_files = merged_files.select { |f| f["scripted"] }

      summarize_tc = lambda do |list|
        tot = list.sum { |f| f["total_runs"] }
        pp_cnt = list.sum { |f| f["tree_pass"] }
        pf_cnt = list.sum { |f| f["tree_fail"] }
        p_cr = list.sum { |f| f["crashes"] }
        p_ec = list.sum { |f| f["err_count_pass"] }
        p_ne = list.sum { |f| f["new_err_pass"] }
        ne_tot = list.sum { |f| f["new_err_total"] }
        fn_tot = list.sum { |f| f["frag_node_runs"] }
        fn_pass = list.sum { |f| f["frag_node_pass"] }
        fn_diff = list.sum { |f| f["frag_node_diff"] }

        h = {
          "files" => list.length,
          "test_cases" => list.sum { |f| f["test_cases"] },
          "total_runs" => tot,
          "pure_tree_pass" => pp_cnt,
          "pure_tree_fail" => pf_cnt,
          "pure_crashes" => p_cr,
          "pure_tree_pct" => pct(pp_cnt, tot),
          "pure_err_count_pass" => p_ec,
          "pure_err_count_pct" => pct(p_ec, tot),
          "pure_new_err_pass" => p_ne,
          "new_err_total" => ne_tot,
          "pure_frag_node_runs" => fn_tot,
          "pure_frag_node_pass" => fn_pass,
          "pure_frag_node_diff" => fn_diff,
        }
        if nt
          np_cnt = list.sum { |f| f["native_tree_pass"] || 0 }
          nf_cnt = list.sum { |f| f["native_tree_fail"] || 0 }
          n_cr = list.sum { |f| f["native_crashes"] || 0 }
          n_ec = list.sum { |f| f["native_err_count_pass"] || 0 }
          n_ne = list.sum { |f| f["native_new_err_pass"] || 0 }
          h.merge!(
            "native_tree_pass" => np_cnt,
            "native_tree_fail" => nf_cnt,
            "native_crashes" => n_cr,
            "native_tree_pct" => pct(np_cnt, tot),
            "native_err_count_pass" => n_ec,
            "native_err_count_pct" => pct(n_ec, tot),
            "native_new_err_pass" => n_ne,
          )
        end
        h
      end

      report["results"]["tree"] = {
        "standard_summary" => summarize_tc.call(std_files),
        "scripted_summary" => summarize_tc.call(scr_files),
        "delta_summary" => {
          "pure_only_fails" => pure_only_fails.length,
          "native_only_fails" => native_only_fails.length,
          "both_fails" => both_fails.length,
          "pure_vs_native_tree_diffs" => pure_vs_native_tree_diffs.length,
          "pure_err_count_only_diffs" => pure_err_only_diffs.length,
          "pure_new_err_fails" => pure_new_err_fails.length,
        },
        "files" => merged_files,
        "pure_only_fails" => pure_only_fails,
        "native_only_fails" => native_only_fails,
        "both_fails" => both_fails,
        "pure_err_only_diffs" => pure_err_only_diffs,
        "pure_new_err_fails" => pure_new_err_fails,
      }
    end

    # --- 3. Encoding ---
    if suites.include?("encoding") && pure["available"] && pure.dig("suites", "encoding", "available")
      pe = pure["suites"]["encoding"]
      ne = (native && native["available"]) ? native.dig("suites", "encoding") : nil
      native_by_file = ne ? ne["files"].each_with_object({}) { |f, h| h[f["file"]] = f } : {}

      merged_files = pe["files"].map do |pf|
        nf = native_by_file[pf["file"]]
        row = pf.dup
        if nf
          row["native_html5_strict_pass"] = nf["html5_strict_pass"]
          row["native_html5_label_pass"] = nf["html5_label_pass"]
          row["native_html5_parse_crashes"] = nf["html5_parse_crashes"]
          row["native_er_pass"] = nf["er_pass"]
        end
        row
      end

      pure_strict_fails = pe["cases"].values.reject { |c| c["html5_strict_ok"] }
      pure_label_fails = pe["cases"].values.reject { |c| c["html5_label_ok"] }
      pure_vs_native_diffs = []
      if ne
        pe["cases"].each do |k, pc|
          nc = ne["cases"][k]
          next unless nc
          if pc["html5_detected_raw"] != nc["html5_detected_raw"] ||
             pc["html5_parse_error"] != nc["html5_parse_error"] ||
             pc["er_detected_whatwg"] != nc["er_detected_whatwg"]
            pure_vs_native_diffs << { "key" => k, "pure" => pc, "native" => nc }
          end
        end
      end

      std_enc = merged_files.reject { |f| f["scripted"] || f["chardet"] }
      tot_std = std_enc.sum { |f| f["total"] }
      report["results"]["encoding"] = {
        "standard_summary" => {
          "files" => std_enc.length,
          "total" => tot_std,
          "pure_html5_strict_pass" => std_enc.sum { |f| f["html5_strict_pass"] },
          "pure_html5_label_pass" => std_enc.sum { |f| f["html5_label_pass"] },
          "pure_html5_crashes" => std_enc.sum { |f| f["html5_parse_crashes"] },
          "pure_er_pass" => std_enc.sum { |f| f["er_pass"] },
          "native_html5_strict_pass" => ne ? std_enc.sum { |f| f["native_html5_strict_pass"] || 0 } : nil,
          "native_html5_label_pass" => ne ? std_enc.sum { |f| f["native_html5_label_pass"] || 0 } : nil,
          "native_html5_crashes" => ne ? std_enc.sum { |f| f["native_html5_parse_crashes"] || 0 } : nil,
          "native_er_pass" => ne ? std_enc.sum { |f| f["native_er_pass"] || 0 } : nil,
        },
        "files" => merged_files,
        "pure_vs_native_diffs" => pure_vs_native_diffs,
        "html5_strict_failure_clusters" => cluster_items(pure_strict_fails, max_samples: max_samples) { |c| classify_encoding_failure(c) },
        "html5_label_failure_clusters" => cluster_items(pure_label_fails, max_samples: max_samples) { |c| classify_encoding_failure(c) },
        "cases" => pe["cases"],
      }
    end

    # --- 4. Serializer ---
    if suites.include?("serializer") && pure["available"] && pure.dig("suites", "serializer", "available")
      ps = pure["suites"]["serializer"]
      ns = (native && native["available"]) ? native.dig("suites", "serializer") : nil
      native_by_file = ns ? ns["files"].each_with_object({}) { |f, h| h[f["file"]] = f } : {}

      pure_vs_native_diffs = []
      pure_vs_native_compared = 0
      pure_vs_native_matched = 0

      if ns
        ps["cases"].each do |k, pc|
          nc = ns["cases"][k]
          next unless nc && pc["dom_representable"] && nc["dom_representable"]
          pure_vs_native_compared += 1
          if pc["actual_html"] == nc["actual_html"]
            pure_vs_native_matched += 1
          else
            pure_vs_native_diffs << {
              "key" => k,
              "file" => pc["file"],
              "description" => pc["description"],
              "category" => pc["category"],
              "pure_html" => pc["actual_html"],
              "native_html" => nc["actual_html"],
              "expected" => pc["expected"],
            }
          end
        end
      end

      merged_files = ps["files"].map do |pf|
        nf = native_by_file[pf["file"]]
        row = pf.dup
        if nf
          row["native_exact_expected_match"] = nf["exact_expected_match"]
          row["native_open_tag_expected_match"] = nf["open_tag_expected_match"]
          row["native_xhtml_match"] = nf["xhtml_match"]
          row["native_crashes"] = nf["crashes"]
          # Count per-file pure vs native exact parity
          f_comp = 0
          f_eq = 0
          ps["cases"].each do |k, pc|
            next unless pc["file"] == pf["file"] && pc["dom_representable"]
            nc = ns["cases"][k]
            next unless nc && nc["dom_representable"]
            f_comp += 1
            f_eq += 1 if pc["actual_html"] == nc["actual_html"]
          end
          row["pure_vs_native_compared"] = f_comp
          row["pure_vs_native_matched"] = f_eq
        end
        row
      end

      core_cases = ps["cases"].values.select { |c| c["category"] == "applicable_core" }
      report["results"]["serializer"] = {
        "summary" => {
          "total_tests" => merged_files.sum { |f| f["total"] },
          "dom_built" => merged_files.sum { |f| f["dom_built"] },
          "orphan_skipped" => merged_files.sum { |f| f["orphan_skipped"] },
          "applicable_core" => merged_files.sum { |f| f["applicable_core"] },
          "python_option" => merged_files.sum { |f| f["python_option"] },
          "optional_tag_omission" => merged_files.sum { |f| f["optional_tag_omission"] },
          "pure_vs_native_compared" => pure_vs_native_compared,
          "pure_vs_native_matched" => pure_vs_native_matched,
          "pure_vs_native_diffs_count" => pure_vs_native_diffs.length,
          "core_exact_expected_match" => core_cases.count { |c| c["exact_expected_ok"] },
          "core_open_tag_expected_match" => core_cases.count { |c| c["open_tag_expected_ok"] },
        },
        "files" => merged_files,
        "pure_vs_native_diffs" => pure_vs_native_diffs,
        "core_cases" => core_cases,
      }
    end

    report
  end

  def self.print_console_report(report)
    puts "=" * 88
    puts "html5lib-tests Full Conformance Baseline"
    puts "=" * 88
    puts "Suite dir : #{report["suite_dir"]}"
    puts "Pure-Ruby : #{report.dig("pure", "nokogiri_version")} | #{report.dig("pure", "ruby")} (#{report.dig("pure", "elapsed_sec")}s)"
    if report.dig("native", "available")
      puts "Native    : #{report.dig("native", "nokogiri_version")} (libgumbo #{report.dig("native", "libgumbo")}) | #{report.dig("native", "ruby")} (#{report.dig("native", "elapsed_sec")}s)"
    else
      puts "Native    : UNAVAILABLE (#{report.dig("native", "error") || "skipped"})"
    end

    # 1. Tokenizer
    if (tok = report.dig("results", "tokenizer"))
      puts
      puts "-" * 88
      puts "1. TOKENIZER SUITE (Pure-Ruby Nokogiri::Pure::Html5::Tokenizer)"
      puts "-" * 88
      s = tok["standard_summary"]
      puts format("Standard HTML5 (%d files, %d runs): Tokens %d/%d (%s, %d fail, %d crash)",
                  s["files"], s["total_runs"], s["token_pass"], s["total_runs"], s["token_pass_pct"], s["token_fail"], s["crashes"])
      puts format("Parse Errors   (%d files, %d runs): Exact %d/%d (%s) | Codes %d/%d (%s) | Count %d/%d (%s)",
                  s["files"], s["total_runs"],
                  s["error_exact_pass"], s["total_runs"], s["error_exact_pct"],
                  s["error_codes_pass"], s["total_runs"], s["error_codes_pct"],
                  s["error_count_pass"], s["total_runs"], s["error_count_pct"])
      puts
      puts format("%-34s %6s %11s %6s %11s %11s", "File", "Runs", "Tok Pass", "Fail", "Err Exact", "Err Codes")
      tok["files"].each do |f|
        tag = f["xml_violation"] ? " [xmlViolation]" : ""
        puts format("%-34s %6d %5d/%-5d %6d %5d/%-5d %5d/%-5d",
                    "#{f["file"]}#{tag}", f["total"], f["token_pass"], f["total"], f["token_fail"],
                    f["error_exact_pass"], f["total"], f["error_codes_pass"], f["total"])
      end

      unless tok["token_failure_clusters"].empty?
        puts
        puts "Top Tokenizer Token-Stream Failure Clusters (standard HTML5):"
        tok["token_failure_clusters"].each do |cl|
          puts format("  [%4d] %s", cl["count"], cl["cluster"])
          cl["samples"].each do |sp|
            puts "         ex (#{sp["file"]}##{sp["index"]} #{sp["state"]}): in=#{sp["input"].inspect}"
            puts "           exp=#{sp["expected"].inspect}"
            puts "           act=#{sp["actual"].inspect}"
          end
        end
      end

      unless tok["error_failure_clusters"].empty?
        puts
        puts "Top Tokenizer Parse-Error Failure Clusters (standard HTML5, top 10):"
        tok["error_failure_clusters"].first(10).each do |cl|
          puts format("  [%4d] %s", cl["count"], cl["cluster"])
        end
      end
    end

    # 2. Tree-Construction
    if (tc = report.dig("results", "tree"))
      puts
      puts "-" * 88
      puts "2. TREE-CONSTRUCTION SUITE (Pure-Ruby vs Native libgumbo vs WHATWG #document)"
      puts "-" * 88
      s = tc["standard_summary"]
      puts format("Standard (%d files, %d cases, %d runs):", s["files"], s["test_cases"], s["total_runs"])
      puts format("  Pure-Ruby : Tree %d/%d (%s, %d fail, %d crash) | ErrCount %d/%d (%s) | NewErr %d/%d | FragNode %d/%d (diff=%d)",
                  s["pure_tree_pass"], s["total_runs"], s["pure_tree_pct"], s["pure_tree_fail"], s["pure_crashes"],
                  s["pure_err_count_pass"], s["total_runs"], s["pure_err_count_pct"],
                  s["pure_new_err_pass"], s["new_err_total"],
                  s["pure_frag_node_pass"], s["pure_frag_node_runs"], s["pure_frag_node_diff"])
      if s.key?("native_tree_pass")
        puts format("  Native    : Tree %d/%d (%s, %d fail, %d crash) | ErrCount %d/%d (%s) | NewErr %d/%d",
                    s["native_tree_pass"], s["total_runs"], s["native_tree_pct"], s["native_tree_fail"], s["native_crashes"],
                    s["native_err_count_pass"], s["total_runs"], s["native_err_count_pct"],
                    s["native_new_err_pass"], s["new_err_total"])
      end
      scr = tc["scripted_summary"]
      if scr["files"] > 0
        puts format("Scripted (%d files, %d runs — requires JS execution): Pure %d/%d | Native %s",
                    scr["files"], scr["total_runs"], scr["pure_tree_pass"], scr["total_runs"],
                    scr.key?("native_tree_pass") ? "#{scr["native_tree_pass"]}/#{scr["total_runs"]}" : "n/a")
      end
      d = tc["delta_summary"]
      puts format("Delta (standard): pure_only_fail=%d | native_only_fail=%d | both_fail=%d | pure_vs_native_tree_diffs=%d | pure_err_count_only_diffs=%d | pure_new_err_fails=%d",
                  d["pure_only_fails"], d["native_only_fails"], d["both_fails"],
                  d["pure_vs_native_tree_diffs"], d["pure_err_count_only_diffs"], d["pure_new_err_fails"])

      failing_files = tc["files"].select { |f| f["tree_fail"] > 0 || (f["native_tree_fail"] || 0) > 0 || f["err_count_pass"] < f["total_runs"] || f["new_err_pass"] < f["new_err_total"] }
      if failing_files.empty?
        puts "All #{tc["files"].length} files: 100% pass on trees and errors!"
      else
        puts
        puts format("%-46s %5s %10s %10s %10s %10s", "File (with any fail/err diff)", "Runs", "Pure Tree", "Nat Tree", "Pure Err", "Nat Err")
        failing_files.each do |f|
          nt_str = f.key?("native_tree_pass") ? "#{f["native_tree_pass"]}/#{f["total_runs"]}" : "n/a"
          ne_str = f.key?("native_err_count_pass") ? "#{f["native_err_count_pass"]}/#{f["total_runs"]}" : "n/a"
          puts format("%-46s %5d %10s %10s %10s %10s",
                      f["file"], f["total_runs"],
                      "#{f["tree_pass"]}/#{f["total_runs"]}", nt_str,
                      "#{f["err_count_pass"]}/#{f["total_runs"]}", ne_str)
        end
      end
    end

    # 3. Encoding
    if (enc = report.dig("results", "encoding"))
      puts
      puts "-" * 88
      puts "3. ENCODING SUITE (Pure-Ruby vs Native HTML5 prescan & HTML4::EncodingReader)"
      puts "-" * 88
      s = enc["standard_summary"]
      puts format("Standard prescan (%d files, %d cases):", s["files"], s["total"])
      puts format("  Pure-Ruby : HTML5 Strict %d/%d (%s) | Label-Eq %d/%d (%s) | Crashes %d | EncodingReader %d/%d (%s)",
                  s["pure_html5_strict_pass"], s["total"], pct(s["pure_html5_strict_pass"], s["total"]),
                  s["pure_html5_label_pass"], s["total"], pct(s["pure_html5_label_pass"], s["total"]),
                  s["pure_html5_crashes"], s["pure_er_pass"], s["total"], pct(s["pure_er_pass"], s["total"]))
      if s["native_html5_strict_pass"]
        puts format("  Native    : HTML5 Strict %d/%d (%s) | Label-Eq %d/%d (%s) | Crashes %d | EncodingReader %d/%d (%s)",
                    s["native_html5_strict_pass"], s["total"], pct(s["native_html5_strict_pass"], s["total"]),
                    s["native_html5_label_pass"], s["total"], pct(s["native_html5_label_pass"], s["total"]),
                    s["native_html5_crashes"], s["native_er_pass"], s["total"], pct(s["native_er_pass"], s["total"]))
      end
      puts "  Pure vs Native encoding diffs: #{enc["pure_vs_native_diffs"].length}"
      puts
      puts format("%-28s %5s %10s %10s %7s %10s %10s", "File", "Cases", "PureStr", "PureLbl", "Crash", "NatLbl", "PureER")
      enc["files"].each do |f|
        nl = f.key?("native_html5_label_pass") ? "#{f["native_html5_label_pass"]}/#{f["total"]}" : "n/a"
        puts format("%-28s %5d %10s %10s %7d %10s %10s",
                    f["file"], f["total"],
                    "#{f["html5_strict_pass"]}/#{f["total"]}",
                    "#{f["html5_label_pass"]}/#{f["total"]}",
                    f["html5_parse_crashes"], nl,
                    "#{f["er_pass"]}/#{f["total"]}")
      end

      unless enc["html5_strict_failure_clusters"].empty?
        puts
        puts "Encoding HTML5 Strict Failure Clusters:"
        enc["html5_strict_failure_clusters"].each do |cl|
          puts format("  [%4d] %s", cl["count"], cl["cluster"])
        end
      end
    end

    # 4. Serializer
    if (ser = report.dig("results", "serializer"))
      puts
      puts "-" * 88
      puts "4. SERIALIZER SUITE (Pure-Ruby vs Native HTML5::Document#to_html vs html5lib)"
      puts "-" * 88
      s = ser["summary"]
      puts format("Total: %d tests (%d DOM-representable, %d orphan-EndTag stream-only)",
                  s["total_tests"], s["dom_built"], s["orphan_skipped"])
      puts format("Breakdown: %d core | %d optionaltags | %d python-options",
                  s["applicable_core"], s["optional_tag_omission"], s["python_option"])
      if s["pure_vs_native_compared"] > 0
        puts format("Pure vs Native to_html exact parity: %d/%d (%s, %d diffs)",
                    s["pure_vs_native_matched"], s["pure_vs_native_compared"],
                    pct(s["pure_vs_native_matched"], s["pure_vs_native_compared"]),
                    s["pure_vs_native_diffs_count"])
      end
      puts format("core.test vs html5lib expected: exact=%d/%d | open-tag=%d/%d",
                  s["core_exact_expected_match"], s["applicable_core"],
                  s["core_open_tag_expected_match"], s["applicable_core"])
      puts
      puts format("%-22s %5s %5s %8s %12s %10s %10s", "File", "Total", "DOM", "Orphan", "Pure==Nat", "ExactExp", "OpenTag")
      ser["files"].each do |f|
        pn = f.key?("pure_vs_native_compared") ? "#{f["pure_vs_native_matched"]}/#{f["pure_vs_native_compared"]}" : "n/a"
        puts format("%-22s %5d %5d %8d %12s %10s %10s",
                    f["file"], f["total"], f["dom_built"], f["orphan_skipped"],
                    pn, "#{f["exact_expected_match"]}/#{f["dom_built"]}",
                    "#{f["open_tag_expected_match"]}/#{f["dom_built"]}")
      end

      unless ser["pure_vs_native_diffs"].empty?
        puts
        puts "Pure vs Native Serializer Diffs:"
        ser["pure_vs_native_diffs"].each do |d|
          puts "  #{d["key"]} (#{d["description"]}): pure=#{d["pure_html"].inspect} vs native=#{d["native_html"].inspect}"
        end
      end
    end
  end
end

# ============================================================================
# CLI ENTRY POINT
# ============================================================================

options = {
  dir: default_suite_dir,
  suites: ALL_SUITES.dup,
  json: nil,
  ruby: ENV.fetch("RUBY_HEAD", RbConfig.ruby),
  zjit: true,
  native: true,
  file: nil,
  max_samples: 2,
  worker: nil,
  worker_out: nil,
}

OptionParser.new do |opts|
  opts.banner = "Usage: ruby scripts/run_html5lib_conformance.rb [options]"
  opts.on("--dir=PATH", String, "Path to html5lib-tests directory") { |v| options[:dir] = File.expand_path(v) }
  opts.on("--suite=LIST", String, "Suites: all,tokenizer,tree,encoding,serializer (default: all)") do |v|
    list = v.split(",").map { |s| s.strip.downcase }.reject(&:empty?)
    if list.include?("all")
      options[:suites] = ALL_SUITES.dup
    else
      normalized = list.map { |s| s == "tree-construction" ? "tree" : s }
      unknown = normalized - ALL_SUITES
      abort "Unknown suite(s): #{unknown.join(", ")} (expected: all, #{ALL_SUITES.join(", ")})" unless unknown.empty?
      options[:suites] = normalized.uniq
    end
  end
  opts.on("--json=PATH", String, "Write full JSON report to PATH") { |v| options[:json] = File.expand_path(v) }
  opts.on("--ruby=PATH", String, "Ruby binary for worker subprocesses") { |v| options[:ruby] = v }
  opts.on("--[no-]zjit", "Run worker subprocesses with --zjit when supported (default: true)") { |v| options[:zjit] = v }
  opts.on("--[no-]native", "Also run Native Nokogiri comparison (default: true)") { |v| options[:native] = v }
  opts.on("--file=PATTERN", String, "Substring filter on test filenames") { |v| options[:file] = v }
  opts.on("--max-samples=N", Integer, "Max sample reproducers per failure cluster (default: 2)") { |v| options[:max_samples] = v }
  opts.on("--worker=MODE", String, "Internal worker mode (pure|native)") { |v| options[:worker] = v }
  opts.on("--worker-out=PATH", String, "Internal worker output JSON path") { |v| options[:worker_out] = v }
end.parse!

if options[:worker]
  Worker.run!(
    mode: options[:worker],
    suite_dir: options[:dir],
    suites: options[:suites],
    out_path: options[:worker_out],
    file_filter: options[:file],
  )
  exit 0
end

abort "html5lib-tests directory not found: #{options[:dir]}" unless Dir.exist?(options[:dir])

jit_flags = (options[:zjit] && Orchestrator.supports_zjit?(options[:ruby])) ? ["--zjit"] : []

pure_res = Orchestrator.spawn_worker(
  ruby_bin: options[:ruby],
  jit_flags: jit_flags,
  mode: "pure",
  suite_dir: options[:dir],
  suites: options[:suites],
  file_filter: options[:file],
)

unless pure_res["available"]
  warn "Pure-Ruby worker failed: #{pure_res["error"]}"
  warn pure_res["stderr"] if pure_res["stderr"]
  exit 1
end

native_res = nil
if options[:native] && (options[:suites] - ["tokenizer"]).any?
  native_res = Orchestrator.spawn_worker(
    ruby_bin: options[:ruby],
    jit_flags: jit_flags,
    mode: "native",
    suite_dir: options[:dir],
    suites: options[:suites] - ["tokenizer"],
    file_filter: options[:file],
  )
end

report = Orchestrator.build_combined_report(
  suite_dir: options[:dir],
  suites: options[:suites],
  pure: pure_res,
  native: native_res,
  max_samples: options[:max_samples],
)

Orchestrator.print_console_report(report)

if options[:json]
  File.write(options[:json], "#{JSON.pretty_generate(report)}\n")
  puts
  puts "JSON report written to: #{options[:json]}"
end
