#!/usr/bin/env ruby
# frozen_string_literal: true

# Portable runtime reality profile comparing Pure-Ruby Nokogiri against Native
# Nokogiri across cold startup (`require "nokogiri"`), retained DOM memory &
# major-GC mark pause (5 MB XML & 3 MB HTML5 held live), and cold single-shot
# CLI first-parse latency under Interpreter (--disable-jit), YJIT, and ZJIT.
#
# Usage:
#   ruby scripts/run_runtime_profile.rb
#   NO_WRITE=1 ruby scripts/run_runtime_profile.rb
#   NOKOGIRI_METRICS_DIR=metrics/.live ruby scripts/run_runtime_profile.rb

require "fileutils"
require "json"
require "open3"
require "optparse"
require "rbconfig"
require "time"
require "tmpdir"

require_relative "../bench/fixtures"

ROOT = File.expand_path("..", __dir__)
PURE_LIB = File.join(ROOT, "lib")
TRACKED_METRICS_DIR = File.join(ROOT, "metrics")
METRICS_DIR = begin
  env_dir = ENV["NOKOGIRI_METRICS_DIR"]
  env_dir && !env_dir.empty? ? File.expand_path(env_dir) : TRACKED_METRICS_DIR
end
DEFAULT_OUT = File.join(METRICS_DIR, "runtime_profile.json")
DEFAULT_RUBY = ENV.fetch("RUBY_HEAD", RbConfig.ruby)

CSS_QUERY = "article.product-card.featured a, table.data-grid tbody tr[data-row]"

options = {
  ruby: DEFAULT_RUBY,
  output: DEFAULT_OUT,
  write: !%w[1 true yes].include?(ENV["NO_WRITE"].to_s.downcase),
  startup_runs: 5,
  cold_parse_runs: 3,
  gc_cycles: 5,
}

OptionParser.new do |opts|
  opts.banner = "Usage: ruby scripts/run_runtime_profile.rb [options]"

  opts.on("--ruby PATH", String, "Ruby binary path (default: #{DEFAULT_RUBY})") { |v| options[:ruby] = v }
  opts.on("--output PATH", String, "Output JSON path (default: #{DEFAULT_OUT})") { |v| options[:output] = v }
  opts.on("--no-write", "Print summary without writing metrics/runtime_profile.json") { options[:write] = false }
  opts.on("--startup-runs N", Integer, "Fresh subprocesses per mode for cold require (default: #{options[:startup_runs]})") { |v| options[:startup_runs] = [v, 1].max }
  opts.on("--cold-parse-runs N", Integer, "Fresh subprocesses per mode for cold first-parse (default: #{options[:cold_parse_runs]})") { |v| options[:cold_parse_runs] = [v, 1].max }
  opts.on("--gc-cycles N", Integer, "Consecutive full major GC cycles while DOM is live (default: #{options[:gc_cycles]})") { |v| options[:gc_cycles] = [v, 1].max }
end.parse!

def git_short_commit
  out = IO.popen(["git", "-C", ROOT, "rev-parse", "--short", "HEAD"], err: File::NULL, &:read)
  $?.success? && !out.strip.empty? ? out.strip : "uncommitted"
rescue StandardError
  "uncommitted"
end

def ruby_description(ruby_bin, jit_flag = "--zjit")
  cmd = jit_flag ? [ruby_bin, jit_flag, "-e", "print RUBY_DESCRIPTION"] : [ruby_bin, "-e", "print RUBY_DESCRIPTION"]
  out, _, status = Open3.capture3(*cmd)
  return out.strip if status.success? && !out.strip.empty?

  out2, _, status2 = Open3.capture3(ruby_bin, "-e", "print RUBY_DESCRIPTION")
  status2.success? ? out2.strip : RUBY_DESCRIPTION
rescue StandardError
  RUBY_DESCRIPTION
end

def flag_supported?(ruby_bin, flag)
  _, _, status = Open3.capture3(ruby_bin, flag, "-e", "exit 0")
  status.success?
rescue StandardError
  false
end

NATIVE_INFO_SNIPPET = <<~RUBY
  require "json"
  require "nokogiri"
  info = Nokogiri::VERSION_INFO
  libxml = info["libxml"] || {}
  libxslt = info["libxslt"] || {}
  other = info["other_libraries"] || {}
  html5_engine = other.key?("libgumbo") ? "libgumbo" : other.keys.first
  print JSON.generate({
    "version" => Nokogiri::VERSION,
    "libxml_version" => libxml["loaded"] || libxml["compiled"],
    "libxml_source" => libxml["source"],
    "libxslt_version" => libxslt["loaded"] || libxslt["compiled"],
    "html5_engine" => html5_engine,
  })
RUBY

def detect_native_env_and_info(ruby_bin)
  fallback = {
    "version" => "unknown",
    "libxml_version" => nil,
    "libxml_source" => nil,
    "libxslt_version" => nil,
    "html5_engine" => "libgumbo",
  }
  out, err, status = Open3.capture3(ruby_bin, "-e", NATIVE_INFO_SNIPPET)
  return [{}, JSON.parse(out)] if status.success? && !out.strip.empty?

  if err =~ /lib(?:e)?xslt\.so/
    nix_lib = Dir.glob("/nix/store/*-libxslt-*/lib").select { |d| File.exist?(File.join(d, "libexslt.so.0")) }.sort.last
    if nix_lib
      cur_ld = ENV["LD_LIBRARY_PATH"].to_s
      merged = cur_ld.empty? ? nix_lib : "#{nix_lib}:#{cur_ld}"
      env = { "LD_LIBRARY_PATH" => merged }
      out2, _, status2 = Open3.capture3(env, ruby_bin, "-e", NATIVE_INFO_SNIPPET)
      return [env, JSON.parse(out2)] if status2.success? && !out2.strip.empty?
    end
  end
  [{}, fallback]
rescue StandardError
  [{}, fallback]
end

def median(values, digits: 2)
  sorted = values.compact.select { |v| v.is_a?(Numeric) && v.finite? }.sort
  return nil if sorted.empty?

  mid = sorted.length / 2
  med = sorted.length.odd? ? sorted[mid] : ((sorted[mid - 1] + sorted[mid]) / 2.0)
  med.round(digits)
end

def ratio(num, den, digits: 3)
  return nil unless num.is_a?(Numeric) && den.is_a?(Numeric) && den > 0

  (num.to_f / den).round(digits)
end

def atomic_write_json(path, data)
  FileUtils.mkdir_p(File.dirname(path))
  tmp = "#{path}.tmp.#{Process.pid}"
  File.write(tmp, "#{JSON.pretty_generate(data)}\n")
  File.rename(tmp, path)
end

RSS_HELPERS_CODE = <<~'RUBY'
  def current_rss_kb
    if File.readable?("/proc/self/status")
      m = File.read("/proc/self/status")[/^VmRSS:\s+(\d+)\s+kB/, 1]
      return m.to_i if m
    end
    `ps -o rss= -p #{Process.pid}`.strip.to_i
  end

  def peak_rss_kb
    if File.readable?("/proc/self/status")
      m = File.read("/proc/self/status")[/^VmHWM:\s+(\d+)\s+kB/, 1]
      return m.to_i if m
    end
    current_rss_kb
  end

  def verify_nokogiri_mode!(expected_mode)
    is_pure = Nokogiri.respond_to?(:pure_ruby?) && Nokogiri.pure_ruby? == true
    if expected_mode == "pure" && !is_pure
      raise "Expected Pure-Ruby Nokogiri, loaded native gem instead"
    elsif expected_mode == "native" && is_pure
      raise "Expected Native Nokogiri, loaded pure-Ruby lib instead"
    end
  end
RUBY

STARTUP_SNIPPET = <<~RUBY
  # frozen_string_literal: true
  require "json"
  #{RSS_HELPERS_CODE}

  expected_mode = ARGV.fetch(0)
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  require "nokogiri"
  t1 = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  verify_nokogiri_mode!(expected_mode)
  rss_kb = current_rss_kb
  live_slots = GC.stat(:heap_live_slots)

  puts "__PROFILE_JSON__" + JSON.generate({
    "require_ms" => ((t1 - t0) * 1000.0).round(2),
    "rss_mb" => (rss_kb / 1024.0).round(2),
    "live_slots" => live_slots,
  })
RUBY

MEMORY_GC_SNIPPET = <<~RUBY
  # frozen_string_literal: true
  require "json"
  #{RSS_HELPERS_CODE}

  expected_mode = ARGV.fetch(0)
  kind = ARGV.fetch(1)
  fixture_path = ARGV.fetch(2)
  gc_cycles = Integer(ARGV.fetch(3))

  require "nokogiri"
  verify_nokogiri_mode!(expected_mode)

  input = File.read(fixture_path, encoding: "UTF-8").freeze
  doc_bytes = input.bytesize

  3.times { GC.start(full_mark: true, immediate_sweep: true) }

  baseline_gc_samples = 3.times.map do
    g0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    GC.start(full_mark: true, immediate_sweep: true)
    ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - g0) * 1000.0).round(3)
  end

  before_rss_kb = current_rss_kb
  before_hwm_kb = peak_rss_kb
  before_live_slots = GC.stat(:heap_live_slots)

  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  doc = (kind == "xml") ? Nokogiri::XML(input) : Nokogiri::HTML5(input)
  t1 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  parse_ms = ((t1 - t0) * 1000.0).round(2)

  post_parse_rss_kb = current_rss_kb
  hwm_after_parse_kb = [peak_rss_kb, post_parse_rss_kb].max

  GC.start(full_mark: true, immediate_sweep: true)

  after_rss_kb = current_rss_kb
  hwm_final_kb = [peak_rss_kb, hwm_after_parse_kb, after_rss_kb].max
  after_live_slots = GC.stat(:heap_live_slots)

  major_gc_samples = gc_cycles.times.map do
    g0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    GC.start(full_mark: true, immediate_sweep: true)
    ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - g0) * 1000.0).round(3)
  end

  # Keep `doc` strongly reachable until after all GC cycles complete
  root_name = doc.root&.name
  raise "Unexpected root element: \#{root_name.inspect}" if root_name.nil? || root_name.empty?

  major_gc_avg = (major_gc_samples.sum / major_gc_samples.length.to_f).round(3)
  baseline_gc_avg = (baseline_gc_samples.sum / baseline_gc_samples.length.to_f).round(3)

  puts "__PROFILE_JSON__" + JSON.generate({
    "doc_bytes" => doc_bytes,
    "root_name" => root_name,
    "parse_ms" => parse_ms,
    "before_rss_mb" => (before_rss_kb / 1024.0).round(2),
    "post_parse_rss_mb" => (post_parse_rss_kb / 1024.0).round(2),
    "peak_rss_mb" => (hwm_final_kb / 1024.0).round(2),
    "total_rss_mb" => (after_rss_kb / 1024.0).round(2),
    "delta_rss_mb" => ((after_rss_kb - before_rss_kb) / 1024.0).round(2),
    "delta_peak_rss_mb" => ((hwm_final_kb - before_hwm_kb) / 1024.0).round(2),
    "before_live_slots" => before_live_slots,
    "total_live_slots" => after_live_slots,
    "delta_live_slots" => after_live_slots - before_live_slots,
    "baseline_major_gc_ms" => baseline_gc_avg,
    "major_gc_ms" => major_gc_avg,
    "major_gc_samples_ms" => major_gc_samples,
  })
RUBY

COLD_FIRST_PARSE_SNIPPET = <<~RUBY
  # frozen_string_literal: true
  require "json"
  #{RSS_HELPERS_CODE}

  expected_mode = ARGV.fetch(0)
  xml_path = ARGV.fetch(1)
  html5_path = ARGV.fetch(2)
  css_query = ARGV.fetch(3)

  xml_str = File.read(xml_path, encoding: "UTF-8").freeze
  html5_str = File.read(html5_path, encoding: "UTF-8").freeze

  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  require "nokogiri"
  t_req = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  xml_doc = Nokogiri::XML(xml_str)
  t_xml = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  html_doc = Nokogiri::HTML5(html5_str)
  t_html = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  css_matches = html_doc.css(css_query).length
  t_css = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  verify_nokogiri_mode!(expected_mode)
  raise "Unexpected XML root: \#{xml_doc.root&.name.inspect}" unless xml_doc.root&.name == "catalog"
  raise "Unexpected HTML5 root: \#{html_doc.root&.name.inspect}" unless html_doc.root&.name == "html"
  raise "Expected positive CSS matches" unless css_matches > 0

  require_ms = ((t_req - t0) * 1000.0).round(2)
  xml_ms = ((t_xml - t_req) * 1000.0).round(2)
  html_ms = ((t_html - t_xml) * 1000.0).round(2)
  css_ms = ((t_css - t_html) * 1000.0).round(2)
  parse_only_ms = ((t_css - t_req) * 1000.0).round(2)
  total_ms = ((t_css - t0) * 1000.0).round(2)

  puts "__PROFILE_JSON__" + JSON.generate({
    "require_ms" => require_ms,
    "xml_parse_ms" => xml_ms,
    "html5_parse_ms" => html_ms,
    "css_query_ms" => css_ms,
    "parse_only_ms" => parse_only_ms,
    "total_ms" => total_ms,
    "css_matches" => css_matches,
    "rss_mb" => (current_rss_kb / 1024.0).round(2),
  })
RUBY

def run_profile_subprocess(ruby_bin:, jit_flag:, mode:, snippet:, args:, env: {})
  cmd = [ruby_bin]
  cmd << jit_flag if jit_flag && !jit_flag.empty?
  cmd << "-I#{PURE_LIB}" if mode == "pure"
  cmd << "-e"
  cmd << snippet
  cmd << "--"
  cmd.concat(args)

  stdout, stderr, status = env.empty? ? Open3.capture3(*cmd) : Open3.capture3(env, *cmd)
  json_line = stdout.lines.reverse.find { |l| l.start_with?("__PROFILE_JSON__") }
  unless status.success? && json_line
    raise "Subprocess failed (mode=#{mode}, jit=#{jit_flag}, exit=#{status.exitstatus}): #{stderr.strip.empty? ? stdout.strip : stderr.strip}"
  end

  JSON.parse(json_line.delete_prefix("__PROFILE_JSON__"))
end

native_env, native_info = detect_native_env_and_info(options[:ruby])

jit_modes = [
  { id: "interp", label: "Interpreter (--disable-jit)", flag: "--disable-jit" },
  { id: "yjit", label: "YJIT (--yjit)", flag: "--yjit" },
  { id: "zjit", label: "ZJIT (--zjit)", flag: "--zjit" },
].select { |m| flag_supported?(options[:ruby], m[:flag]) }

primary_jit = jit_modes.reverse.find { |m| m[:id] == "zjit" } ||
  jit_modes.reverse.find { |m| m[:id] == "yjit" } ||
  jit_modes.first

ruby_ver = ruby_description(options[:ruby], primary_jit[:flag])
commit = git_short_commit

puts "Running Nokogiri Runtime Reality Profile (strictly sequential, isolated subprocesses)..."
puts "  Ruby: #{ruby_ver}"
puts "  Native Oracle: Nokogiri #{native_info["version"]} (libxml2 #{native_info["libxml_version"]}, libxslt #{native_info["libxslt_version"]}, #{native_info["html5_engine"]})"
puts "  JIT modes: #{jit_modes.map { |m| m[:flag] }.join(", ")}"
puts

t_suite0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)

startup_rows = []
memory_rows = []
cold_parse_rows = []

Dir.mktmpdir("nokogiri-runtime-profile-") do |tmpdir|
  xml_5mb_str = BenchFixtures.xml_5mb
  html5_3mb_str = BenchFixtures.html5_3mb
  xml_med_str = BenchFixtures.xml_medium
  html5_med_str = BenchFixtures.html5_medium

  xml_5mb_path = File.join(tmpdir, "xml_5mb.xml")
  html5_3mb_path = File.join(tmpdir, "html5_3mb.html")
  xml_med_path = File.join(tmpdir, "xml_medium.xml")
  html5_med_path = File.join(tmpdir, "html5_medium.html")

  File.write(xml_5mb_path, xml_5mb_str)
  File.write(html5_3mb_path, html5_3mb_str)
  File.write(xml_med_path, xml_med_str)
  File.write(html5_med_path, html5_med_str)

  # 1. Cold Startup (`require "nokogiri"`)
  puts "--- 1. Cold Startup: require \"nokogiri\" (#{options[:startup_runs]} fresh subprocesses per mode) ---"
  jit_modes.each do |jm|
    native_samples = options[:startup_runs].times.map do
      run_profile_subprocess(
        ruby_bin: options[:ruby],
        jit_flag: jm[:flag],
        mode: "native",
        snippet: STARTUP_SNIPPET,
        args: ["native"],
        env: native_env,
      )
    end

    pure_samples = options[:startup_runs].times.map do
      run_profile_subprocess(
        ruby_bin: options[:ruby],
        jit_flag: jm[:flag],
        mode: "pure",
        snippet: STARTUP_SNIPPET,
        args: ["pure"],
      )
    end

    p_req = median(pure_samples.map { |s| s["require_ms"] })
    n_req = median(native_samples.map { |s| s["require_ms"] })
    p_rss = median(pure_samples.map { |s| s["rss_mb"] })
    n_rss = median(native_samples.map { |s| s["rss_mb"] })
    p_slots = median(pure_samples.map { |s| s["live_slots"] }, digits: 0)&.to_i
    n_slots = median(native_samples.map { |s| s["live_slots"] }, digits: 0)&.to_i
    req_ratio = ratio(p_req, n_req, digits: 2)
    rss_ratio = ratio(p_rss, n_rss, digits: 2)

    row = {
      "id" => jm[:id],
      "label" => jm[:label],
      "jit_flag" => jm[:flag],
      "pure" => {
        "require_ms" => p_req,
        "rss_mb" => p_rss,
        "live_slots" => p_slots,
        "samples_ms" => pure_samples.map { |s| s["require_ms"] },
      },
      "native" => {
        "require_ms" => n_req,
        "rss_mb" => n_rss,
        "live_slots" => n_slots,
        "samples_ms" => native_samples.map { |s| s["require_ms"] },
      },
      "require_ratio" => req_ratio,
      "rss_ratio" => rss_ratio,
      "delta_rss_mb" => (p_rss && n_rss) ? (p_rss - n_rss).round(2) : nil,
    }
    startup_rows << row

    puts format(
      "  %-28s pure=%6.2fms (%5.1f MB, %6d slots)  native=%6.2fms (%5.1f MB, %6d slots)  ratio=%.2fx time / %.2fx RSS",
      jm[:label], p_req, p_rss, p_slots, n_req, n_rss, n_slots, req_ratio || 0.0, rss_ratio || 0.0,
    )
    $stdout.flush
  end

  # 2. Memory & Major-GC Mark Pause (DOM held live)
  puts "\n--- 2. Retained DOM Memory & Major-GC Mark Pause (mode=#{primary_jit[:flag]}, #{options[:gc_cycles]} full GC cycles) ---"
  mem_specs = [
    { id: "xml_5mb", name: "5 MB XML (3,650 orders)", kind: "xml", path: xml_5mb_path, bytes: xml_5mb_str.bytesize },
    { id: "html5_3mb", name: "3 MB HTML5 (4,500 cards + 3,000 rows)", kind: "html5", path: html5_3mb_path, bytes: html5_3mb_str.bytesize },
  ]

  mem_specs.each do |spec|
    native_res = run_profile_subprocess(
      ruby_bin: options[:ruby],
      jit_flag: primary_jit[:flag],
      mode: "native",
      snippet: MEMORY_GC_SNIPPET,
      args: ["native", spec[:kind], spec[:path], options[:gc_cycles].to_s],
      env: native_env,
    )
    pure_res = run_profile_subprocess(
      ruby_bin: options[:ruby],
      jit_flag: primary_jit[:flag],
      mode: "pure",
      snippet: MEMORY_GC_SNIPPET,
      args: ["pure", spec[:kind], spec[:path], options[:gc_cycles].to_s],
    )

    major_gc_ratio = ratio(pure_res["major_gc_ms"], native_res["major_gc_ms"], digits: 2)
    delta_rss_ratio = ratio(pure_res["delta_rss_mb"], native_res["delta_rss_mb"], digits: 3)
    total_rss_ratio = ratio(pure_res["total_rss_mb"], native_res["total_rss_mb"], digits: 3)
    peak_rss_ratio = ratio(pure_res["peak_rss_mb"], native_res["peak_rss_mb"], digits: 3)
    live_slots_ratio = ratio(pure_res["delta_live_slots"], native_res["delta_live_slots"], digits: 1)

    row = {
      "id" => spec[:id],
      "name" => spec[:name],
      "kind" => spec[:kind],
      "doc_bytes" => spec[:bytes],
      "pure" => pure_res.reject { |k, _| k == "doc_bytes" || k == "root_name" },
      "native" => native_res.reject { |k, _| k == "doc_bytes" || k == "root_name" },
      "delta_rss_ratio" => delta_rss_ratio,
      "total_rss_ratio" => total_rss_ratio,
      "peak_rss_ratio" => peak_rss_ratio,
      "live_slots_ratio" => live_slots_ratio,
      "major_gc_ratio" => major_gc_ratio,
    }
    memory_rows << row

    puts format("  %s (%.2f MB):", spec[:name], spec[:bytes] / 1_048_576.0)
    puts format(
      "    Pure:   delta_rss=%+6.2f MB  total_rss=%6.2f MB  peak_rss=%6.2f MB  delta_slots=%7d  major_gc=%6.2f ms (base %.2f ms)  parse=%6.1f ms",
      pure_res["delta_rss_mb"], pure_res["total_rss_mb"], pure_res["peak_rss_mb"],
      pure_res["delta_live_slots"], pure_res["major_gc_ms"], pure_res["baseline_major_gc_ms"], pure_res["parse_ms"],
    )
    puts format(
      "    Native: delta_rss=%+6.2f MB  total_rss=%6.2f MB  peak_rss=%6.2f MB  delta_slots=%7d  major_gc=%6.2f ms (base %.2f ms)  parse=%6.1f ms",
      native_res["delta_rss_mb"], native_res["total_rss_mb"], native_res["peak_rss_mb"],
      native_res["delta_live_slots"], native_res["major_gc_ms"], native_res["baseline_major_gc_ms"], native_res["parse_ms"],
    )
    puts format(
      "    Ratios (Pure/Native): delta_rss=%.2fx  total_rss=%.2fx  major_gc=%.2fx",
      delta_rss_ratio || 0.0, total_rss_ratio || 0.0, major_gc_ratio || 0.0,
    )
    $stdout.flush
  end

  # 3. Cold First-Parse Latency (single un-warmed subprocess)
  puts "\n--- 3. Cold First-Parse Latency (require + 100KB XML + 100KB HTML5 + CSS query, median of #{options[:cold_parse_runs]} cold runs) ---"
  jit_modes.each do |jm|
    native_samples = options[:cold_parse_runs].times.map do
      run_profile_subprocess(
        ruby_bin: options[:ruby],
        jit_flag: jm[:flag],
        mode: "native",
        snippet: COLD_FIRST_PARSE_SNIPPET,
        args: ["native", xml_med_path, html5_med_path, CSS_QUERY],
        env: native_env,
      )
    end

    pure_samples = options[:cold_parse_runs].times.map do
      run_profile_subprocess(
        ruby_bin: options[:ruby],
        jit_flag: jm[:flag],
        mode: "pure",
        snippet: COLD_FIRST_PARSE_SNIPPET,
        args: ["pure", xml_med_path, html5_med_path, CSS_QUERY],
      )
    end

    n_matches = native_samples.first["css_matches"]
    p_matches = pure_samples.first["css_matches"]
    unless n_matches == p_matches
      raise "CSS match count mismatch in cold_first_parse (#{jm[:id]}): pure=#{p_matches} vs native=#{n_matches}"
    end

    summarize_cold = lambda do |samples|
      {
        "require_ms" => median(samples.map { |s| s["require_ms"] }),
        "xml_parse_ms" => median(samples.map { |s| s["xml_parse_ms"] }),
        "html5_parse_ms" => median(samples.map { |s| s["html5_parse_ms"] }),
        "css_query_ms" => median(samples.map { |s| s["css_query_ms"] }),
        "parse_only_ms" => median(samples.map { |s| s["parse_only_ms"] }),
        "total_ms" => median(samples.map { |s| s["total_ms"] }),
        "rss_mb" => median(samples.map { |s| s["rss_mb"] }),
        "css_matches" => samples.first["css_matches"],
        "samples_total_ms" => samples.map { |s| s["total_ms"] },
      }
    end

    p_sum = summarize_cold.call(pure_samples)
    n_sum = summarize_cold.call(native_samples)
    total_ratio = ratio(p_sum["total_ms"], n_sum["total_ms"], digits: 2)
    parse_only_ratio = ratio(p_sum["parse_only_ms"], n_sum["parse_only_ms"], digits: 2)

    row = {
      "id" => jm[:id],
      "label" => jm[:label],
      "jit_flag" => jm[:flag],
      "pure" => p_sum,
      "native" => n_sum,
      "total_ratio" => total_ratio,
      "parse_only_ratio" => parse_only_ratio,
    }
    cold_parse_rows << row

    puts format(
      "  %-28s pure=%6.1fms (req=%.1f xml=%.1f h5=%.1f css=%.1f)  native=%5.1fms (req=%.1f xml=%.1f h5=%.1f css=%.1f)  total=%.2fx  parse=%.2fx  matches=%d",
      jm[:label],
      p_sum["total_ms"], p_sum["require_ms"], p_sum["xml_parse_ms"], p_sum["html5_parse_ms"], p_sum["css_query_ms"],
      n_sum["total_ms"], n_sum["require_ms"], n_sum["xml_parse_ms"], n_sum["html5_parse_ms"], n_sum["css_query_ms"],
      total_ratio || 0.0, parse_only_ratio || 0.0, p_matches,
    )
    $stdout.flush
  end
end

duration_s = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - t_suite0).round(2)

payload = {
  "updated_at" => Time.now.utc.iso8601,
  "commit" => commit,
  "ruby_version" => ruby_ver,
  "native_nokogiri_version" => native_info["version"],
  "native_libxml_version" => native_info["libxml_version"],
  "native_libxslt_version" => native_info["libxslt_version"],
  "native_html5_engine" => native_info["html5_engine"],
  "duration_s" => duration_s,
  "cold_startup" => {
    "runs_per_mode" => options[:startup_runs],
    "modes" => startup_rows,
  },
  "memory_and_gc" => {
    "jit_mode" => primary_jit[:id],
    "jit_flag" => primary_jit[:flag],
    "gc_cycles" => options[:gc_cycles],
    "workloads" => memory_rows,
  },
  "cold_first_parse" => {
    "runs_per_mode" => options[:cold_parse_runs],
    "xml_bytes" => BenchFixtures.xml_medium.bytesize,
    "html5_bytes" => BenchFixtures.html5_medium.bytesize,
    "css_selector" => CSS_QUERY,
    "modes" => cold_parse_rows,
  },
}

puts
puts "Runtime profile completed in #{duration_s}s."
if options[:write]
  atomic_write_json(options[:output], payload)
  puts "Wrote #{options[:output]}"
end
