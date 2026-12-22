#!/usr/bin/env ruby
# frozen_string_literal: true

# Standalone, portable differential conformance runner comparing Pure-Ruby
# Nokogiri (--zjit) against Native Nokogiri (libxslt 1.1.45 / libxml2) across
# GNOME libxslt's official XSLT 1.0 + EXSLT test suites.
#
# 100% portable: zero hardcoded user/machine paths.
#
# Usage:
#   ruby scripts/run_libxslt_conformance.rb \
#     --libxslt-dir=/path/to/libxslt \
#     --suites=all \
#     --json=/tmp/libxslt_baseline.json

require "base64"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "rbconfig"
require "time"
require "tmpdir"

ROOT = File.expand_path("..", __dir__)
PURE_LIB = File.join(ROOT, "lib")
WORKER_SCRIPT = File.join(__dir__, "libxslt_conformance_worker.rb")
DEFAULT_RUBY = ENV.fetch("RUBY_HEAD", RbConfig.ruby)

# Default stylesheet params passed by GNOME libxslt's tests/runtest.c
RUNTEST_DEFAULT_PARAMS = ["test", "'passed_value'", "test2", "'passed_value2'"].freeze

CORE_SUITES = %w[
  rec
  rec2
  general
  encoding
  documents
  numbers
  keys
  namespaces
  extensions
  reports
].freeze

EXSLT_SUITES = %w[
  exslt_common
  exslt_crypto
  exslt_date
  exslt_dynamic
  exslt_functions
  exslt_math
  exslt_saxon
  exslt_sets
  exslt_strings
].freeze

REALWORLD_SUITES = %w[
  xsltmark
  multiple
  xinclude
  xmlspec
  docbook
].freeze

ALL_SUITES = (CORE_SUITES + EXSLT_SUITES + REALWORLD_SUITES).freeze

SUITE_ALIASES = {
  "all" => ALL_SUITES,
  "core" => CORE_SUITES,
  "exslt" => EXSLT_SUITES,
  "realworld" => REALWORLD_SUITES,
}.freeze

RUNTEST_SUITE_DIRS = {
  "rec" => "REC",
  "rec2" => "REC2",
  "general" => "general",
  "encoding" => "encoding",
  "documents" => "documents",
  "numbers" => "numbers",
  "keys" => "keys",
  "namespaces" => "namespaces",
  "extensions" => "extensions",
  "reports" => "reports",
  "exslt_common" => "exslt/common",
  "exslt_crypto" => "exslt/crypto",
  "exslt_date" => "exslt/date",
  "exslt_dynamic" => "exslt/dynamic",
  "exslt_functions" => "exslt/functions",
  "exslt_math" => "exslt/math",
  "exslt_saxon" => "exslt/saxon",
  "exslt_sets" => "exslt/sets",
  "exslt_strings" => "exslt/strings",
}.freeze

# Exact test matrix from tests/XSLTMark/Makefile.am
XSLTMARK_STATIC_CASES = [
  ["attsets", "attsets.xsl", "chart.xml"],
  ["axis", "axis.xsl", "axis.xml"],
  ["backwards", "backwards.xsl", "game.xml"],
  ["bottles", "bottles.xsl", "bottles.xml"],
  ["breadth", "find.xsl", "breadth.xml"],
  ["brutal", "brutal.xsl", "brutal.xml"],
  ["chart", "chart.xsl", "chart.xml"],
  ["current", "current.xsl", "current.xml"],
  ["depth", "find.xsl", "depth.xml"],
  ["game", "game.xsl", "game.xml"],
  ["html", "html.xsl", "html.xml"],
  ["inventory", "inventory.xsl", "inventory.xml"],
  ["metric", "metric.xsl", "metric.xml"],
  ["number", "number.xsl", "number.xml"],
  ["oddtemplate", "oddtemplate.xsl", "oddtemplate.xml"],
  ["priority", "priority.xsl", "priority.xml"],
  ["products", "products.xsl", "products.xml"],
  ["queens", "queens.xsl", "queens.xml"],
  ["reverser", "reverser.xsl", "gettysburg.xml"],
  ["summarize", "summarize.xsl", "queens.xsl"],
  ["total", "total.xsl", "chart.xml"],
  ["tower", "tower.xsl", "tower.xml"],
  ["trend", "trend.xsl", "trend.xml"],
  ["union", "union.xsl", "union.xml"],
  ["xpath", "xpath.xsl", "xpath.xml"],
  ["xslbench1", "xslbench1.xsl", "xslbench1.xml"],
  ["xslbench2", "xslbench2.xsl", "xslbenchdream.xml"],
  ["xslbench3", "xslbench3.xsl", "xslbenchdream.xml"],
].freeze

XSLTMARK_DBGEN_CASES = [
  ["alphabetize", "alphabetize.xsl", 100],
  ["avts", "avts.xsl", 100],
  ["creation", "creation.xsl", 100],
  ["dbonerow", "dbonerow.xsl", 10_000],
  ["dbtail", "dbtail.xsl", 100],
  ["decoy", "decoy.xsl", 100],
  ["encrypt", "encrypt.xsl", 100],
  ["functions", "functions.xsl", 100],
  ["identity", "identity.xsl", 1_000],
  ["patterns", "patterns.xsl", 100],
  ["prettyprint", "prettyprint.xsl", 100],
  ["stringsort", "stringsort.xsl", 1_000],
].freeze

class PersistentWorker
  attr_reader :mode, :handshake, :respawns

  MAX_STDERR_RING = 8192

  def initialize(ruby_bin:, jit_flags:, mode:, timeout: 5.0, extra_env: {})
    @ruby_bin = ruby_bin
    @jit_flags = jit_flags
    @mode = mode
    @timeout = timeout
    @extra_env = extra_env.dup
    @stdin = nil
    @stdout = nil
    @stderr = nil
    @stderr_thr = nil
    @stderr_buf = +""
    @stderr_mu = Mutex.new
    @wait_thr = nil
    @handshake = nil
    @respawns = 0
    spawn_worker!(initial: true)
  end

  def spawn_worker!(initial: false)
    close
    @respawns += 1 unless initial
    err = attempt_spawn(@extra_env)
    return if err.nil?

    # Portable NixOS / custom-libxslt fallback: only triggered if native
    # nokogiri.so fails to find libexslt.so / libxslt.so on startup.
    if initial && @mode == "native" && err =~ /lib(?:e)?xslt\.so/
      nix_lib = Dir.glob("/nix/store/*-libxslt-*/lib").select { |d| File.exist?(File.join(d, "libexslt.so.0")) }.sort.last
      if nix_lib
        cur_ld = ENV["LD_LIBRARY_PATH"].to_s
        merged = cur_ld.empty? ? nix_lib : "#{nix_lib}:#{cur_ld}"
        @extra_env["LD_LIBRARY_PATH"] = merged
        $stderr.puts("[info] Auto-detected LD_LIBRARY_PATH for native libxslt: #{nix_lib}")
        err2 = attempt_spawn(@extra_env)
        return if err2.nil?
        err = err2
      end
    end

    raise "Worker #{@mode} failed to start: #{err}"
  end

  def call(req, timeout: @timeout)
    spawn_worker! unless alive?
    clear_stderr

    @stdin.puts(JSON.generate(req))

    ready = IO.select([@stdout], nil, nil, timeout)
    unless ready
      err = take_stderr
      kill_worker!
      return {
        "status" => "timeout",
        "error_class" => "Timeout",
        "error_msg" => "Timed out after #{timeout}s",
        "stderr" => err,
      }
    end

    line = @stdout.gets
    unless line
      err = take_stderr
      status_code = @wait_thr ? @wait_thr.value.exitstatus : nil
      term_sig = @wait_thr ? @wait_thr.value.termsig : nil
      kill_worker!
      return {
        "status" => "crash",
        "error_class" => "WorkerCrash",
        "error_msg" => "Worker #{@mode} crashed (exit=#{status_code.inspect}, sig=#{term_sig.inspect})",
        "stderr" => err,
      }
    end

    JSON.parse(line)
  rescue IOError, Errno::EPIPE, Errno::ECONNRESET, JSON::ParserError => e
    err = take_stderr
    kill_worker!
    {
      "status" => "crash",
      "error_class" => e.class.name,
      "error_msg" => e.message.to_s[0, 300],
      "stderr" => err,
    }
  end

  def alive?
    @wait_thr && @wait_thr.alive? && @stdin && !@stdin.closed? && @stdout && !@stdout.closed?
  end

  def close
    return unless @wait_thr

    begin
      @stdin.puts('{"op":"quit"}') if @stdin && !@stdin.closed?
    rescue StandardError
      nil
    end
    begin
      @stdin&.close
    rescue StandardError
      nil
    end
    begin
      @wait_thr.join(1.0)
    rescue StandardError
      nil
    end
    kill_worker!
  end

  private

  def attempt_spawn(env)
    cmd = [@ruby_bin, *@jit_flags]
    cmd << "-I#{PURE_LIB}" if @mode == "pure"
    cmd << WORKER_SCRIPT
    cmd << @mode

    @stdin, @stdout, @stderr, @wait_thr = Open3.popen3(env, *cmd)
    @stdin.sync = true
    @stdin.binmode
    @stdout.binmode
    @stderr.binmode
    start_stderr_drainer!

    ready = IO.select([@stdout], nil, nil, 20.0)
    unless ready
      err = take_stderr
      kill_worker!
      return "timed out during startup. stderr=#{err}"
    end

    line = @stdout.gets
    unless line
      sleep 0.05
      err = take_stderr
      kill_worker!
      return "exited during startup. stderr=#{err}"
    end

    @handshake = JSON.parse(line)
    unless @handshake["ready"]
      err = take_stderr
      kill_worker!
      return "bad handshake #{line.inspect} stderr=#{err}"
    end
    nil
  rescue StandardError => e
    err = take_stderr
    kill_worker!
    "#{e.class}: #{e.message} stderr=#{err}"
  end

  # Background thread continuously drains worker stderr into a bounded buffer
  # so verbose <xsl:message> warnings never fill the OS pipe and deadlock.
  def start_stderr_drainer!
    clear_stderr
    io = @stderr
    @stderr_thr = Thread.new do
      begin
        while (chunk = io.readpartial(4096))
          @stderr_mu.synchronize do
            @stderr_buf << chunk
            if @stderr_buf.bytesize > MAX_STDERR_RING
              @stderr_buf = @stderr_buf.byteslice(-MAX_STDERR_RING, MAX_STDERR_RING)
            end
          end
        end
      rescue EOFError, IOError, Errno::EBADF
        nil
      end
    end
  end

  def clear_stderr
    @stderr_mu.synchronize { @stderr_buf = +"" }
  end

  def take_stderr
    @stderr_mu.synchronize do
      out = @stderr_buf.strip
      @stderr_buf = +""
      out
    end
  end

  def kill_worker!
    if @wait_thr && @wait_thr.alive?
      begin
        Process.kill("KILL", @wait_thr.pid)
      rescue StandardError
        nil
      end
      begin
        @wait_thr.join(1.0)
      rescue StandardError
        nil
      end
    end
    [@stdin, @stdout, @stderr].each do |io|
      begin
        io&.close unless io&.closed?
      rescue StandardError
        nil
      end
    end
    begin
      @stderr_thr&.join(0.2)
    rescue StandardError
      nil
    end
    @stdin = @stdout = @stderr = @wait_thr = @stderr_thr = nil
  end
end

module XsltMarkDbGen
  FIRSTNAMES = %w[Al Bob Charles David Egon Farbood George Hank Inki James].freeze
  LASTNAMES = %w[Aranow Barker Corsetti Dershowitz Engleman Franklin Grice Haverford Ilvedson Jones].freeze
  STATES = %w[
    AL AK AZ AR CA CO CT DE FL GA HI ID IL IN IA KS KY LA ME MD
    MA MI MN MS MO MT NE NV NH NJ NM NY NC ND OH OK OR PA RI SC
    SD TN TX UT VT VA WA WV WI WY
  ].freeze

  module_function

  # Deterministic pure-Ruby equivalent of tests/XSLTMark/dbgen.pl (byte-identical).
  def generate(size)
    out = +"<?xml version=\"1.0\"?>\n\n<table>\n"
    size.times do |i|
      out << "  <row>\n"
      out << format("    <id>%04d</id>\n", i)
      out << "    <firstname>#{FIRSTNAMES[i % 10]}</firstname>\n"
      out << "    <lastname>#{LASTNAMES[(i / 10) % 10]}</lastname>\n"
      out << "    <street>#{(i % 100) + 1} Any St.</street>\n"
      out << "    <city>Anytown</city>\n"
      out << "    <state>#{STATES[(i / 100) % 50]}</state>\n"
      out << "    <zip>#{22_000 + (i / 5_000)}</zip>\n"
      out << "  </row>\n"
    end
    out << "</table>\n"
  end
end

module XsltDiffHelpers
  module_function

  def decode_str(val)
    if val.is_a?(Hash) && val.key?("__b64__")
      raw = Base64.strict_decode64(val["__b64__"])
      [raw, val["enc"] || "ASCII-8BIT"]
    elsif val.is_a?(String)
      [val.b, "UTF-8"]
    else
      [val.inspect.b, "OTHER"]
    end
  end

  def normalize_ws(bytes)
    bytes.b.gsub(/[ \t\r\n]+/n, " ".b).strip
  end

  def normalize_markup_ws(bytes)
    bytes.b.gsub(/>[ \t\r\n]+</n, "><".b).gsub(/[ \t\r\n]+/n, " ".b).strip
  end

  def str_diff_summary(a, b)
    a_bytes, a_enc = decode_str(a)
    b_bytes, b_enc = decode_str(b)
    if a_bytes == b_bytes && a_enc != b_enc
      return "encoding_tag_only: native=#{a_enc} vs pure=#{b_enc} (#{a_bytes.bytesize}B identical)"
    end

    min_len = [a_bytes.bytesize, b_bytes.bytesize].min
    idx = 0
    idx += 1 while idx < min_len && a_bytes.getbyte(idx) == b_bytes.getbyte(idx)
    ctx_start = [idx - 20, 0].max
    a_snip = a_bytes.byteslice(ctx_start, 90).inspect
    b_snip = b_bytes.byteslice(ctx_start, 90).inspect
    "byte@#{idx} (len #{a_bytes.bytesize} vs #{b_bytes.bytesize}, enc #{a_enc} vs #{b_enc}): native=#{a_snip} vs pure=#{b_snip}"
  end

  def classify_compile_failure(n_res, p_res)
    if n_res["compile_ok"] && !p_res["compile_ok"]
      err = p_res["compile_error"] || {}
      cls = err["error_class"].to_s
      msg = err["error_msg"].to_s
      cat = if msg =~ /Unknown (?:XSLT instruction|top-level XSLT element)/i
        "compile_pure_rejects_forward_compat_or_unknown_xsl_elem"
      elsif msg =~ /include|import|No such file/i
        "compile_pure_raises_include_import"
      elsif msg =~ /xpath|syntax/i
        "compile_pure_raises_xpath_syntax"
      elsif msg =~ /Undefined namespace prefix/i
        "compile_pure_raises_qname_ns_prefix"
      elsif msg =~ /missing required|must have/i
        "compile_pure_overstrict_attr_validation"
      elsif cls == "NoMethodError" || cls == "TypeError" || cls == "NameError"
        "compile_pure_raises_internal_#{cls}"
      else
        "compile_pure_raises_#{cls.empty? ? "error" : cls.gsub(/[^A-Za-z0-9_]/, "_")}"
      end
      [cat, "native compiled ok vs pure #{cls}: #{msg.gsub("\n", " | ")[0, 220]}"]
    else
      err = n_res["compile_error"] || {}
      msg = err["error_msg"].to_s
      cat = if msg =~ /recursion|attribute-set/i
        "compile_native_rejects_attr_set_recursion_pure_accepts"
      elsif msg =~ /redef|variable|param/i
        "compile_native_rejects_redefined_var_pure_accepts"
      elsif msg =~ /func:result|fallback/i
        "compile_native_rejects_invalid_func_result_pure_accepts"
      else
        "compile_native_rejects_invalid_xsl_pure_accepts"
      end
      [cat, "native #{err["error_class"]}: #{msg.gsub("\n", " | ")[0, 220]} vs pure compiled ok"]
    end
  end

  def classify_transform_failure(n_res, p_res)
    if n_res["transform_ok"] && !p_res["transform_ok"]
      err = p_res["transform_error"] || {}
      cls = err["error_class"].to_s
      msg = err["error_msg"].to_s
      cat = if msg =~ /Unregistered function|Unsupported extension element|unknown.*function|not implemented/i
        "transform_pure_missing_exslt_or_ext_function"
      elsif msg =~ /undefined method '_node_type'.*Namespace/i
        "transform_pure_namespace_node_NoMethodError"
      elsif msg =~ /requires a node-set/i
        "transform_pure_rtf_not_nodeset_error"
      elsif msg =~ /xsltFormatNumberConversion|format-number/i
        "transform_pure_format_number_error"
      elsif msg =~ /variable|param/i
        "transform_pure_raises_variable_or_param"
      elsif msg =~ /xpath|syntax|token|parse/i
        "transform_pure_raises_xpath_error"
      elsif msg =~ /encoding|incompatible character|invalid byte/i
        "transform_pure_raises_encoding"
      elsif msg =~ /recursion|depth|stack/i
        "transform_pure_raises_recursion_limit"
      elsif cls == "NoMethodError" || cls == "TypeError" || cls == "NameError" || cls == "ArgumentError"
        "transform_pure_raises_internal_#{cls}"
      else
        "transform_pure_raises_#{cls.empty? ? "error" : cls.gsub(/[^A-Za-z0-9_]/, "_")}"
      end
      [cat, "native transformed ok vs pure #{cls}: #{msg.gsub("\n", " | ")[0, 220]}"]
    else
      err = n_res["transform_error"] || {}
      msg = err["error_msg"].to_s
      has_msg = n_res.dig("output_meta", "has_xsl_message")
      cat = if msg =~ /Recursive definition|Recursion|depth|loop/i
        "transform_native_raises_recursion_pure_succeeds"
      elsif msg =~ /Unregistered function|failed to find extension/i
        "transform_native_raises_unregistered_ext_pure_succeeds"
      elsif msg =~ /I\/O|failed to load/i
        "transform_native_raises_io_error_pure_succeeds"
      elsif msg =~ /cannot write to result tree|xsl-number|runtime error:|compilation error:/i
        "transform_native_raises_runtime_err_pure_succeeds"
      elsif has_msg || msg =~ /Making portrait pages|last\(\) was/i
        "transform_native_raises_xsl_message_pure_succeeds"
      else
        "transform_native_raises_pure_succeeds"
      end
      [cat, "native #{err["error_class"]}: #{msg.gsub("\n", " | ")[0, 220]} vs pure succeeded (#{p_res["output_bytesize"]}B)"]
    end
  end

  def classify_output_failure(n_res, p_res)
    n_bytes, n_enc = decode_str(n_res["output"])
    p_bytes, p_enc = decode_str(p_res["output"])
    method = n_res.dig("output_meta", "method")
    effective_method = if method && !method.empty?
      method.downcase
    elsif n_bytes =~ /\A[ \t\r\n]*(?:<!DOCTYPE\s+html|<html\b)/in
      "html"
    else
      "xml"
    end

    if n_bytes == p_bytes && n_enc != p_enc
      return ["output_encoding_tag_only", str_diff_summary(n_res["output"], p_res["output"])]
    end

    if n_bytes.empty? && p_bytes =~ /\A<\?xml[^?]*\?>\r?\n?\z/n
      return ["output_empty_doc_emits_xmldecl", str_diff_summary(n_res["output"], p_res["output"])]
    end

    if n_bytes.empty? != p_bytes.empty?
      tag = n_bytes.empty? ? "output_native_empty_pure_nonempty" : "output_pure_empty_native_nonempty"
      return [tag, str_diff_summary(n_res["output"], p_res["output"])]
    end

    # Exact single trailing newline difference
    if n_bytes == "#{p_bytes}\n".b || p_bytes == "#{n_bytes}\n".b
      return ["output_trailing_newline_only", str_diff_summary(n_res["output"], p_res["output"])]
    end

    # Check if only generate-id() values differ
    n_noid = n_bytes.gsub(/\bid[a-zA-Z0-9_-]{1,20}\b/n, "idX".b)
    p_noid = p_bytes.gsub(/\bid[a-zA-Z0-9_-]{1,20}\b/n, "idX".b)
    if n_noid == p_noid
      return ["output_generate_id_format", str_diff_summary(n_res["output"], p_res["output"])]
    end

    # Check if whitespace/indentation-only difference
    if normalize_ws(n_bytes) == normalize_ws(p_bytes) ||
       (effective_method != "text" && normalize_markup_ws(n_bytes) == normalize_markup_ws(p_bytes))
      tag = case effective_method
      when "html" then "output_html_whitespace_or_indent"
      when "text" then "output_text_whitespace"
      else "output_xml_whitespace_or_indent"
      end
      return [tag, str_diff_summary(n_res["output"], p_res["output"])]
    end

    # Inspect the exact diff point
    min_len = [n_bytes.bytesize, p_bytes.bytesize].min
    idx = 0
    idx += 1 while idx < min_len && n_bytes.getbyte(idx) == p_bytes.getbyte(idx)
    n_after = n_bytes.byteslice(idx, 80).to_s
    p_after = p_bytes.byteslice(idx, 80).to_s
    n_near = n_bytes.byteslice([idx - 10, 0].max, 70).to_s
    p_near = p_bytes.byteslice([idx - 10, 0].max, 70).to_s

    # Check if difference lies inside the <?xml ...?> header itself
    n_decl_end = n_bytes.start_with?("<?xml") ? (n_bytes.index("?>") || 0) + 2 : 0
    p_decl_end = p_bytes.start_with?("<?xml") ? (p_bytes.index("?>") || 0) + 2 : 0
    in_xmldecl = (n_bytes.start_with?("<?xml") != p_bytes.start_with?("<?xml") && idx == 0) ||
                 (idx < [n_decl_end, p_decl_end].max)

    cat = if in_xmldecl
      "output_xmldecl_header"
    elsif n_after.start_with?("<meta", "\n<meta") || p_after.start_with?("<meta", "\n<meta") ||
          (effective_method == "html" && (n_near.include?("<meta ") || p_near.include?("<meta ")) &&
           n_bytes.gsub(/<meta\b[^>]*>\n?/in, "".b) != p_bytes)
      "output_html_meta_charset"
    elsif n_after.start_with?("<!DOCTYPE") || p_after.start_with?("<!DOCTYPE") || n_near.include?("<!DOCTYPE") || p_near.include?("<!DOCTYPE")
      "output_doctype"
    elsif n_near.include?("xmlns") || p_near.include?("xmlns")
      "output_namespace_decl_or_prefix"
    elsif (n_after.start_with?("/>") && p_after.start_with?("></")) || (p_after.start_with?("/>") && n_after.start_with?("></"))
      "output_empty_tag_format"
    elsif effective_method != "text" &&
          (n_near.include?("<![CDATA[") || p_near.include?("<![CDATA[") ||
           n_near.include?("&#") || p_near.include?("&#") ||
           n_near.include?("&amp;") || p_near.include?("&amp;") ||
           n_near.include?("&lt;") || p_near.include?("&lt;") ||
           n_near.include?("&gt;") || p_near.include?("&gt;") ||
           n_near.include?("&quot;") || p_near.include?("&quot;"))
      "output_escaping_or_cdata"
    elsif effective_method == "html"
      "output_content_diff_html"
    elsif effective_method == "text"
      "output_content_diff_text"
    else
      "output_content_diff_xml"
    end

    [cat, str_diff_summary(n_res["output"], p_res["output"])]
  end

  def compare_written_files(n_files, p_files)
    n_files ||= {}
    p_files ||= {}
    return [true, nil, nil] if n_files == p_files

    n_keys = n_files.keys.sort
    p_keys = p_files.keys.sort
    if n_keys != p_keys
      return [
        false,
        "output_multiple_written_files_missing",
        "written files native=#{n_keys.length} (#{n_keys.first(3).inspect}) vs pure=#{p_keys.length} (#{p_keys.first(3).inspect})",
      ]
    end

    n_keys.each do |k|
      next if n_files[k] == p_files[k]

      return [
        false,
        "output_multiple_written_file_diff",
        "written file #{k}: #{str_diff_summary(n_files[k], p_files[k])}",
      ]
    end
    [true, nil, nil]
  end
end

class LibxsltConformanceRunner
  def initialize(options)
    @options = options
    @libxslt_dir = resolve_libxslt_dir(options[:libxslt_dir])
    @suites = resolve_suites(options[:suites])
    @native = nil
    @pure = nil
    @results = {}
    @discovery = {
      "total_discovered" => 0,
      "skipped_c_only_suites" => [],
      "per_suite" => {},
    }
    @p0_issues = []
    @dbgen_tmpdir = nil
    @started_at = Time.now.utc
  end

  def run
    validate_corpus!
    ruby_bin = @options[:ruby]
    pure_jit = @options[:zjit] ? ["--zjit"] : []

    $stderr.puts("[init] Corpus: #{@libxslt_dir}")
    $stderr.puts("[init] Timeout: #{@options[:timeout]}s per case | Suites: #{@suites.length}")

    $stderr.puts("[init] Spawning native worker (#{ruby_bin})...")
    @native = PersistentWorker.new(ruby_bin: ruby_bin, jit_flags: [], mode: "native", timeout: @options[:timeout])
    $stderr.puts("[init] Native: Nokogiri #{@native.handshake["nokogiri_version"]} (libxml2 #{@native.handshake["libxml_version"]}, libxslt #{@native.handshake["libxslt_version"]})")

    $stderr.puts("[init] Spawning pure worker (#{ruby_bin} #{pure_jit.join(" ")})...")
    @pure = PersistentWorker.new(ruby_bin: ruby_bin, jit_flags: pure_jit, mode: "pure", timeout: @options[:timeout])
    $stderr.puts("[init] Pure:   Nokogiri #{@pure.handshake["nokogiri_version"]} (pure_ruby=#{@pure.handshake["pure_ruby"]}, #{@pure.handshake["ruby_description"]})")

    record_skipped_c_only_suites!

    @suites.each do |suite_id|
      cases, meta = discover_suite(suite_id)
      @discovery["per_suite"][suite_id] = meta
      @discovery["total_discovered"] += cases.length
      run_suite(suite_id, cases, meta)
    end

    elapsed = (Time.now.utc - @started_at).round(2)
    report = build_report(elapsed)

    if @options[:json]
      FileUtils.mkdir_p(File.dirname(@options[:json]))
      tmp = "#{@options[:json]}.tmp.#{Process.pid}"
      File.write(tmp, "#{JSON.pretty_generate(report)}\n")
      File.rename(tmp, @options[:json])
      $stderr.puts("[done] Wrote detailed JSON report to #{@options[:json]}")
    end

    print_summary(report)
  ensure
    @native&.close
    @pure&.close
    FileUtils.rm_rf(@dbgen_tmpdir) if @dbgen_tmpdir && Dir.exist?(@dbgen_tmpdir)
  end

  private

  def resolve_libxslt_dir(explicit)
    candidates = [
      explicit,
      ENV["LIBXSLT_DIR"],
      File.expand_path("../src/libxslt-v1.1.45", ROOT),
      File.expand_path("../src/libxslt", ROOT),
      File.expand_path("~/src/libxslt-v1.1.45"),
      File.expand_path("~/src/libxslt"),
    ].compact.reject(&:empty?)

    found = candidates.find { |d| Dir.exist?(File.join(d, "tests")) }
    return found if found

    raise "Could not locate GNOME libxslt tests/ directory. Pass --libxslt-dir=PATH or set LIBXSLT_DIR. Checked: #{candidates.join(", ")}"
  end

  def validate_corpus!
    tests_dir = File.join(@libxslt_dir, "tests")
    unless Dir.exist?(tests_dir)
      raise "Missing tests/ directory under #{@libxslt_dir}"
    end
  end

  def resolve_suites(spec)
    return ALL_SUITES.dup if spec.nil? || spec.empty? || spec == "all"

    out = []
    spec.split(",").map(&:strip).reject(&:empty?).each do |tok|
      if SUITE_ALIASES.key?(tok)
        out.concat(SUITE_ALIASES[tok])
      elsif ALL_SUITES.include?(tok)
        out << tok
      else
        raise OptionParser::InvalidArgument, "Unknown suite '#{tok}'. Valid: #{(ALL_SUITES + SUITE_ALIASES.keys).uniq.join(", ")}"
      end
    end
    out.uniq
  end

  def suite_group(suite_id)
    if CORE_SUITES.include?(suite_id)
      "core"
    elsif EXSLT_SUITES.include?(suite_id)
      "exslt"
    else
      "realworld"
    end
  end

  def record_skipped_c_only_suites!
    tests_dir = File.join(@libxslt_dir, "tests")
    if Dir.exist?(File.join(tests_dir, "plugins"))
      n = Dir.glob(File.join(tests_dir, "plugins", "*.xsl")).length
      @discovery["skipped_c_only_suites"] << "plugins (#{n} test: requires C shared library xmlsoft_org_xslt_testplugin.la)"
    end
    if Dir.exist?(File.join(tests_dir, "fuzz"))
      @discovery["skipped_c_only_suites"] << "fuzz (C libFuzzer harness sources, 0 .xsl tests)"
    end
  end

  def rel_to(base, path)
    prefix = base.end_with?("/") ? base : "#{base}/"
    path.start_with?(prefix) ? path.delete_prefix(prefix) : path
  end

  def discover_suite(suite_id)
    tests_dir = File.join(@libxslt_dir, "tests")

    if RUNTEST_SUITE_DIRS.key?(suite_id)
      sub = RUNTEST_SUITE_DIRS[suite_id]
      dir = File.join(tests_dir, sub)
      return [[], { "dir" => "tests/#{sub}", "discovered" => 0, "skipped_helper_xsl" => 0, "notes" => "missing dir" }] unless Dir.exist?(dir)

      xsls = Dir.glob(File.join(dir, "*.xsl")).sort
      cases = []
      skipped_xsl = []
      xsls.each do |xsl_path|
        xml_path = xsl_path.sub(/\.xsl\z/, ".xml")
        if File.file?(xml_path)
          cases << {
            name: rel_to(tests_dir, xsl_path),
            xsl_path: xsl_path,
            xml_path: xml_path,
            params: RUNTEST_DEFAULT_PARAMS,
          }
        else
          skipped_xsl << File.basename(xsl_path)
        end
      end

      notes = []
      if suite_id == "rec"
        stands = Dir.glob(File.join(dir, "stand*.xml")).sort.reject { |p| File.file?(p.sub(/\.xml\z/, ".xsl")) }
        notes << "skipped #{stands.length} standalone PI xml (#{stands.map { |f| File.basename(f) }.join(", ")}; C-only xsltLoadStylesheetPI)" unless stands.empty?
      elsif suite_id == "exslt_date" && skipped_xsl.include?("current.xsl")
        notes << "current.xsl skipped (no .xml pair; prints live wall-clock time)"
      end
      notes << "skipped #{skipped_xsl.length} helper/include .xsl without matching .xml" unless skipped_xsl.empty?

      meta = {
        "dir" => "tests/#{sub}",
        "discovered" => cases.length,
        "skipped_helper_xsl" => skipped_xsl.length,
        "notes" => notes.empty? ? nil : notes.join("; "),
      }
      return [cases, meta]
    end

    case suite_id
    when "xsltmark"
      discover_xsltmark(File.join(tests_dir, "XSLTMark"))
    when "multiple"
      dir = File.join(tests_dir, "multiple")
      xsl = File.join(dir, "dict.xsl")
      xml = File.join(dir, "dict.xml")
      cases = if File.file?(xsl) && File.file?(xml)
        [{
          name: "multiple/dict.xsl",
          xsl_path: xsl,
          xml_path: xml,
          params: [],
          create_out_dir: true,
          capture_written_files: true,
        }]
      else
        []
      end
      [cases, { "dir" => "tests/multiple", "discovered" => cases.length, "notes" => "runs in isolated scratch tmpdir with out/ subdir to capture <xt:document> output safely" }]
    when "xinclude"
      dir = File.join(tests_dir, "xinclude")
      xsl = File.join(dir, "e.xsl")
      xml = File.join(dir, "e.xml")
      cases = (File.file?(xsl) && File.file?(xml)) ? [{ name: "xinclude/e.xsl", xsl_path: xsl, xml_path: xml, params: [] }] : []
      [cases, { "dir" => "tests/xinclude", "discovered" => cases.length, "notes" => "normal transform matching xinclude/Makefile.am" }]
    when "xmlspec"
      dir = File.join(tests_dir, "xmlspec")
      xsl = File.join(dir, "REC-xml-2e.xsl")
      xml = File.join(dir, "REC-xml-20001006.xml")
      cases = if File.file?(xsl) && File.file?(xml)
        [
          { name: "xmlspec/REC-xml-2e.xsl [default]", xsl_path: xsl, xml_path: xml, params: [] },
          { name: "xmlspec/REC-xml-2e.xsl [show.diff.markup=1]", xsl_path: xsl, xml_path: xml, params: ["show.diff.markup", "1"] },
        ]
      else
        []
      end
      [cases, { "dir" => "tests/xmlspec", "discovered" => cases.length, "notes" => "default + show.diff.markup=1 matching xmlspec/Makefile.am" }]
    when "docbook"
      dir = File.join(tests_dir, "docbook")
      xml = File.join(dir, "test", "gdp-handbook.xml")
      cases = []
      if File.file?(xml)
        %w[html xhtml fo].each do |fmt|
          xsl = File.join(dir, fmt, "docbook.xsl")
          next unless File.file?(xsl)

          cases << {
            name: "docbook/#{fmt}/docbook.xsl + gdp-handbook.xml",
            xsl_path: xsl,
            xml_path: xml,
            params: [],
          }
        end
      end
      [cases, { "dir" => "tests/docbook", "discovered" => cases.length, "notes" => "single check-local target (gdp-handbook.xml x html/xhtml/fo) matching docbook/Makefile.am" }]
    else
      [[], { "dir" => nil, "discovered" => 0 }]
    end
  end

  def discover_xsltmark(dir)
    return [[], { "dir" => "tests/XSLTMark", "discovered" => 0, "notes" => "missing dir" }] unless Dir.exist?(dir)

    cases = []
    XSLTMARK_STATIC_CASES.each do |name, xsl_file, xml_file|
      xsl_path = File.join(dir, xsl_file)
      xml_path = File.join(dir, xml_file)
      next unless File.file?(xsl_path) && File.file?(xml_path)

      cases << {
        name: "XSLTMark/#{name} (#{xsl_file} + #{xml_file})",
        xsl_path: xsl_path,
        xml_path: xml_path,
        params: [],
      }
    end

    @dbgen_tmpdir ||= Dir.mktmpdir("nokogiri-xsltmark-db-")
    db_paths = {}
    [100, 1_000, 10_000].each do |sz|
      p = File.join(@dbgen_tmpdir, "db#{sz}.xml")
      File.binwrite(p, XsltMarkDbGen.generate(sz))
      db_paths[sz] = p
    end

    XSLTMARK_DBGEN_CASES.each do |name, xsl_file, sz|
      xsl_path = File.join(dir, xsl_file)
      next unless File.file?(xsl_path)

      cases << {
        name: "XSLTMark/#{name} (#{xsl_file} + db#{sz}.xml)",
        xsl_path: xsl_path,
        xml_path: db_paths[sz],
        params: [],
      }
    end

    meta = {
      "dir" => "tests/XSLTMark",
      "discovered" => cases.length,
      "static_cases" => XSLTMARK_STATIC_CASES.length,
      "dbgen_cases" => XSLTMARK_DBGEN_CASES.length,
      "notes" => "all 40 XSLTMark/Makefile.am cases (28 static + 12 deterministic pure-Ruby dbgen.pl fixtures)",
    }
    [cases, meta]
  end

  def make_suite_bucket(suite_id)
    {
      "suite" => suite_id,
      "group" => suite_group(suite_id),
      "total" => 0,
      "exact_parity" => 0,
      "bytes_parity" => 0,
      "compile_parity" => 0,
      "transform_parity" => 0,
      "serialize_parity" => 0,
      "whitespace_norm_parity" => 0,
      "crashes" => 0,
      "timeouts" => 0,
      "compile_mismatches" => 0,
      "transform_mismatches" => 0,
      "output_mismatches" => 0,
      "failures" => [],
    }
  end

  def run_suite(suite_id, cases, meta)
    bucket = make_suite_bucket(suite_id)
    $stderr.puts("[#{suite_id}] Discovered #{cases.length} pairs#{meta["notes"] ? " (#{meta["notes"]})" : ""}")

    cases.each_with_index do |tc, idx|
      req = {
        "op" => "xslt_case",
        "xsl_path" => tc[:xsl_path],
        "xml_path" => tc[:xml_path],
        "params" => tc[:params],
        "create_out_dir" => tc[:create_out_dir] ? true : false,
        "capture_written_files" => tc[:capture_written_files] ? true : false,
      }

      n_res = @native.call(req)
      p_res = @pure.call(req)

      bucket["total"] += 1
      evaluate_case(bucket, suite_id, tc, n_res, p_res)

      if ((idx + 1) % 50).zero? || idx + 1 == cases.length
        $stderr.puts("[#{suite_id}] #{idx + 1}/#{cases.length} (exact=#{bucket["exact_parity"]}, crash=#{bucket["crashes"]}, timeout=#{bucket["timeouts"]})")
      end
    end

    @results[suite_id] = bucket
  end

  def evaluate_case(bucket, suite_id, tc, n_res, p_res)
    label = tc[:name]

    # P0: worker crash / timeout / protocol error
    bad = []
    bad << "native_#{n_res["status"]}" if %w[crash timeout error].include?(n_res["status"])
    bad << "pure_#{p_res["status"]}" if %w[crash timeout error].include?(p_res["status"])

    unless bad.empty?
      is_crash = bad.any? { |b| b.end_with?("crash") }
      is_timeout = bad.any? { |b| b.end_with?("timeout") }
      bucket["crashes"] += 1 if is_crash
      bucket["timeouts"] += 1 if is_timeout
      detail = "native=#{n_res["status"]}(#{n_res["error_class"]}: #{n_res["error_msg"]}) pure=#{p_res["status"]}(#{p_res["error_class"]}: #{p_res["error_msg"]})"
      failure = {
        "case" => label,
        "suite" => suite_id,
        "stage" => "p0",
        "cluster" => "p0_#{bad.join("+")}",
        "detail" => detail,
      }
      bucket["failures"] << failure
      @p0_issues << failure if is_crash || is_timeout
      return
    end

    # Stage 1: Stylesheet compile
    compile_match = (n_res["compile_ok"] == p_res["compile_ok"])
    bucket["compile_parity"] += 1 if compile_match

    unless compile_match
      bucket["compile_mismatches"] += 1
      cluster, detail = XsltDiffHelpers.classify_compile_failure(n_res, p_res)
      bucket["failures"] << {
        "case" => label,
        "suite" => suite_id,
        "stage" => "compile",
        "cluster" => cluster,
        "detail" => detail,
      }
      return
    end

    unless n_res["compile_ok"]
      # Both cleanly rejected invalid stylesheet at compile time -> full parity
      bucket["transform_parity"] += 1
      bucket["serialize_parity"] += 1
      bucket["bytes_parity"] += 1
      bucket["whitespace_norm_parity"] += 1
      bucket["exact_parity"] += 1
      return
    end

    # Stage 2: Transform
    transform_match = (n_res["transform_ok"] == p_res["transform_ok"])
    bucket["transform_parity"] += 1 if transform_match

    unless transform_match
      bucket["transform_mismatches"] += 1
      cluster, detail = XsltDiffHelpers.classify_transform_failure(n_res, p_res)
      bucket["failures"] << {
        "case" => label,
        "suite" => suite_id,
        "stage" => "transform",
        "cluster" => cluster,
        "detail" => detail,
      }
      return
    end

    unless n_res["transform_ok"]
      # Both raised a runtime transform error -> full parity
      bucket["serialize_parity"] += 1
      bucket["bytes_parity"] += 1
      bucket["whitespace_norm_parity"] += 1
      bucket["exact_parity"] += 1
      return
    end

    # Stage 3: Serialize
    serialize_match = (n_res["serialize_ok"] == p_res["serialize_ok"])
    bucket["serialize_parity"] += 1 if serialize_match

    unless serialize_match
      bucket["output_mismatches"] += 1
      tag = n_res["serialize_ok"] ? "serialize_pure_raises" : "serialize_native_raises"
      n_e = n_res["serialize_error"]
      p_e = p_res["serialize_error"]
      detail = "native=#{n_res["serialize_ok"]}(#{n_e&.dig("error_class")}: #{n_e&.dig("error_msg")}) vs pure=#{p_res["serialize_ok"]}(#{p_e&.dig("error_class")}: #{p_e&.dig("error_msg")})"
      bucket["failures"] << {
        "case" => label,
        "suite" => suite_id,
        "stage" => "serialize",
        "cluster" => tag,
        "detail" => detail,
      }
      return
    end

    unless n_res["serialize_ok"]
      bucket["bytes_parity"] += 1
      bucket["whitespace_norm_parity"] += 1
      bucket["exact_parity"] += 1
      return
    end

    # Compare output bytes, encoding, and optional written secondary files
    n_bytes, _n_enc = XsltDiffHelpers.decode_str(n_res["output"])
    p_bytes, _p_enc = XsltDiffHelpers.decode_str(p_res["output"])

    bytes_match = (n_bytes == p_bytes)
    exact_out_match = (n_res["output"] == p_res["output"])
    method = n_res.dig("output_meta", "method").to_s.downcase
    ws_match = bytes_match ||
               (XsltDiffHelpers.normalize_ws(n_bytes) == XsltDiffHelpers.normalize_ws(p_bytes)) ||
               (method != "text" && XsltDiffHelpers.normalize_markup_ws(n_bytes) == XsltDiffHelpers.normalize_markup_ws(p_bytes))

    written_ok = true
    written_cluster = nil
    written_detail = nil
    if tc[:capture_written_files]
      written_ok, written_cluster, written_detail = XsltDiffHelpers.compare_written_files(
        n_res["written_files"],
        p_res["written_files"]
      )
    end

    bucket["bytes_parity"] += 1 if bytes_match && written_ok
    bucket["whitespace_norm_parity"] += 1 if ws_match && written_ok

    if exact_out_match && written_ok
      bucket["exact_parity"] += 1
    else
      bucket["output_mismatches"] += 1
      if !exact_out_match
        cluster, detail = XsltDiffHelpers.classify_output_failure(n_res, p_res)
      else
        cluster = written_cluster
        detail = written_detail
      end
      bucket["failures"] << {
        "case" => label,
        "suite" => suite_id,
        "stage" => "output",
        "cluster" => cluster,
        "bytes_match" => bytes_match,
        "ws_norm_match" => ws_match,
        "output_method" => n_res.dig("output_meta", "method"),
        "native_encoding" => n_res["output_encoding"],
        "pure_encoding" => p_res["output_encoding"],
        "detail" => detail,
      }
    end
  end

  def summarize_clusters(failures, max_examples: 5)
    grouped = failures.group_by { |f| f["cluster"] }
    grouped.sort_by { |k, list| [-list.length, k] }.map do |cluster, list|
      {
        "cluster" => cluster,
        "count" => list.length,
        "suites" => list.map { |f| f["suite"] }.uniq.sort,
        "examples" => list.first(max_examples).map { |f| { "case" => f["case"], "detail" => f["detail"] } },
      }
    end
  end

  def pct(num, den)
    return 0.0 if den.nil? || den <= 0

    ((num.to_f / den) * 100.0).round(2)
  end

  def pct_str(num, den)
    return "n/a" if den.nil? || den <= 0

    format("%.2f%%", (num.to_f / den) * 100.0)
  end

  def build_report(elapsed_s)
    suites_out = {}
    all_failures = []

    totals = {
      "total" => 0,
      "exact_parity" => 0,
      "bytes_parity" => 0,
      "compile_parity" => 0,
      "transform_parity" => 0,
      "serialize_parity" => 0,
      "whitespace_norm_parity" => 0,
      "crashes" => 0,
      "timeouts" => 0,
      "compile_mismatches" => 0,
      "transform_mismatches" => 0,
      "output_mismatches" => 0,
    }

    @results.each do |suite_id, b|
      all_failures.concat(b["failures"])
      totals.each_key { |k| totals[k] += b[k].to_i }

      suites_out[suite_id] = b.merge(
        "parity_pct" => pct(b["exact_parity"], b["total"]),
        "bytes_parity_pct" => pct(b["bytes_parity"], b["total"]),
        "clusters" => summarize_clusters(b["failures"], max_examples: 5)
      )
    end

    summary = totals.merge(
      "parity_pct" => pct(totals["exact_parity"], totals["total"]),
      "bytes_parity_pct" => pct(totals["bytes_parity"], totals["total"]),
      "compile_parity_pct" => pct(totals["compile_parity"], totals["total"]),
      "transform_parity_pct" => pct(totals["transform_parity"], totals["total"]),
      "whitespace_norm_parity_pct" => pct(totals["whitespace_norm_parity"], totals["total"])
    )

    {
      "generated_at" => Time.now.utc.iso8601,
      "elapsed_seconds" => elapsed_s,
      "corpus" => "libxslt-v1.1.45",
      "corpus_dir" => @libxslt_dir,
      "timeout_seconds" => @options[:timeout],
      "native_worker" => @native.handshake.merge("respawns" => @native.respawns),
      "pure_worker" => @pure.handshake.merge("respawns" => @pure.respawns),
      "discovery" => @discovery,
      "summary" => summary,
      "p0_issues" => @p0_issues,
      "overall_clusters" => summarize_clusters(all_failures, max_examples: @options[:max_examples]),
      "suites" => suites_out,
    }
  end

  def print_summary(report)
    s = report["summary"]
    puts "=" * 104
    puts "GNOME libxslt v1.1.45 Official XSLT 1.0 + EXSLT Differential Conformance Baseline"
    puts "Native: Nokogiri #{report.dig("native_worker", "nokogiri_version")} (libxml2 #{report.dig("native_worker", "libxml_version")}, libxslt #{report.dig("native_worker", "libxslt_version")})"
    puts "Pure:   Nokogiri #{report.dig("pure_worker", "nokogiri_version")} (#{report.dig("pure_worker", "ruby_description")})"
    puts "Elapsed: #{report["elapsed_seconds"]}s | Timeout: #{report["timeout_seconds"]}s | Native respawns: #{report.dig("native_worker", "respawns")} | Pure respawns: #{report.dig("pure_worker", "respawns")}"
    puts "=" * 104
    puts
    unless report.dig("discovery", "skipped_c_only_suites").empty?
      puts "Skipped C-only suites: #{report.dig("discovery", "skipped_c_only_suites").join(" | ")}"
      puts
    end

    puts format("%-18s %-9s %5s %15s %15s %8s %8s %7s %7s %7s",
                "Suite", "Group", "Total", "Exact Parity", "Bytes Parity", "Compile", "Xform", "Crash/T", "Comp!", "Out!")
    puts "-" * 104

    report["suites"].each do |id, b|
      ct = b["crashes"].to_i + b["timeouts"].to_i
      puts format(
        "%-18s %-9s %5d %5d (%6s) %5d (%6s) %7s %7s %7d %7d %7d",
        id,
        b["group"],
        b["total"],
        b["exact_parity"],
        pct_str(b["exact_parity"], b["total"]),
        b["bytes_parity"],
        pct_str(b["bytes_parity"], b["total"]),
        "#{b["compile_parity"]}/#{b["total"]}",
        "#{b["transform_parity"]}/#{b["total"]}",
        ct,
        b["compile_mismatches"],
        b["output_mismatches"]
      )
    end
    puts "-" * 104
    puts format(
      "%-18s %-9s %5d %5d (%6s) %5d (%6s) %7s %7s %7d %7d %7d",
      "TOTAL",
      "all",
      s["total"],
      s["exact_parity"],
      pct_str(s["exact_parity"], s["total"]),
      s["bytes_parity"],
      pct_str(s["bytes_parity"], s["total"]),
      "#{s["compile_parity"]}/#{s["total"]}",
      "#{s["transform_parity"]}/#{s["total"]}",
      s["crashes"] + s["timeouts"],
      s["compile_mismatches"],
      s["output_mismatches"]
    )
    puts
    puts "Stage breakdown: compile=#{s["compile_parity"]}/#{s["total"]} (#{pct_str(s["compile_parity"], s["total"])}), " \
         "transform=#{s["transform_parity"]}/#{s["total"]} (#{pct_str(s["transform_parity"], s["total"])}), " \
         "bytes=#{s["bytes_parity"]}/#{s["total"]} (#{pct_str(s["bytes_parity"], s["total"])}), " \
         "exact(bytes+enc)=#{s["exact_parity"]}/#{s["total"]} (#{pct_str(s["exact_parity"], s["total"])}), " \
         "ws-norm=#{s["whitespace_norm_parity"]}/#{s["total"]} (#{pct_str(s["whitespace_norm_parity"], s["total"])})"
    puts "P0 Crashes: #{s["crashes"]} | P0 Timeouts: #{s["timeouts"]}"

    unless report["p0_issues"].empty?
      puts
      puts "P0 Crashes & Timeouts (#{report["p0_issues"].length}):"
      report["p0_issues"].each do |p0|
        puts "  - [#{p0["cluster"]}] #{p0["case"]}: #{p0["detail"]}"
      end
    end

    puts
    puts "Top Categorized Failure Buckets Overall (#{s["total"] - s["exact_parity"]} total failures / #{s["total"]} cases):"
    report["overall_clusters"].first(15).each_with_index do |cl, i|
      puts format("  %2d. [%3d] %-52s (suites: %s)", i + 1, cl["count"], cl["cluster"], cl["suites"].join(", "))
      cl["examples"].first(@options[:max_examples]).each do |ex|
        puts "        e.g. #{ex["case"]}: #{ex["detail"].to_s[0, 180]}"
      end
    end
  end
end

options = {
  libxslt_dir: ENV["LIBXSLT_DIR"],
  suites: "all",
  json: nil,
  ruby: DEFAULT_RUBY,
  zjit: true,
  timeout: 5.0,
  max_examples: 3,
}

OptionParser.new do |opts|
  opts.banner = "Usage: ruby scripts/run_libxslt_conformance.rb [options]"
  opts.on("--libxslt-dir=PATH", String, "Path to cloned GNOME libxslt repository (default: LIBXSLT_DIR or ../src/libxslt-v1.1.45)") { |v| options[:libxslt_dir] = v }
  opts.on("--suites=LIST", String, "Comma-separated suites or alias (all, core, exslt, realworld)") { |v| options[:suites] = v }
  opts.on("--json=PATH", String, "Write detailed JSON results to PATH") { |v| options[:json] = v }
  opts.on("--ruby=PATH", String, "Ruby binary for worker processes (default: #{DEFAULT_RUBY})") { |v| options[:ruby] = v }
  opts.on("--no-zjit", "Run pure-Ruby worker without --zjit") { options[:zjit] = false }
  opts.on("--timeout=SEC", Float, "Per-case timeout in seconds (default: #{options[:timeout]})") { |v| options[:timeout] = v }
  opts.on("--max-examples=N", Integer, "Reproducer examples per failure bucket (default: #{options[:max_examples]})") { |v| options[:max_examples] = v }
end.parse!

LibxsltConformanceRunner.new(options).run
