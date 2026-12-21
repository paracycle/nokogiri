#!/usr/bin/env ruby
# frozen_string_literal: true

# Standalone, portable differential conformance runner comparing Pure-Ruby
# Nokogiri (--zjit) against Native Nokogiri (libxml2 / libxslt) across
# GNOME libxml2's full parser & subsystem test corpus and the official W3C
# XML 1.0 Conformance Test Suite (xmlconf).
#
# 100% portable: zero hardcoded user/machine paths.
#
# Usage:
#   ruby scripts/run_libxml2_conformance.rb \
#     --libxml2-dir=/path/to/libxml2 \
#     --xmlconf-dir=/path/to/xmlconf \
#     --suites=all \
#     --json=/tmp/libxml2_conformance_baseline.json

require "base64"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "rbconfig"
require "time"

ROOT = File.expand_path("..", __dir__)
PURE_LIB = File.join(ROOT, "lib")
WORKER_SCRIPT = File.join(__dir__, "libxml2_conformance_worker.rb")
DEFAULT_RUBY = ENV.fetch("RUBY_HEAD", RbConfig.ruby)

ALL_SUITES = %w[
  core_xml
  core_xml_noent
  xml_errors
  dtd_validation
  html4
  sax_parser
  sax_push
  xml_reader
  xpath
  c14n
  xinclude
  xsd
  relaxng
  xmlconf
].freeze

SUITE_ALIASES = {
  "all" => ALL_SUITES,
  "streaming" => %w[sax_parser sax_push xml_reader],
  "subsystems" => %w[xpath c14n xinclude xsd relaxng],
  "xml" => %w[core_xml core_xml_noent xml_errors dtd_validation],
}.freeze

class PersistentWorker
  attr_reader :mode, :handshake, :respawns

  def initialize(ruby_bin:, jit_flags:, mode:, timeout: 10.0, extra_env: {})
    @ruby_bin = ruby_bin
    @jit_flags = jit_flags
    @mode = mode
    @timeout = timeout
    @extra_env = extra_env.dup
    @stdin = nil
    @stdout = nil
    @stderr = nil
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
    drain_stderr

    @stdin.puts(JSON.generate(req))

    ready = IO.select([@stdout], nil, nil, timeout)
    unless ready
      err = drain_stderr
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
      err = drain_stderr
      status_code = @wait_thr ? @wait_thr.value.exitstatus : nil
      kill_worker!
      return {
        "status" => "crash",
        "error_class" => "WorkerCrash",
        "error_msg" => "Worker #{@mode} crashed (exit=#{status_code.inspect})",
        "stderr" => err,
      }
    end

    JSON.parse(line)
  rescue IOError, Errno::EPIPE, Errno::ECONNRESET, JSON::ParserError => e
    err = drain_stderr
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

    ready = IO.select([@stdout], nil, nil, 20.0)
    unless ready
      err = drain_stderr
      kill_worker!
      return "timed out during startup. stderr=#{err}"
    end

    line = @stdout.gets
    unless line
      err = drain_stderr
      kill_worker!
      return "exited during startup. stderr=#{err}"
    end

    @handshake = JSON.parse(line)
    unless @handshake["ready"]
      err = drain_stderr
      kill_worker!
      return "bad handshake #{line.inspect} stderr=#{err}"
    end
    nil
  rescue StandardError => e
    err = drain_stderr
    kill_worker!
    "#{e.class}: #{e.message} stderr=#{err}"
  end

  def drain_stderr
    return "" unless @stderr && !@stderr.closed?

    buf = +""
    while IO.select([@stderr], nil, nil, 0.005)
      chunk = @stderr.read_nonblock(4096, exception: false)
      break if chunk.nil? || chunk == :wait_readable

      buf << chunk
      break if buf.bytesize >= 4096
    end
    buf.strip
  rescue StandardError
    ""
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
    @stdin = @stdout = @stderr = @wait_thr = nil
  end
end

module DiffHelpers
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

  def first_diff_path(a, b, path = [])
    return nil if a == b

    if a.class != b.class
      return [path, "class #{a.class} vs #{b.class}", a, b]
    end

    case a
    when Array
      min_len = [a.length, b.length].min
      min_len.times do |i|
        next if a[i] == b[i]
        return first_diff_path(a[i], b[i], path + [i])
      end
      [path, "length #{a.length} vs #{b.length}", a[min_len], b[min_len]]
    when Hash
      keys = (a.keys | b.keys)
      keys.each do |k|
        return [path + [k], "missing in pure", a[k], nil] unless b.key?(k)
        return [path + [k], "missing in native", nil, b[k]] unless a.key?(k)
        next if a[k] == b[k]
        return first_diff_path(a[k], b[k], path + [k])
      end
      [path, "hash diff", a, b]
    else
      [path, "value diff", a, b]
    end
  end

  def str_diff_summary(a, b)
    a_bytes, a_enc = decode_str(a)
    b_bytes, b_enc = decode_str(b)
    if a_bytes == b_bytes && a_enc != b_enc
      return "encoding_only: native=#{a_enc} vs pure=#{b_enc} (#{a_bytes.bytesize}B)"
    end

    min_len = [a_bytes.bytesize, b_bytes.bytesize].min
    idx = 0
    idx += 1 while idx < min_len && a_bytes.getbyte(idx) == b_bytes.getbyte(idx)
    ctx_start = [idx - 20, 0].max
    a_snip = a_bytes.byteslice(ctx_start, 80).inspect
    b_snip = b_bytes.byteslice(ctx_start, 80).inspect
    "byte@#{idx} (len #{a_bytes.bytesize} vs #{b_bytes.bytesize}, enc #{a_enc} vs #{b_enc}): native=#{a_snip} vs pure=#{b_snip}"
  end

  def dom_diff_category(a_dom, b_dom)
    dp = first_diff_path(a_dom, b_dom)
    return ["dom_diff", "DOM diff"] unless dp

    path, reason, av, bv = dp
    detail = "DOM@#{path.inspect}: #{reason} (native=#{av.inspect[0, 100]} vs pure=#{bv.inspect[0, 100]})"

    # Walk the DOM along path to classify what field differed
    node_a = a_dom
    node_b = b_dom
    last_elem_field = nil
    path.each_with_index do |seg, i|
      break unless node_a.is_a?(Array) && node_b.is_a?(Array) && seg.is_a?(Integer)
      if node_a[0] == 1 && node_b[0] == 1 # ELEMENT_NODE: [1, name, ns_p, ns_h, ns_defs, attrs, children]
        case seg
        when 1 then last_elem_field = "elem_name"
        when 2, 3 then last_elem_field = "elem_ns"
        when 4 then last_elem_field = "ns_defs"
        when 5 then last_elem_field = "attrs"
        when 6 then last_elem_field = "children"
        end
      elsif node_a[0] == 14 || node_b[0] == 14 # DTD_NODE
        last_elem_field = "dtd"
      elsif node_a[0] == 3 || node_b[0] == 3 # TEXT_NODE
        last_elem_field = "text_content"
      elsif node_a[0] == 4 || node_b[0] == 4 # CDATA_NODE
        last_elem_field = "cdata_content"
      elsif node_a[0] == 8 || node_b[0] == 8 # COMMENT_NODE
        last_elem_field = "comment_content"
      elsif node_a[0] == 7 || node_b[0] == 7 # PI_NODE
        last_elem_field = "pi"
      elsif node_a[0] == 5 || node_b[0] == 5 # ENTITY_REF_NODE
        last_elem_field = "entity_ref"
      end
      break if i == path.length - 1
      node_a = node_a[seg]
      node_b = node_b[seg]
    end

    cat = if reason.start_with?("length") && (last_elem_field == "children" || path.empty? || path.last == 2)
      # Check if missing/extra DTD, comment, text, entity_ref, or element
      extra = av || bv
      node_t = extra.is_a?(Array) ? extra[0] : nil
      case node_t
      when 1 then "dom_child_count_element"
      when 3 then "dom_child_count_text"
      when 4 then "dom_child_count_cdata"
      when 5 then "dom_child_count_entity_ref"
      when 7 then "dom_child_count_pi"
      when 8 then "dom_child_count_comment"
      when 14 then "dom_child_count_dtd"
      else "dom_child_count"
      end
    elsif path.last == 0 && av.is_a?(Integer) && bv.is_a?(Integer)
      "dom_node_type_#{av}_vs_#{bv}"
    elsif last_elem_field
      "dom_#{last_elem_field}"
    else
      "dom_other"
    end

    [cat, detail]
  end

  def ser_diff_category(a, b)
    a_bytes, a_enc = decode_str(a)
    b_bytes, b_enc = decode_str(b)
    return "ser_encoding_tag_#{a_enc}_vs_#{b_enc}" if a_bytes == b_bytes && a_enc != b_enc

    # Look at where the first difference occurs
    min_len = [a_bytes.bytesize, b_bytes.bytesize].min
    idx = 0
    idx += 1 while idx < min_len && a_bytes.getbyte(idx) == b_bytes.getbyte(idx)
    a_ctx = a_bytes.byteslice([idx - 15, 0].max, 60).to_s
    b_ctx = b_bytes.byteslice([idx - 15, 0].max, 60).to_s

    if idx == 0 && a_enc == "UTF-16" && b_enc == "UTF-16" &&
       ((a_bytes.start_with?("\xFF\xFE".b) && b_bytes.start_with?("\xFE\xFF".b)) ||
        (a_bytes.start_with?("\xFE\xFF".b) && b_bytes.start_with?("\xFF\xFE".b)))
      "ser_utf16_bom_endianness"
    elsif idx < 120 && (a_ctx.include?("standalone=") || b_ctx.include?("standalone=") ||
          a_ctx.include?("s\x00t\x00a\x00n\x00d\x00a\x00l\x00o\x00n\x00e\x00=".b) ||
          a_ctx.include?("\x00s\x00t\x00a\x00n\x00d\x00a\x00l\x00o\x00n\x00e\x00=".b))
      "ser_xmldecl_standalone"
    elsif idx < 80 && (a_bytes.start_with?("<?xml") || b_bytes.start_with?("<?xml")) && (a_ctx.include?("<?xml") || b_ctx.include?("<?xml") || a_ctx.include?("encoding=") || b_ctx.include?("encoding="))
      "ser_xmldecl_or_encoding"
    elsif a_ctx.include?("<!DOCTYPE") || b_ctx.include?("<!DOCTYPE") || a_ctx.include?("<!ENTITY") || b_ctx.include?("<!ENTITY") || a_ctx.include?("<!ELEMENT") || b_ctx.include?("<!ELEMENT") || a_ctx.include?("<!ATTLIST") || b_ctx.include?("<!ATTLIST")
      "ser_doctype_or_dtd"
    elsif a_ctx.include?("&#") || b_ctx.include?("&#") || a_ctx.include?("&amp;") || b_ctx.include?("&amp;") || a_ctx.include?("&lt;") || b_ctx.include?("&lt;") || a_ctx.include?("&gt;") || b_ctx.include?("&gt;") || a_ctx.include?("&quot;") || b_ctx.include?("&quot;")
      "ser_entity_or_charref_escaping"
    elsif a_ctx.include?("xmlns") || b_ctx.include?("xmlns")
      "ser_namespace_serialization"
    elsif a_ctx.include?("/>") || b_ctx.include?("/>")
      "ser_empty_tag_format"
    elsif a_ctx.include?("<meta") || b_ctx.include?("<meta")
      "ser_html_meta_charset"
    elsif a_ctx.include?("<![CDATA[") || b_ctx.include?("<![CDATA[")
      "ser_cdata"
    else
      "ser_body_diff"
    end
  end
end

class ConformanceRunner
  def initialize(options)
    @options = options
    @libxml2_dir = options[:libxml2_dir]
    @xmlconf_dir = resolve_xmlconf_dir(options[:xmlconf_dir])
    @suites = resolve_suites(options[:suites])
    @native = nil
    @pure = nil
    @results = {}
    @started_at = Time.now.utc
  end

  def run
    ruby_bin = @options[:ruby]
    pure_jit = @options[:zjit] ? ["--zjit"] : []

    $stderr.puts("[init] Spawning native worker (#{ruby_bin})...")
    @native = PersistentWorker.new(ruby_bin: ruby_bin, jit_flags: [], mode: "native", timeout: @options[:timeout])
    $stderr.puts("[init] Native: Nokogiri #{@native.handshake["nokogiri_version"]} (libxml2 #{@native.handshake["libxml_version"]}, libxslt #{@native.handshake["libxslt_version"]})")

    $stderr.puts("[init] Spawning pure worker (#{ruby_bin} #{pure_jit.join(" ")})...")
    @pure = PersistentWorker.new(ruby_bin: ruby_bin, jit_flags: pure_jit, mode: "pure", timeout: @options[:timeout])
    $stderr.puts("[init] Pure:   Nokogiri #{@pure.handshake["nokogiri_version"]} (pure_ruby=#{@pure.handshake["pure_ruby"]}, #{@pure.handshake["ruby_description"]})")

    run_core_xml_suites if @suites.include?("core_xml") || @suites.include?("core_xml_noent")
    run_xml_errors if @suites.include?("xml_errors")
    run_dtd_validation if @suites.include?("dtd_validation")
    run_html4 if @suites.include?("html4")
    run_streaming_suites if (@suites & %w[sax_parser sax_push xml_reader]).any?
    run_xpath if @suites.include?("xpath")
    run_c14n if @suites.include?("c14n")
    run_xinclude if @suites.include?("xinclude")
    run_xsd if @suites.include?("xsd")
    run_relaxng if @suites.include?("relaxng")
    run_xmlconf if @suites.include?("xmlconf")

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
  end

  private

  def resolve_xmlconf_dir(dir)
    return nil if dir.nil? || dir.empty?
    return dir if File.exist?(File.join(dir, "xmlconf.xml"))
    nested = File.join(dir, "xmlconf")
    return nested if File.exist?(File.join(nested, "xmlconf.xml"))
    dir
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

  def require_libxml2!(suite_name)
    if @libxml2_dir.nil? || !Dir.exist?(File.join(@libxml2_dir, "test"))
      $stderr.puts("[skip] #{suite_name}: --libxml2-dir not provided or missing test/ directory")
      return false
    end
    true
  end

  def rel_to(base, path)
    prefix = base.end_with?("/") ? base : "#{base}/"
    path.start_with?(prefix) ? path.delete_prefix(prefix) : path
  end

  def regular_files_in(dir, exclude_exts: [])
    return [] unless Dir.exist?(dir)
    Dir.children(dir).sort.filter_map do |name|
      full = File.join(dir, name)
      next unless File.file?(full)
      next if exclude_exts.any? { |ext| name.end_with?(ext) }
      full
    end
  end

  def make_suite_bucket(name, extra = {})
    {
      "suite" => name,
      "total" => 0,
      "exact_parity" => 0,
      "crashes" => 0,
      "timeouts" => 0,
      "wf_or_valid_mismatches" => 0,
      "dom_or_value_mismatches" => 0,
      "ser_mismatches" => 0,
      "failures" => [],
    }.merge(extra)
  end

  def record_crash_or_timeout(bucket, label, native_res, pure_res, meta = {})
    bad = []
    if %w[crash timeout].include?(native_res["status"])
      bad << "native_#{native_res["status"]}"
    end
    if %w[crash timeout].include?(pure_res["status"])
      bad << "pure_#{pure_res["status"]}"
    end
    return false if bad.empty?

    bucket["crashes"] += 1 if bad.any? { |b| b.end_with?("crash") }
    bucket["timeouts"] += 1 if bad.any? { |b| b.end_with?("timeout") }
    bucket["failures"] << {
      "case" => label,
      "cluster" => bad.join("+"),
      "detail" => "native=#{native_res["status"]}(#{native_res["error_msg"]}) pure=#{pure_res["status"]}(#{pure_res["error_msg"]})",
    }.merge(meta)
    true
  end

  def log_progress(name, done, total)
    $stderr.puts("[#{name}] #{done}/#{total}") if (done % 100).zero? || done == total
  end

  # --- Suite 1: Core XML (default + strict, and NOENT) ---
  def run_core_xml_suites
    return unless require_libxml2!("core_xml")

    test_dir = File.join(@libxml2_dir, "test")
    files = []
    files.concat(regular_files_in(test_dir))
    files.concat(regular_files_in(File.join(test_dir, "XML"))) if Dir.exist?(File.join(test_dir, "XML"))
    files.concat(regular_files_in(File.join(test_dir, "namespaces")))
    files.concat(regular_files_in(File.join(test_dir, "SVG")))

    want_core = @suites.include?("core_xml")
    want_noent = @suites.include?("core_xml_noent")

    core_b = make_suite_bucket("core_xml", "strict_wf_parity" => 0, "recover_dom_parity" => 0, "recover_ser_parity" => 0)
    noent_b = make_suite_bucket("core_xml_noent", "noent_dom_parity" => 0, "noent_ser_parity" => 0)

    $stderr.puts("[core_xml] Running #{files.length} files (strict + recover#{want_noent ? " + noent" : ""})...")

    files.each_with_index do |path, idx|
      rel = rel_to(@libxml2_dir, path)
      req = { "op" => "xml_parse", "path" => path, "run_noent" => want_noent }
      n_res = @native.call(req)
      p_res = @pure.call(req)

      if want_core
        core_b["total"] += 1
        unless record_crash_or_timeout(core_b, rel, n_res, p_res)
          ns = n_res["strict"]
          ps = p_res["strict"]
          nr = n_res["recover"]
          pr = p_res["recover"]

          # Strict WF agreement: both raise or both accept AND same non-warning error presence
          n_strict_ok = ns["status"] == "ok" && ns["non_warning_error_count"].to_i == 0
          p_strict_ok = ps["status"] == "ok" && ps["non_warning_error_count"].to_i == 0
          n_raised = ns["status"] != "ok"
          p_raised = ps["status"] != "ok"
          strict_match = (n_raised == p_raised) && (n_strict_ok == p_strict_ok)

          dom_match = (nr["status"] == pr["status"]) && (nr["status"] != "ok" || nr["dom"] == pr["dom"])
          ser_match = (nr["status"] == pr["status"]) && (nr["status"] != "ok" || nr["serialized"] == pr["serialized"])

          core_b["strict_wf_parity"] += 1 if strict_match
          core_b["recover_dom_parity"] += 1 if dom_match
          core_b["recover_ser_parity"] += 1 if ser_match

          if strict_match && dom_match && ser_match
            core_b["exact_parity"] += 1
          else
            core_b["wf_or_valid_mismatches"] += 1 unless strict_match
            core_b["dom_or_value_mismatches"] += 1 unless dom_match
            core_b["ser_mismatches"] += 1 unless ser_match

            cluster, detail = classify_xml_failure(ns, ps, nr, pr, strict_match, dom_match, ser_match)
            core_b["failures"] << {
              "case" => rel,
              "cluster" => cluster,
              "strict_match" => strict_match,
              "dom_match" => dom_match,
              "ser_match" => ser_match,
              "detail" => detail,
            }
          end
        end
      end

      if want_noent
        noent_b["total"] += 1
        unless record_crash_or_timeout(noent_b, rel, n_res, p_res)
          nn = n_res["noent"]
          pn = p_res["noent"]
          dom_match = (nn["status"] == pn["status"]) && (nn["status"] != "ok" || nn["dom"] == pn["dom"])
          ser_match = (nn["status"] == pn["status"]) && (nn["status"] != "ok" || nn["serialized"] == pn["serialized"])
          noent_b["noent_dom_parity"] += 1 if dom_match
          noent_b["noent_ser_parity"] += 1 if ser_match
          if dom_match && ser_match
            noent_b["exact_parity"] += 1
          else
            noent_b["dom_or_value_mismatches"] += 1 unless dom_match
            noent_b["ser_mismatches"] += 1 unless ser_match
            cluster, detail = classify_dom_ser_failure("noent", nn, pn, dom_match, ser_match)
            noent_b["failures"] << {
              "case" => rel,
              "cluster" => cluster,
              "dom_match" => dom_match,
              "ser_match" => ser_match,
              "detail" => detail,
            }
          end
        end
      end

      log_progress("core_xml", idx + 1, files.length)
    end

    @results["core_xml"] = core_b if want_core
    @results["core_xml_noent"] = noent_b if want_noent
  end

  def classify_xml_failure(ns, ps, nr, pr, strict_match, dom_match, ser_match)
    if !strict_match
      n_st = strict_state_tag(ns)
      p_st = strict_state_tag(ps)
      n_msg = ns["status"] == "ok" ? (ns["errors"]&.first&.dig("message") || "ok") : "#{ns["error_class"]}: #{ns["error_msg"]}"
      p_msg = ps["status"] == "ok" ? (ps["errors"]&.first&.dig("message") || "ok") : "#{ps["error_class"]}: #{ps["error_msg"]}"
      return ["strict_#{n_st}_vs_#{p_st}", "strict native=#{n_st}(#{n_msg.to_s[0, 120]}) vs pure=#{p_st}(#{p_msg.to_s[0, 120]})"]
    end

    classify_dom_ser_failure("recover", nr, pr, dom_match, ser_match)
  end

  def strict_state_tag(st)
    if st["status"] != "ok"
      "raise"
    elsif st["non_warning_error_count"].to_i > 0
      "ok_with_errs"
    else
      "ok_clean"
    end
  end

  def classify_dom_ser_failure(prefix, nr, pr, dom_match, ser_match)
    if nr["status"] != pr["status"]
      return ["#{prefix}_exc_native_#{nr["status"]}_vs_pure_#{pr["status"]}",
              "native=#{nr["status"]}(#{nr["error_class"]}: #{nr["error_msg"]}) vs pure=#{pr["status"]}(#{pr["error_class"]}: #{pr["error_msg"]})"]
    end
    if !dom_match
      cat, detail = DiffHelpers.dom_diff_category(nr["dom"], pr["dom"])
      return ["#{prefix}_#{cat}", detail]
    end
    cat = DiffHelpers.ser_diff_category(nr["serialized"], pr["serialized"])
    detail = DiffHelpers.str_diff_summary(nr["serialized"], pr["serialized"])
    ["#{prefix}_#{cat}", detail]
  end

  # --- Suite 2: XML Errors / Malformed / Not-WF ---
  def run_xml_errors
    return unless require_libxml2!("xml_errors")

    test_dir = File.join(@libxml2_dir, "test")
    entries = []
    regular_files_in(File.join(test_dir, "errors"), exclude_exts: %w[.ent .dtd]).each do |f|
      entries << [f, false]
    end
    regular_files_in(File.join(test_dir, "errors10"), exclude_exts: %w[.ent .dtd]).each do |f|
      entries << [f, true]
    end

    bucket = make_suite_bucket(
      "xml_errors",
      "strict_wf_parity" => 0,
      "recover_no_crash_parity" => 0,
      "recover_dom_parity" => 0,
      "recover_ser_parity" => 0
    )

    $stderr.puts("[xml_errors] Running #{entries.length} error files...")
    entries.each_with_index do |(path, old10), idx|
      rel = rel_to(@libxml2_dir, path)
      req = { "op" => "xml_parse", "path" => path, "old10" => old10, "run_noent" => false }
      n_res = @native.call(req)
      p_res = @pure.call(req)

      bucket["total"] += 1
      unless record_crash_or_timeout(bucket, rel, n_res, p_res)
        ns = n_res["strict"]
        ps = p_res["strict"]
        nr = n_res["recover"]
        pr = p_res["recover"]

        n_raised = ns["status"] != "ok"
        p_raised = ps["status"] != "ok"
        n_clean = ns["status"] == "ok" && ns["non_warning_error_count"].to_i == 0
        p_clean = ps["status"] == "ok" && ps["non_warning_error_count"].to_i == 0
        strict_match = (n_raised == p_raised) && (n_clean == p_clean)
        recover_ok = nr["status"] == pr["status"]
        dom_match = recover_ok && (nr["status"] != "ok" || nr["dom"] == pr["dom"])
        ser_match = recover_ok && (nr["status"] != "ok" || nr["serialized"] == pr["serialized"])

        bucket["strict_wf_parity"] += 1 if strict_match
        bucket["recover_no_crash_parity"] += 1 if recover_ok
        bucket["recover_dom_parity"] += 1 if dom_match
        bucket["recover_ser_parity"] += 1 if ser_match

        if strict_match && dom_match && ser_match
          bucket["exact_parity"] += 1
        else
          bucket["wf_or_valid_mismatches"] += 1 unless strict_match
          bucket["dom_or_value_mismatches"] += 1 unless dom_match
          bucket["ser_mismatches"] += 1 unless ser_match
          cluster, detail = classify_xml_failure(ns, ps, nr, pr, strict_match, dom_match, ser_match)
          bucket["failures"] << {
            "case" => rel,
            "cluster" => cluster,
            "strict_match" => strict_match,
            "dom_match" => dom_match,
            "ser_match" => ser_match,
            "detail" => detail,
          }
        end
      end
      log_progress("xml_errors", idx + 1, entries.length)
    end

    @results["xml_errors"] = bucket
  end

  # --- Suite 3: DTD Validation ---
  def run_dtd_validation
    return unless require_libxml2!("dtd_validation")

    test_dir = File.join(@libxml2_dir, "test")
    files = []
    files.concat(regular_files_in(File.join(test_dir, "valid"), exclude_exts: %w[.dtd .ent]))
    files.concat(regular_files_in(File.join(test_dir, "VC"), exclude_exts: %w[.dtd .ent]))
    files.concat(regular_files_in(File.join(test_dir, "VCM"), exclude_exts: %w[.dtd .ent]))

    bucket = make_suite_bucket(
      "dtd_validation",
      "validate_valid_parity" => 0,
      "dtdvalid_valid_parity" => 0,
      "dom_parity" => 0,
      "ser_parity" => 0
    )

    $stderr.puts("[dtd_validation] Running #{files.length} DTD validation files...")
    files.each_with_index do |path, idx|
      rel = rel_to(@libxml2_dir, path)
      req = { "op" => "dtd_validate", "path" => path }
      n_res = @native.call(req)
      p_res = @pure.call(req)

      bucket["total"] += 1
      unless record_crash_or_timeout(bucket, rel, n_res, p_res)
        nv = n_res["validate"]
        pv = p_res["validate"]
        nd = n_res["dtdvalid"]
        pd = p_res["dtdvalid"]

        dtdvalid_match = (nd["status"] == pd["status"]) && (nd["valid"] == pd["valid"])
        bucket["dtdvalid_valid_parity"] += 1 if dtdvalid_match

        if nv["status"] != pv["status"]
          bucket["wf_or_valid_mismatches"] += 1
          bucket["failures"] << {
            "case" => rel,
            "cluster" => "dtd_exc_#{nv["status"]}_vs_#{pv["status"]}",
            "detail" => "native=#{nv["error_class"]}: #{nv["error_msg"]} vs pure=#{pv["error_class"]}: #{pv["error_msg"]}",
          }
        else
          valid_match = nv["valid"] == pv["valid"]
          dom_match = nv["status"] != "ok" || nv["dom"] == pv["dom"]
          ser_match = nv["status"] != "ok" || nv["serialized"] == pv["serialized"]

          bucket["validate_valid_parity"] += 1 if valid_match
          bucket["dom_parity"] += 1 if dom_match
          bucket["ser_parity"] += 1 if ser_match

          if valid_match && dom_match && ser_match
            bucket["exact_parity"] += 1
          else
            bucket["wf_or_valid_mismatches"] += 1 unless valid_match
            bucket["dom_or_value_mismatches"] += 1 unless dom_match
            bucket["ser_mismatches"] += 1 unless ser_match

            cluster, detail = if !valid_match
              tag = nv["valid"] ? "dtd_native_valid_pure_invalid" : "dtd_native_invalid_pure_valid"
              n_e = (nv["parse_errors"] + nv["validate_errors"]).map { |e| e["message"] }.first(2).join(" | ")
              p_e = (pv["parse_errors"] + pv["validate_errors"]).map { |e| e["message"] }.first(2).join(" | ")
              [tag, "native(valid=#{nv["valid"]}, p=#{nv["parse_error_count"]}, v=#{nv["validate_error_count"]}: #{n_e}) vs pure(valid=#{pv["valid"]}, p=#{pv["parse_error_count"]}, v=#{pv["validate_error_count"]}: #{p_e})"]
            elsif !dom_match
              cat, d = DiffHelpers.dom_diff_category(nv["dom"], pv["dom"])
              ["dtd_#{cat}", d]
            else
              cat = DiffHelpers.ser_diff_category(nv["serialized"], pv["serialized"])
              ["dtd_#{cat}", DiffHelpers.str_diff_summary(nv["serialized"], pv["serialized"])]
            end

            bucket["failures"] << {
              "case" => rel,
              "cluster" => cluster,
              "valid_match" => valid_match,
              "dtdvalid_match" => dtdvalid_match,
              "dom_match" => dom_match,
              "ser_match" => ser_match,
              "detail" => detail,
            }
          end
        end
      end
      log_progress("dtd_validation", idx + 1, files.length)
    end

    @results["dtd_validation"] = bucket
  end

  # --- Suite 4: HTML4 Parser ---
  def run_html4
    return unless require_libxml2!("html4")

    files = regular_files_in(File.join(@libxml2_dir, "test", "HTML"))
    bucket = make_suite_bucket("html4", "dom_parity" => 0, "ser_parity" => 0)

    $stderr.puts("[html4] Running #{files.length} HTML4 files...")
    files.each_with_index do |path, idx|
      rel = rel_to(@libxml2_dir, path)
      req = { "op" => "html4_parse", "path" => path }
      n_res = @native.call(req)
      p_res = @pure.call(req)

      bucket["total"] += 1
      unless record_crash_or_timeout(bucket, rel, n_res, p_res)
        dom_match = (n_res["status"] == p_res["status"]) && (n_res["status"] != "ok" || n_res["dom"] == p_res["dom"])
        ser_match = (n_res["status"] == p_res["status"]) && (n_res["status"] != "ok" || n_res["serialized"] == p_res["serialized"])
        bucket["dom_parity"] += 1 if dom_match
        bucket["ser_parity"] += 1 if ser_match

        if dom_match && ser_match
          bucket["exact_parity"] += 1
        else
          bucket["dom_or_value_mismatches"] += 1 unless dom_match
          bucket["ser_mismatches"] += 1 unless ser_match
          cluster, detail = classify_dom_ser_failure("html4", n_res, p_res, dom_match, ser_match)
          bucket["failures"] << {
            "case" => rel,
            "cluster" => cluster,
            "dom_match" => dom_match,
            "ser_match" => ser_match,
            "detail" => detail,
          }
        end
      end
      log_progress("html4", idx + 1, files.length)
    end

    @results["html4"] = bucket
  end

  # --- Suite 5: Streaming XML (SAX::Parser, SAX::PushParser chunked, XML::Reader) ---
  def run_streaming_suites
    return unless require_libxml2!("streaming")

    test_dir = File.join(@libxml2_dir, "test")
    files = regular_files_in(test_dir) + regular_files_in(File.join(test_dir, "namespaces"))

    want_sax = @suites.include?("sax_parser")
    want_push = @suites.include?("sax_push")
    want_reader = @suites.include?("xml_reader")

    sax_b = make_suite_bucket("sax_parser", "events_parity" => 0, "error_flag_parity" => 0)
    push_b = make_suite_bucket("sax_push", "events_parity" => 0, "error_flag_parity" => 0)
    rdr_b = make_suite_bucket("xml_reader", "rows_parity" => 0, "raise_parity" => 0)

    $stderr.puts("[streaming] Running #{files.length} files across SAX::Parser / SAX::PushParser / XML::Reader...")
    files.each_with_index do |path, idx|
      rel = rel_to(@libxml2_dir, path)
      req = { "op" => "streaming", "path" => path }
      n_res = @native.call(req)
      p_res = @pure.call(req)

      if want_sax
        sax_b["total"] += 1
        unless record_crash_or_timeout(sax_b, rel, n_res, p_res)
          compare_sax_sub(sax_b, rel, n_res["sax_parser"], p_res["sax_parser"], "sax")
        end
      end

      if want_push
        push_b["total"] += 1
        unless record_crash_or_timeout(push_b, rel, n_res, p_res)
          compare_sax_sub(push_b, rel, n_res["sax_push"], p_res["sax_push"], "sax_push")
        end
      end

      if want_reader
        rdr_b["total"] += 1
        unless record_crash_or_timeout(rdr_b, rel, n_res, p_res)
          compare_reader_sub(rdr_b, rel, n_res["xml_reader"], p_res["xml_reader"])
        end
      end

      log_progress("streaming", idx + 1, files.length)
    end

    @results["sax_parser"] = sax_b if want_sax
    @results["sax_push"] = push_b if want_push
    @results["xml_reader"] = rdr_b if want_reader
  end

  def compare_sax_sub(bucket, rel, ns, ps, prefix)
    if ns["status"] != ps["status"]
      bucket["wf_or_valid_mismatches"] += 1
      bucket["failures"] << {
        "case" => rel,
        "cluster" => "#{prefix}_exc_#{ns["status"]}_vs_#{ps["status"]}",
        "detail" => "native=#{ns["error_class"]}: #{ns["error_msg"]} vs pure=#{ps["error_class"]}: #{ps["error_msg"]}",
      }
      return
    end

    if ns["status"] != "ok"
      bucket["events_parity"] += 1
      bucket["error_flag_parity"] += 1
      bucket["exact_parity"] += 1
      return
    end

    ev_match = ns["events"] == ps["events"]
    err_match = ns["had_error"] == ps["had_error"]
    bucket["events_parity"] += 1 if ev_match
    bucket["error_flag_parity"] += 1 if err_match

    if ev_match && err_match
      bucket["exact_parity"] += 1
    else
      bucket["wf_or_valid_mismatches"] += 1 unless err_match
      bucket["dom_or_value_mismatches"] += 1 unless ev_match

      cluster, detail = if !ev_match
        dp = DiffHelpers.first_diff_path(ns["events"], ps["events"])
        ev_idx = dp && dp[0].first
        nev = ev_idx ? ns["events"][ev_idx] : nil
        pev = ev_idx ? ps["events"][ev_idx] : nil
        n_tag = nev.is_a?(Array) ? nev[0] : "eof"
        p_tag = pev.is_a?(Array) ? pev[0] : "eof"
        cat = if n_tag != p_tag
          "#{prefix}_event_kind_#{n_tag}_vs_#{p_tag}"
        elsif n_tag == "se" && dp[0][1]
          se_field = %w[kind name attrs prefix uri ns_defs][dp[0][1]] || "se"
          "#{prefix}_se_#{se_field}"
        else
          "#{prefix}_event_#{n_tag}_diff"
        end
        d = dp ? "SAX@#{dp[0].inspect}: #{dp[1]} (native=#{dp[2].inspect[0, 100]} vs pure=#{dp[3].inspect[0, 100]})" : "SAX diff"
        [cat, d]
      else
        tag = ns["had_error"] ? "#{prefix}_native_err_pure_noerr" : "#{prefix}_native_noerr_pure_err"
        [tag, "native had_error=#{ns["had_error"]}(#{ns["error_messages"].inspect[0, 120]}) vs pure had_error=#{ps["had_error"]}(#{ps["error_messages"].inspect[0, 120]})"]
      end

      bucket["failures"] << {
        "case" => rel,
        "cluster" => cluster,
        "events_match" => ev_match,
        "error_flag_match" => err_match,
        "detail" => detail,
      }
    end
  end

  def compare_reader_sub(bucket, rel, nr, pr)
    if nr["status"] != pr["status"]
      bucket["wf_or_valid_mismatches"] += 1
      bucket["failures"] << {
        "case" => rel,
        "cluster" => "reader_exc_#{nr["status"]}_vs_#{pr["status"]}",
        "detail" => "native=#{nr["error_class"]}: #{nr["error_msg"]} vs pure=#{pr["error_class"]}: #{pr["error_msg"]}",
      }
      return
    end

    rows_match = nr["rows"] == pr["rows"]
    raise_match = nr["raised"].nil? == pr["raised"].nil?
    bucket["rows_parity"] += 1 if rows_match
    bucket["raise_parity"] += 1 if raise_match

    if rows_match && raise_match
      bucket["exact_parity"] += 1
    else
      bucket["wf_or_valid_mismatches"] += 1 unless raise_match
      bucket["dom_or_value_mismatches"] += 1 unless rows_match

      cluster, detail = if !rows_match
        dp = DiffHelpers.first_diff_path(nr["rows"], pr["rows"])
        col = dp && dp[0][1]
        col_name = col ? (%w[node_type depth name local_name prefix ns_uri value empty_el attrs namespaces][col] || "col#{col}") : "row_count"
        d = dp ? "Reader@#{dp[0].inspect} (#{col_name}): #{dp[1]} (native=#{dp[2].inspect[0, 100]} vs pure=#{dp[3].inspect[0, 100]})" : "Reader diff"
        ["reader_#{col_name}_diff", d]
      else
        tag = nr["raised"] ? "reader_native_raise_pure_ok" : "reader_native_ok_pure_raise"
        [tag, "native=#{nr["raised"].inspect[0, 120]} vs pure=#{pr["raised"].inspect[0, 120]}"]
      end

      bucket["failures"] << {
        "case" => rel,
        "cluster" => cluster,
        "rows_match" => rows_match,
        "raise_match" => raise_match,
        "detail" => detail,
      }
    end
  end

  # --- Suite 6a: XPath ---
  def run_xpath
    return unless require_libxml2!("xpath")

    xpath_dir = File.join(@libxml2_dir, "test", "XPath")
    batches = []

    # Standalone expression files
    regular_files_in(File.join(xpath_dir, "expr")).each do |expr_file|
      exprs = File.readlines(expr_file, encoding: "UTF-8").map(&:strip).reject(&:empty?)
      batches << { label: rel_to(@libxml2_dir, expr_file), doc_path: nil, exprs: exprs }
    end

    # Document + test pairs (matching libxml2/runtest.c)
    regular_files_in(File.join(xpath_dir, "docs")).each do |doc_file|
      base = File.basename(doc_file)
      Dir.glob(File.join(xpath_dir, "tests", "#{base}*")).sort.each do |test_file|
        next unless File.file?(test_file)
        exprs = File.readlines(test_file, encoding: "UTF-8").map(&:strip).reject(&:empty?)
        batches << {
          label: "#{rel_to(@libxml2_dir, test_file)} [doc=#{base}]",
          doc_path: doc_file,
          exprs: exprs,
        }
      end
    end

    bucket = make_suite_bucket("xpath")
    $stderr.puts("[xpath] Running #{batches.sum { |b| b[:exprs].length }} XPath expressions across #{batches.length} files...")

    batches.each do |batch|
      req = { "op" => "xpath_batch", "doc_path" => batch[:doc_path], "exprs" => batch[:exprs] }
      n_res = @native.call(req)
      p_res = @pure.call(req)

      if %w[crash timeout].include?(n_res["status"]) || %w[crash timeout].include?(p_res["status"])
        batch[:exprs].each do |expr|
          bucket["total"] += 1
          record_crash_or_timeout(bucket, "#{batch[:label]} :: #{expr}", n_res, p_res)
        end
        next
      end

      n_list = n_res["results"] || []
      p_list = p_res["results"] || []

      batch[:exprs].each_with_index do |expr, i|
        bucket["total"] += 1
        nr = n_list[i] || {}
        pr = p_list[i] || {}
        case_id = "#{batch[:label]} :: #{expr}"

        if nr["status"] != pr["status"]
          bucket["wf_or_valid_mismatches"] += 1
          tag = nr["status"] == "error" ? "xpath_native_err_pure_ok" : "xpath_native_ok_pure_err"
          bucket["failures"] << {
            "case" => case_id,
            "cluster" => tag,
            "expr" => expr,
            "detail" => "native=#{nr.inspect[0, 140]} vs pure=#{pr.inspect[0, 140]}",
          }
        elsif nr["status"] == "error"
          # Both raised an XPath error — parity!
          bucket["exact_parity"] += 1
        elsif nr["result"] == pr["result"]
          bucket["exact_parity"] += 1
        else
          bucket["dom_or_value_mismatches"] += 1
          n_kind = nr.dig("result", "kind")
          p_kind = pr.dig("result", "kind")
          cat = n_kind != p_kind ? "xpath_kind_#{n_kind}_vs_#{p_kind}" : "xpath_#{n_kind}_value_diff"
          dp = DiffHelpers.first_diff_path(nr["result"], pr["result"])
          detail = dp ? "XPath@#{dp[0].inspect}: #{dp[1]} (native=#{dp[2].inspect[0, 110]} vs pure=#{dp[3].inspect[0, 110]})" : "XPath diff"
          bucket["failures"] << {
            "case" => case_id,
            "cluster" => cat,
            "expr" => expr,
            "detail" => detail,
          }
        end
      end
    end

    @results["xpath"] = bucket
  end

  # --- Suite 6b: C14N ---
  def run_c14n
    return unless require_libxml2!("c14n")

    c14n_dir = File.join(@libxml2_dir, "test", "c14n")
    mode_specs = [
      ["with-comments", "1_0", true],
      ["without-comments", "1_0", false],
      ["exc-without-comments", "exc_1_0", false],
      ["1-1-without-comments", "1_1", false],
    ]

    bucket = make_suite_bucket(
      "c14n",
      "whole_total" => 0,
      "whole_parity" => 0,
      "xpath_total" => 0,
      "xpath_parity" => 0
    )

    cases = []
    mode_specs.each do |sub, mode, comments|
      Dir.glob(File.join(c14n_dir, sub, "*.xml")).sort.each do |xml_path|
        base = File.basename(xml_path, ".xml")
        xp = File.join(c14n_dir, sub, "#{base}.xpath")
        ns = File.join(c14n_dir, sub, "#{base}.ns")
        cases << {
          sub: sub,
          mode: mode,
          comments: comments,
          xml_path: xml_path,
          xpath_path: File.exist?(xp) ? xp : nil,
          ns_path: File.exist?(ns) ? ns : nil,
        }
      end
    end

    $stderr.puts("[c14n] Running #{cases.length} C14N XML files (#{cases.count { |c| c[:xpath_path] }} with .xpath filters)...")
    cases.each do |c|
      rel = rel_to(@libxml2_dir, c[:xml_path])
      req = {
        "op" => "c14n",
        "xml_path" => c[:xml_path],
        "xpath_path" => c[:xpath_path],
        "ns_path" => c[:ns_path],
        "mode" => c[:mode],
        "with_comments" => c[:comments],
      }
      n_res = @native.call(req)
      p_res = @pure.call(req)

      # Whole-doc C14N
      bucket["total"] += 1
      bucket["whole_total"] += 1
      if record_crash_or_timeout(bucket, "#{rel} [whole]", n_res, p_res)
        if c[:xpath_path]
          bucket["total"] += 1
          bucket["xpath_total"] += 1
          record_crash_or_timeout(bucket, "#{rel} [xpath]", n_res, p_res)
        end
        next
      end

      nw = n_res["whole"]
      pw = p_res["whole"]
      if nw["status"] == pw["status"] && (nw["status"] != "ok" || nw["output"] == pw["output"])
        bucket["exact_parity"] += 1
        bucket["whole_parity"] += 1
      else
        if nw["status"] != pw["status"]
          bucket["wf_or_valid_mismatches"] += 1
          cluster = "c14n_whole_exc_#{nw["status"]}_vs_#{pw["status"]}"
          detail = "native=#{nw["error_class"]}: #{nw["error_msg"]} vs pure=#{pw["error_class"]}: #{pw["error_msg"]}"
        else
          bucket["ser_mismatches"] += 1
          cluster = "c14n_whole_#{c[:sub]}_#{DiffHelpers.ser_diff_category(nw["output"], pw["output"])}"
          detail = DiffHelpers.str_diff_summary(nw["output"], pw["output"])
        end
        bucket["failures"] << { "case" => "#{rel} [whole]", "cluster" => cluster, "detail" => detail }
      end

      # XPath-filtered C14N
      next unless c[:xpath_path]

      bucket["total"] += 1
      bucket["xpath_total"] += 1
      nx = n_res["xpath"]
      px = p_res["xpath"]
      if nx["status"] == px["status"] && (nx["status"] != "ok" || nx["output"] == px["output"])
        bucket["exact_parity"] += 1
        bucket["xpath_parity"] += 1
      else
        if nx["status"] != px["status"]
          bucket["wf_or_valid_mismatches"] += 1
          cluster = "c14n_xpath_exc_#{nx["status"]}_vs_#{px["status"]}"
          detail = "native=#{nx["error_class"]}: #{nx["error_msg"]} vs pure=#{px["error_class"]}: #{px["error_msg"]}"
        else
          bucket["ser_mismatches"] += 1
          ns_diff = nx["nodeset_len"] != px["nodeset_len"]
          cluster = ns_diff ? "c14n_xpath_nodeset_mismatch" : "c14n_xpath_#{c[:sub]}_output_diff"
          detail = "nodeset(#{nx["nodeset_len"]} vs #{px["nodeset_len"]}): #{DiffHelpers.str_diff_summary(nx["output"], px["output"])}"
        end
        bucket["failures"] << { "case" => "#{rel} [xpath]", "cluster" => cluster, "detail" => detail }
      end
    end

    @results["c14n"] = bucket
  end

  # --- Suite 6c: XInclude ---
  def run_xinclude
    return unless require_libxml2!("xinclude")

    xinc_dir = File.join(@libxml2_dir, "test", "XInclude")
    files = []
    files.concat(regular_files_in(File.join(xinc_dir, "docs")))
    files.concat(regular_files_in(File.join(xinc_dir, "without-reader")))
    files.concat(regular_files_in(File.join(xinc_dir, "issue1120")))

    bucket = make_suite_bucket("xinclude", "docs_total" => 0, "docs_parity" => 0, "dom_parity" => 0, "ser_parity" => 0)
    $stderr.puts("[xinclude] Running #{files.length} XInclude files...")

    files.each do |path|
      rel = rel_to(@libxml2_dir, path)
      is_docs = rel.include?("XInclude/docs/")
      req = { "op" => "xinclude", "path" => path }
      n_res = @native.call(req)
      p_res = @pure.call(req)

      bucket["total"] += 1
      bucket["docs_total"] += 1 if is_docs
      next if record_crash_or_timeout(bucket, rel, n_res, p_res)

      err_match = n_res["xinclude_error"].nil? == p_res["xinclude_error"].nil?
      dom_match = n_res["status"] == p_res["status"] && n_res["dom"] == p_res["dom"]
      ser_match = n_res["status"] == p_res["status"] && n_res["serialized"] == p_res["serialized"]

      bucket["dom_parity"] += 1 if dom_match
      bucket["ser_parity"] += 1 if ser_match

      if err_match && dom_match && ser_match
        bucket["exact_parity"] += 1
        bucket["docs_parity"] += 1 if is_docs
      else
        bucket["wf_or_valid_mismatches"] += 1 unless err_match
        bucket["dom_or_value_mismatches"] += 1 unless dom_match
        bucket["ser_mismatches"] += 1 unless ser_match

        cluster, detail = if !err_match
          tag = n_res["xinclude_error"] ? "xinclude_native_err_pure_ok" : "xinclude_native_ok_pure_err"
          [tag, "native=#{n_res["xinclude_error"].inspect[0, 120]} vs pure=#{p_res["xinclude_error"].inspect[0, 120]}"]
        elsif !dom_match
          cat, d = DiffHelpers.dom_diff_category(n_res["dom"], p_res["dom"])
          ["xinclude_#{cat}", d]
        else
          cat = DiffHelpers.ser_diff_category(n_res["serialized"], p_res["serialized"])
          ["xinclude_#{cat}", DiffHelpers.str_diff_summary(n_res["serialized"], p_res["serialized"])]
        end

        bucket["failures"] << {
          "case" => rel,
          "cluster" => cluster,
          "in_docs" => is_docs,
          "err_match" => err_match,
          "dom_match" => dom_match,
          "ser_match" => ser_match,
          "detail" => detail,
        }
      end
    end

    @results["xinclude"] = bucket
  end

  # --- Suite 6d: W3C XSD ---
  def run_xsd
    return unless require_libxml2!("xsd")

    schemas_dir = File.join(@libxml2_dir, "test", "schemas")
    pairs = []
    # Exact libxml2/runtest.c schemasTest() naming convention:
    # glob *_*.xsd, strip .xsd, strip up to two `_X` suffixes -> prefix, glob #{prefix}_*.xml
    Dir.glob(File.join(schemas_dir, "*_*.xsd")).sort.each do |xsd|
      base = File.basename(xsd, ".xsd")
      prefix = base.dup
      prefix = prefix[0..-3] if prefix.length >= 2 && prefix[-2] == "_"
      prefix = prefix[0..-3] if prefix.length >= 2 && prefix[-2] == "_"
      Dir.glob(File.join(schemas_dir, "#{prefix}_*.xml")).sort.each do |xml|
        pairs << [xsd, xml]
      end
    end

    bucket = make_suite_bucket(
      "xsd",
      "compile_parity" => 0,
      "valid_parity" => 0,
      "error_count_parity" => 0
    )
    $stderr.puts("[xsd] Running #{pairs.length} XSD schema/instance pairs...")

    pairs.each_with_index do |(xsd, xml), idx|
      label = "#{File.basename(xsd)} + #{File.basename(xml)}"
      req = { "op" => "xsd", "schema_path" => xsd, "xml_path" => xml }
      n_res = @native.call(req)
      p_res = @pure.call(req)

      bucket["total"] += 1
      unless record_crash_or_timeout(bucket, label, n_res, p_res)
        compare_schema_pair(bucket, label, n_res, p_res, "xsd")
      end
      log_progress("xsd", idx + 1, pairs.length)
    end

    @results["xsd"] = bucket
  end

  # --- Suite 6e: RELAX NG ---
  def run_relaxng
    return unless require_libxml2!("relaxng")

    rng_dir = File.join(@libxml2_dir, "test", "relaxng")
    pairs = []
    # Exact libxml2/runtest.c rngTest() naming convention:
    # glob *.rng, strip .rng -> prefix, glob #{prefix}_?.xml
    Dir.glob(File.join(rng_dir, "*.rng")).sort.each do |rng|
      prefix = File.basename(rng, ".rng")
      Dir.glob(File.join(rng_dir, "#{prefix}_?.xml")).sort.each do |xml|
        pairs << [rng, xml]
      end
    end

    bucket = make_suite_bucket(
      "relaxng",
      "compile_parity" => 0,
      "valid_parity" => 0,
      "error_count_parity" => 0
    )
    $stderr.puts("[relaxng] Running #{pairs.length} RELAX NG schema/instance pairs...")

    pairs.each_with_index do |(rng, xml), idx|
      label = "#{File.basename(rng)} + #{File.basename(xml)}"
      req = { "op" => "relaxng", "schema_path" => rng, "xml_path" => xml }
      n_res = @native.call(req)
      p_res = @pure.call(req)

      bucket["total"] += 1
      unless record_crash_or_timeout(bucket, label, n_res, p_res)
        compare_schema_pair(bucket, label, n_res, p_res, "relaxng")
      end
      log_progress("relaxng", idx + 1, pairs.length)
    end

    @results["relaxng"] = bucket
  end

  def compare_schema_pair(bucket, label, nr, pr, prefix)
    if nr["status"] != pr["status"]
      bucket["wf_or_valid_mismatches"] += 1
      bucket["failures"] << {
        "case" => label,
        "cluster" => "#{prefix}_runtime_exc_#{nr["status"]}_vs_#{pr["status"]}",
        "detail" => "native=#{nr["error_class"]}: #{nr["error_msg"]} vs pure=#{pr["error_class"]}: #{pr["error_msg"]}",
      }
      return
    end

    compile_match = nr["compile_ok"] == pr["compile_ok"]
    bucket["compile_parity"] += 1 if compile_match

    unless compile_match
      bucket["wf_or_valid_mismatches"] += 1
      tag = nr["compile_ok"] ? "#{prefix}_native_compiles_pure_fails" : "#{prefix}_native_fails_pure_compiles"
      bucket["failures"] << {
        "case" => label,
        "cluster" => tag,
        "detail" => "native(ok=#{nr["compile_ok"]}, #{nr.dig("compile_error", "error_msg")}) vs pure(ok=#{pr["compile_ok"]}, #{pr.dig("compile_error", "error_msg")})",
      }
      return
    end

    unless nr["compile_ok"]
      # Both rejected invalid schema at compile time
      bucket["valid_parity"] += 1
      bucket["error_count_parity"] += 1
      bucket["exact_parity"] += 1
      return
    end

    valid_match = nr["valid"] == pr["valid"]
    count_match = nr["error_count"] == pr["error_count"]
    bucket["valid_parity"] += 1 if valid_match
    bucket["error_count_parity"] += 1 if count_match

    if valid_match && count_match
      bucket["exact_parity"] += 1
    else
      bucket["wf_or_valid_mismatches"] += 1 unless valid_match
      bucket["dom_or_value_mismatches"] += 1 if valid_match && !count_match

      cluster, detail = if !valid_match
        tag = nr["valid"] ? "#{prefix}_native_valid_pure_invalid" : "#{prefix}_native_invalid_pure_valid"
        n_e = Array(nr["errors"]).map { |e| e["message"] }.first(2).join(" | ")
        p_e = Array(pr["errors"]).map { |e| e["message"] }.first(2).join(" | ")
        [tag, "native(valid=#{nr["valid"]}, errs=#{nr["error_count"]}: #{n_e}) vs pure(valid=#{pr["valid"]}, errs=#{pr["error_count"]}: #{p_e})"]
      else
        ["#{prefix}_error_count_diff", "both invalid, error_count native=#{nr["error_count"]} vs pure=#{pr["error_count"]}"]
      end

      bucket["failures"] << {
        "case" => label,
        "cluster" => cluster,
        "valid_match" => valid_match,
        "error_count_match" => count_match,
        "detail" => detail,
      }
    end
  end

  # --- Suite 7: Official W3C XML 1.0 Conformance Test Suite (xmlconf) ---
  def run_xmlconf
    if @xmlconf_dir.nil? || !File.exist?(File.join(@xmlconf_dir, "xmlconf.xml"))
      $stderr.puts("[skip] xmlconf: --xmlconf-dir not provided or missing xmlconf.xml")
      return
    end

    catalog_path = File.join(@xmlconf_dir, "xmlconf.xml")
    cat_res = @native.call({ "op" => "parse_xmlconf_catalog", "catalog_path" => catalog_path }, timeout: 20.0)
    unless cat_res["status"] == "ok"
      $stderr.puts("[error] xmlconf catalog parse failed: #{cat_res.inspect}")
      return
    end

    all_tests = cat_res["tests"]
    xml11_skipped = 0
    missing_skipped = 0
    xml10_tests = []

    all_tests.each do |t|
      rec = t["recommendation"]
      ver = t["version"]
      if rec == "XML1.1" || rec == "NS1.1" || (ver && !ver.empty? && ver != "1.0")
        xml11_skipped += 1
        next
      end
      unless t["exists"]
        missing_skipped += 1
        next
      end
      xml10_tests << t
    end

    by_type = {}
    %w[valid invalid not-wf error].each do |tp|
      by_type[tp] = {
        "total" => 0,
        "pure_vs_native_validate_parity" => 0,
        "pure_vs_native_dtdvalid_parity" => 0,
        "native_vs_w3c_validate" => 0,
        "pure_vs_w3c_validate" => 0,
        "native_vs_w3c_dtdvalid" => 0,
        "pure_vs_w3c_dtdvalid" => 0,
      }
    end

    bucket = make_suite_bucket(
      "xmlconf",
      "catalog_total" => all_tests.length,
      "xml11_excluded" => xml11_skipped,
      "missing_files" => missing_skipped,
      "dtdvalid_exact_parity" => 0,
      "by_type" => by_type
    )

    $stderr.puts("[xmlconf] Running #{xml10_tests.length} W3C XML 1.0 / NS 1.0 tests (#{xml11_skipped} XML 1.1 tests excluded)...")
    xml10_tests.each_with_index do |t, idx|
      type = t["type"]
      rec = t["recommendation"]
      nstest = rec == "NS1.0" || rec == "NS1.0-errata1e"
      ed = t["edition"]
      old10 = ed && !ed.empty? && !ed.include?("5")

      req = {
        "op" => "xmlconf_test",
        "path" => t["path"],
        "type" => type,
        "entities" => t["entities"] || "none",
        "old10" => old10,
      }
      n_res = @native.call(req)
      p_res = @pure.call(req)

      bucket["total"] += 1
      tb = by_type[type] ||= {
        "total" => 0,
        "pure_vs_native_validate_parity" => 0,
        "pure_vs_native_dtdvalid_parity" => 0,
        "native_vs_w3c_validate" => 0,
        "pure_vs_w3c_validate" => 0,
        "native_vs_w3c_dtdvalid" => 0,
        "pure_vs_w3c_dtdvalid" => 0,
      }
      tb["total"] += 1

      if %w[crash timeout].include?(n_res["status"]) || %w[crash timeout].include?(p_res["status"])
        # Still account for the surviving side's W3C compliance when only one worker crashed/timed out.
        unless %w[crash timeout].include?(n_res["status"])
          nv_val = xmlconf_verdict_validate(type, nstest, n_res["strict"])
          nv_dv = xmlconf_verdict_dtdvalid(type, nstest, n_res["strict"], n_res["dtdvalid"])
          tb["native_vs_w3c_validate"] += 1 if xmlconf_meets_w3c?(type, nv_val)
          tb["native_vs_w3c_dtdvalid"] += 1 if xmlconf_meets_w3c?(type, nv_dv)
        end
        unless %w[crash timeout].include?(p_res["status"])
          pv_val = xmlconf_verdict_validate(type, nstest, p_res["strict"])
          pv_dv = xmlconf_verdict_dtdvalid(type, nstest, p_res["strict"], p_res["dtdvalid"])
          tb["pure_vs_w3c_validate"] += 1 if xmlconf_meets_w3c?(type, pv_val)
          tb["pure_vs_w3c_dtdvalid"] += 1 if xmlconf_meets_w3c?(type, pv_dv)
        end
        record_crash_or_timeout(bucket, "#{t["id"]} (#{t["uri"]})", n_res, p_res, { "type" => type })
        log_progress("xmlconf", idx + 1, xml10_tests.length)
        next
      end

      ns = n_res["strict"]
      ps = p_res["strict"]
      nd = n_res["dtdvalid"]
      pd = p_res["dtdvalid"]

      n_verdict_val = xmlconf_verdict_validate(type, nstest, ns)
      p_verdict_val = xmlconf_verdict_validate(type, nstest, ps)
      n_verdict_dv = xmlconf_verdict_dtdvalid(type, nstest, ns, nd)
      p_verdict_dv = xmlconf_verdict_dtdvalid(type, nstest, ps, pd)

      # W3C spec compliance
      n_w3c_val = xmlconf_meets_w3c?(type, n_verdict_val)
      p_w3c_val = xmlconf_meets_w3c?(type, p_verdict_val)
      n_w3c_dv = xmlconf_meets_w3c?(type, n_verdict_dv)
      p_w3c_dv = xmlconf_meets_w3c?(type, p_verdict_dv)

      tb["native_vs_w3c_validate"] += 1 if n_w3c_val
      tb["pure_vs_w3c_validate"] += 1 if p_w3c_val
      tb["native_vs_w3c_dtdvalid"] += 1 if n_w3c_dv
      tb["pure_vs_w3c_dtdvalid"] += 1 if p_w3c_dv

      val_parity = (n_verdict_val == p_verdict_val)
      dv_parity = (n_verdict_dv == p_verdict_dv)

      tb["pure_vs_native_validate_parity"] += 1 if val_parity
      tb["pure_vs_native_dtdvalid_parity"] += 1 if dv_parity

      bucket["exact_parity"] += 1 if val_parity
      bucket["dtdvalid_exact_parity"] += 1 if dv_parity

      unless val_parity
        bucket["wf_or_valid_mismatches"] += 1
        n_err = xmlconf_err_preview(ns)
        p_err = xmlconf_err_preview(ps)
        bucket["failures"] << {
          "case" => "#{t["id"]} (#{t["uri"]})",
          "type" => type,
          "recommendation" => rec,
          "sections" => t["sections"],
          "entities" => t["entities"],
          "edition" => ed,
          "cluster" => "xmlconf_#{type}_native_#{n_verdict_val}_vs_pure_#{p_verdict_val}",
          "native_verdict" => n_verdict_val,
          "pure_verdict" => p_verdict_val,
          "native_dtdvalid" => n_verdict_dv,
          "pure_dtdvalid" => p_verdict_dv,
          "detail" => "native=#{n_verdict_val}(#{n_err}) vs pure=#{p_verdict_val}(#{p_err})",
        }
      end

      log_progress("xmlconf", idx + 1, xml10_tests.length)
    end

    @results["xmlconf"] = bucket
  end

  def xmlconf_verdict_validate(type, nstest, st)
    return "exception:#{st["error_class"]}" if st["status"] == "error"
    return "not_wf" unless st["well_formed"]

    has_parse_err = st["parse_error_count"].to_i > 0
    if type == "not-wf"
      return (nstest && has_parse_err) ? "not_wf_ns_err" : (has_parse_err ? "ok_with_errs" : "accepted")
    elsif type == "error"
      return has_parse_err ? "error_reported" : "accepted"
    else
      return st["valid_via_validate"] ? "valid" : "invalid"
    end
  end

  def xmlconf_verdict_dtdvalid(type, nstest, st, dv)
    if type == "valid" || type == "invalid"
      return "exception:#{dv["error_class"]}" if dv["status"] == "error"
      return "not_wf" unless dv["well_formed"]
      return dv["valid"] ? "valid" : "invalid"
    end
    xmlconf_verdict_validate(type, nstest, st)
  end

  def xmlconf_meets_w3c?(type, verdict)
    case type
    when "valid" then verdict == "valid"
    when "invalid" then verdict == "invalid"
    when "not-wf" then verdict == "not_wf" || verdict == "not_wf_ns_err"
    when "error" then true # W3C XML 1.0 permits either reporting or not reporting non-fatal errors
    else false
    end
  end

  def xmlconf_err_preview(st)
    if st["status"] == "syntax_error" || st["status"] == "error"
      st["error_msg"].to_s[0, 100]
    else
      e = (Array(st["parse_errors"]) + Array(st["validate_errors"])).first
      e ? e["message"].to_s[0, 100] : "no errors"
    end
  end

  # --- Report Generation ---
  def summarize_clusters(failures, max_examples: @options[:max_examples])
    grouped = failures.group_by { |f| f["cluster"] }
    grouped.sort_by { |k, list| [-list.length, k] }.map do |cluster, list|
      {
        "cluster" => cluster,
        "count" => list.length,
        "examples" => list.first(max_examples).map { |f| { "case" => f["case"], "detail" => f["detail"] } },
      }
    end
  end

  def build_report(elapsed_s)
    suites_out = {}
    @results.each do |name, b|
      total = b["total"]
      parity = b["exact_parity"]
      pct = total > 0 ? ((parity.to_f / total) * 100.0).round(2) : 100.0
      suites_out[name] = b.merge(
        "parity_pct" => pct,
        "clusters" => summarize_clusters(b["failures"], max_examples: 5)
      )
    end

    {
      "generated_at" => Time.now.utc.iso8601,
      "elapsed_seconds" => elapsed_s,
      "native_worker" => @native.handshake.merge("respawns" => @native.respawns),
      "pure_worker" => @pure.handshake.merge("respawns" => @pure.respawns),
      "suites" => suites_out,
    }
  end

  def pct_str(num, den)
    return "n/a" if den.nil? || den == 0
    format("%.2f%%", (num.to_f / den) * 100.0)
  end

  def print_summary(report)
    puts "=" * 100
    puts "libxml2 v2.15.4 + W3C xmlconf Differential Conformance Baseline"
    puts "Native: Nokogiri #{report.dig("native_worker", "nokogiri_version")} (libxml2 #{report.dig("native_worker", "libxml_version")}, libxslt #{report.dig("native_worker", "libxslt_version")})"
    puts "Pure:   Nokogiri #{report.dig("pure_worker", "nokogiri_version")} (#{report.dig("pure_worker", "ruby_description")})"
    puts "Elapsed: #{report["elapsed_seconds"]}s | Native respawns: #{report.dig("native_worker", "respawns")} | Pure respawns: #{report.dig("pure_worker", "respawns")}"
    puts "=" * 100
    puts
    puts format("%-16s %6s %15s %7s %8s %10s %10s", "Suite", "Total", "Exact Parity", "Crash/T", "WF/Val!", "DOM/Val!", "Ser!")
    puts "-" * 80

    grand_total = 0
    grand_parity = 0
    report["suites"].each do |name, s|
      grand_total += s["total"]
      grand_parity += s["exact_parity"]
      ct = s["crashes"].to_i + s["timeouts"].to_i
      puts format(
        "%-16s %6d %6d (%6s) %7d %8d %10d %10d",
        name,
        s["total"],
        s["exact_parity"],
        pct_str(s["exact_parity"], s["total"]),
        ct,
        s["wf_or_valid_mismatches"],
        s["dom_or_value_mismatches"],
        s["ser_mismatches"]
      )
    end
    puts "-" * 80
    puts format("%-16s %6d %6d (%6s)", "TOTAL", grand_total, grand_parity, pct_str(grand_parity, grand_total))
    puts

    # Sub-metrics for key suites
    if (cx = report["suites"]["core_xml"])
      puts "core_xml sub-metrics: strict_wf=#{cx["strict_wf_parity"]}/#{cx["total"]} (#{pct_str(cx["strict_wf_parity"], cx["total"])}), recover_dom=#{cx["recover_dom_parity"]}/#{cx["total"]} (#{pct_str(cx["recover_dom_parity"], cx["total"])}), recover_ser=#{cx["recover_ser_parity"]}/#{cx["total"]} (#{pct_str(cx["recover_ser_parity"], cx["total"])})"
    end
    if (xe = report["suites"]["xml_errors"])
      puts "xml_errors sub-metrics: strict_wf=#{xe["strict_wf_parity"]}/#{xe["total"]} (#{pct_str(xe["strict_wf_parity"], xe["total"])}), recover_no_crash=#{xe["recover_no_crash_parity"]}/#{xe["total"]}, recover_dom=#{xe["recover_dom_parity"]}/#{xe["total"]}, recover_ser=#{xe["recover_ser_parity"]}/#{xe["total"]}"
    end
    if (dv = report["suites"]["dtd_validation"])
      puts "dtd_validation sub-metrics: doc.validate_valid=#{dv["validate_valid_parity"]}/#{dv["total"]} (#{pct_str(dv["validate_valid_parity"], dv["total"])}), c.dtdvalid_valid=#{dv["dtdvalid_valid_parity"]}/#{dv["total"]} (#{pct_str(dv["dtdvalid_valid_parity"], dv["total"])}), dom=#{dv["dom_parity"]}/#{dv["total"]}, ser=#{dv["ser_parity"]}/#{dv["total"]}"
    end
    if (c14n = report["suites"]["c14n"])
      puts "c14n sub-metrics: whole_doc=#{c14n["whole_parity"]}/#{c14n["whole_total"]} (#{pct_str(c14n["whole_parity"], c14n["whole_total"])}), xpath_filtered=#{c14n["xpath_parity"]}/#{c14n["xpath_total"]} (#{pct_str(c14n["xpath_parity"], c14n["xpath_total"])})"
    end
    if (xi = report["suites"]["xinclude"])
      puts "xinclude sub-metrics: docs/*=#{xi["docs_parity"]}/#{xi["docs_total"]} (#{pct_str(xi["docs_parity"], xi["docs_total"])}), all_dom=#{xi["dom_parity"]}/#{xi["total"]}, all_ser=#{xi["ser_parity"]}/#{xi["total"]}"
    end
    %w[xsd relaxng].each do |sk|
      if (ss = report["suites"][sk])
        puts "#{sk} sub-metrics: compile=#{ss["compile_parity"]}/#{ss["total"]}, valid?=#{ss["valid_parity"]}/#{ss["total"]} (#{pct_str(ss["valid_parity"], ss["total"])}), error_count=#{ss["error_count_parity"]}/#{ss["total"]}"
      end
    end

    if (xc = report["suites"]["xmlconf"])
      puts
      puts "W3C XML 1.0 Conformance Test Suite (xmlconf: #{xc["total"]} XML 1.0/NS 1.0 tests; #{xc["xml11_excluded"]} XML 1.1 excluded):"
      puts format("  %-8s %5s | %-18s %-18s | %-16s %-16s | %-16s %-16s",
                  "Type", "Total", "Pure=Nat(validate)", "Pure=Nat(dtdvalid)", "Nat=W3C(val)", "Pure=W3C(val)", "Nat=W3C(dtdv)", "Pure=W3C(dtdv)")
      puts "  " + "-" * 124
      %w[valid invalid not-wf error].each do |tp|
        tb = xc["by_type"][tp]
        next unless tb && tb["total"] > 0
        tot = tb["total"]
        puts format(
          "  %-8s %5d | %4d/%-4d (%6s) %4d/%-4d (%6s) | %4d/%-4d %6s %4d/%-4d %6s | %4d/%-4d %6s %4d/%-4d %6s",
          tp, tot,
          tb["pure_vs_native_validate_parity"], tot, pct_str(tb["pure_vs_native_validate_parity"], tot),
          tb["pure_vs_native_dtdvalid_parity"], tot, pct_str(tb["pure_vs_native_dtdvalid_parity"], tot),
          tb["native_vs_w3c_validate"], tot, pct_str(tb["native_vs_w3c_validate"], tot),
          tb["pure_vs_w3c_validate"], tot, pct_str(tb["pure_vs_w3c_validate"], tot),
          tb["native_vs_w3c_dtdvalid"], tot, pct_str(tb["native_vs_w3c_dtdvalid"], tot),
          tb["pure_vs_w3c_dtdvalid"], tot, pct_str(tb["pure_vs_w3c_dtdvalid"], tot)
        )
      end
    end

    puts
    puts "Top Failure Clusters by Suite:"
    report["suites"].each do |name, s|
      clusters = s["clusters"] || []
      next if clusters.empty?
      puts "\n### #{name} (#{s["failures"].length} failures / #{s["total"]} total)"
      clusters.first(10).each do |cl|
        puts "  - [#{cl["count"]}] #{cl["cluster"]}"
        cl["examples"].first(@options[:max_examples]).each do |ex|
          puts "      e.g. #{ex["case"]}: #{ex["detail"].to_s[0, 180]}"
        end
      end
    end
  end
end

options = {
  libxml2_dir: ENV["LIBXML2_DIR"],
  xmlconf_dir: ENV["XMLCONF_DIR"],
  suites: "all",
  json: nil,
  ruby: DEFAULT_RUBY,
  zjit: true,
  timeout: 10.0,
  verbose: false,
  max_examples: 2,
}

OptionParser.new do |opts|
  opts.banner = "Usage: ruby scripts/run_libxml2_conformance.rb [options]"
  opts.on("--libxml2-dir=PATH", String, "Path to cloned GNOME libxml2 repository") { |v| options[:libxml2_dir] = v }
  opts.on("--xmlconf-dir=PATH", String, "Path to W3C xmlconf directory (containing xmlconf.xml)") { |v| options[:xmlconf_dir] = v }
  opts.on("--suites=LIST", String, "Comma-separated suites or 'all' (default: all)") { |v| options[:suites] = v }
  opts.on("--json=PATH", String, "Write detailed JSON results to PATH") { |v| options[:json] = v }
  opts.on("--ruby=PATH", String, "Ruby binary for worker processes (default: #{DEFAULT_RUBY})") { |v| options[:ruby] = v }
  opts.on("--no-zjit", "Run pure-Ruby worker without --zjit") { options[:zjit] = false }
  opts.on("--timeout=SEC", Float, "Per-case timeout in seconds (default: #{options[:timeout]})") { |v| options[:timeout] = v }
  opts.on("--max-examples=N", Integer, "Reproducer examples per cluster in summary (default: #{options[:max_examples]})") { |v| options[:max_examples] = v }
  opts.on("--verbose", "Verbose output") { options[:verbose] = true }
end.parse!

ConformanceRunner.new(options).run
