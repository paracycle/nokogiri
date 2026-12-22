#!/usr/bin/env ruby
# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "optparse"
require "rbconfig"
require "time"

require_relative "../bench/workloads"

ROOT = File.expand_path("..", __dir__)
PURE_LIB = File.join(ROOT, "lib")
TRACKED_METRICS_DIR = File.join(ROOT, "metrics")
METRICS_DIR = begin
  env_dir = ENV["NOKOGIRI_METRICS_DIR"]
  env_dir && !env_dir.empty? ? File.expand_path(env_dir) : TRACKED_METRICS_DIR
end
BASELINE_PATH = begin
  live_baseline = File.join(METRICS_DIR, "benchmark_baseline.json")
  File.exist?(live_baseline) ? live_baseline : File.join(TRACKED_METRICS_DIR, "benchmark_baseline.json")
end
WORKER_SCRIPT = File.join(ROOT, "bench", "worker.rb")
DEFAULT_RUBY = ENV.fetch("RUBY_HEAD", RbConfig.ruby)

options = {
  only: [],
  category: nil,
  warmup_jit: 1.5,
  time_jit: 2.0,
  warmup_interp: 0.5,
  time_interp: 1.5,
  record: false,
  write: !%w[1 true yes].include?(ENV["NO_WRITE"].to_s.downcase),
  label: nil,
  skip_native: false,
  ruby: DEFAULT_RUBY,
}

if ENV["ONLY"] && !ENV["ONLY"].strip.empty?
  options[:only].concat(ENV["ONLY"].split(",").map(&:strip).reject(&:empty?))
end

OptionParser.new do |opts|
  opts.banner = "Usage: ruby scripts/run_benchmarks.rb [options]"

  opts.on("--only IDS", String, "Comma-separated benchmark IDs to run") do |v|
    options[:only].concat(v.split(",").map(&:strip).reject(&:empty?))
  end
  opts.on("--category CAT", String, "Filter benchmarks by category (case-insensitive substring)") { |v| options[:category] = v.strip }
  opts.on("--warmup SEC", Float, "Benchmark.ips warmup seconds for JIT modes (default: #{options[:warmup_jit]})") { |v| options[:warmup_jit] = [v, 0.1].max }
  opts.on("--time SEC", Float, "Benchmark.ips measurement seconds for JIT modes (default: #{options[:time_jit]})") { |v| options[:time_jit] = [v, 0.2].max }
  opts.on("--interp-warmup SEC", Float, "Benchmark.ips warmup seconds for interpreter mode (default: #{options[:warmup_interp]})") { |v| options[:warmup_interp] = [v, 0.1].max }
  opts.on("--interp-time SEC", Float, "Benchmark.ips measurement seconds for interpreter mode (default: #{options[:time_interp]})") { |v| options[:time_interp] = [v, 0.2].max }
  opts.on("--record", "Append to metrics/benchmark_history.jsonl even on partial runs") { options[:record] = true }
  opts.on("--no-write", "Do not write metrics/benchmarks.json or metrics/benchmark_history.jsonl") { options[:write] = false }
  opts.on("--skip-native", "Reuse existing native_zjit_ips from metrics/benchmarks.json if available") { options[:skip_native] = true }
  opts.on("--label STR", String, "Label for benchmark_history.jsonl entry") { |v| options[:label] = v }
  opts.on("--ruby PATH", String, "Ruby binary path (default: #{DEFAULT_RUBY})") { |v| options[:ruby] = v }
end.parse!

def git_short_commit
  out = IO.popen(["git", "-C", ROOT, "rev-parse", "--short", "HEAD"], err: File::NULL, &:read)
  $?.success? ? out.strip : "uncommitted"
rescue StandardError
  "uncommitted"
end

def ruby_description(ruby_bin)
  out = IO.popen([ruby_bin, "--zjit", "-e", "print RUBY_DESCRIPTION"], err: File::NULL, &:read)
  $?.success? ? out.strip : RUBY_DESCRIPTION
rescue StandardError
  RUBY_DESCRIPTION
end

def detect_native_env(ruby_bin)
  out, err, status = Open3.capture3(ruby_bin, "-rnokogiri", "-e", "print Nokogiri::VERSION")
  return [{}, out.strip] if status.success? && !out.strip.empty?

  if err =~ /lib(?:e)?xslt\.so/
    nix_lib = Dir.glob("/nix/store/*-libxslt-*/lib").select { |d| File.exist?(File.join(d, "libexslt.so.0")) }.sort.last
    if nix_lib
      cur_ld = ENV["LD_LIBRARY_PATH"].to_s
      merged = cur_ld.empty? ? nix_lib : "#{nix_lib}:#{cur_ld}"
      env = { "LD_LIBRARY_PATH" => merged }
      out2, _, status2 = Open3.capture3(env, ruby_bin, "-rnokogiri", "-e", "print Nokogiri::VERSION")
      return [env, out2.strip] if status2.success? && !out2.strip.empty?
    end
  end
  [{}, "unknown"]
rescue StandardError
  [{}, "unknown"]
end

def native_nokogiri_version(ruby_bin)
  detect_native_env(ruby_bin)[1]
end

def benchmark_ips_version(ruby_bin)
  out = IO.popen([ruby_bin, "-rbenchmark/ips", "-e", "print Benchmark::IPS::VERSION"], err: File::NULL, &:read)
  $?.success? ? out.strip : "unknown"
rescue StandardError
  "unknown"
end

def atomic_write_json(path, data)
  FileUtils.mkdir_p(File.dirname(path))
  tmp = "#{path}.tmp.#{Process.pid}"
  File.write(tmp, "#{JSON.pretty_generate(data)}\n")
  File.rename(tmp, path)
end

def geomean(values)
  positives = values.compact.select { |v| v.is_a?(Numeric) && v.finite? && v > 0 }
  return nil if positives.empty?

  Math.exp(positives.sum { |v| Math.log(v) } / positives.length).round(4)
end

def median(values)
  sorted = values.compact.select { |v| v.is_a?(Numeric) && v.finite? }.sort
  return nil if sorted.empty?

  mid = sorted.length / 2
  med = sorted.length.odd? ? sorted[mid] : ((sorted[mid - 1] + sorted[mid]) / 2.0)
  med.round(4)
end

def load_baseline(path)
  return nil unless File.exist?(path)

  raw = JSON.parse(File.read(path))
  return nil unless raw.is_a?(Hash) && raw["runner"] == "benchmark-ips"

  by_id = {}
  Array(raw["benchmarks"]).each do |b|
    next unless b.is_a?(Hash) && b["id"].is_a?(String) && !b["id"].empty?

    by_id[b["id"]] = b
  end
  { raw: raw, by_id: by_id }
rescue StandardError
  nil
end

def baseline_delta_fields(pure_zjit_ips:, status:, base_entry:)
  if base_entry.nil?
    return {
      "baseline_pure_zjit_ips" => nil,
      "baseline_status" => "missing",
      "baseline_error" => nil,
      "ratio_vs_baseline_zjit" => nil,
      "delta_vs_baseline_pct" => nil,
    }
  end

  base_status = base_entry["status"] || "missing"
  base_error = base_entry["error"]
  base_ips = base_entry["pure_zjit_ips"]
  comparable = status == "ok" &&
    pure_zjit_ips.is_a?(Numeric) && pure_zjit_ips.finite? && pure_zjit_ips > 0 &&
    base_status == "ok" &&
    base_ips.is_a?(Numeric) && base_ips.finite? && base_ips > 0

  ratio = comparable ? (pure_zjit_ips.to_f / base_ips).round(4) : nil
  delta_pct = comparable ? (((pure_zjit_ips.to_f / base_ips) - 1.0) * 100.0).round(2) : nil

  {
    "baseline_pure_zjit_ips" => base_ips,
    "baseline_status" => base_status,
    "baseline_error" => base_error,
    "ratio_vs_baseline_zjit" => ratio,
    "delta_vs_baseline_pct" => delta_pct,
  }
end

def invoke_worker(ruby_bin:, jit_flags:, mode:, phase:, workload_id:, warmup_s:, time_s:, env: {})
  cmd = [ruby_bin, *jit_flags]
  cmd << "-I#{PURE_LIB}" if mode == "pure"
  cmd << WORKER_SCRIPT
  cmd << mode
  cmd << phase
  cmd << workload_id
  cmd << warmup_s.to_s
  cmd << time_s.to_s

  stdout, stderr, status = env.empty? ? Open3.capture3(*cmd) : Open3.capture3(env, *cmd)
  json_line = stdout.lines.reverse.find { |l| l.start_with?("__BENCH_JSON__") }
  if json_line
    JSON.parse(json_line.delete_prefix("__BENCH_JSON__"))
  else
    msg = stderr.strip.empty? ? stdout.strip : stderr.strip
    { "status" => "error", "error" => "Worker exited #{status.exitstatus}: #{msg.lines.first.to_s.strip}" }
  end
rescue StandardError => e
  { "status" => "error", "error" => "#{e.class}: #{e.message}" }
end

all_workloads = BenchWorkloads.all
selected = all_workloads.select do |w|
  id_ok = options[:only].empty? || options[:only].include?(w.id)
  cat_ok = options[:category].nil? || w.category.downcase.include?(options[:category].downcase)
  id_ok && cat_ok
end

if selected.empty?
  warn "No benchmarks matched filters (only=#{options[:only].inspect}, category=#{options[:category].inspect})."
  exit 1
end

is_full_run = options[:only].empty? && options[:category].nil?
benchmarks_path = File.join(METRICS_DIR, "benchmarks.json")
existing_benchmarks_path = if File.exist?(benchmarks_path)
  benchmarks_path
else
  tracked = File.join(TRACKED_METRICS_DIR, "benchmarks.json")
  File.exist?(tracked) ? tracked : nil
end

existing_by_id = {}
if existing_benchmarks_path
  begin
    JSON.parse(File.read(existing_benchmarks_path)).fetch("benchmarks", []).each do |b|
      existing_by_id[b["id"]] = b
    end
  rescue StandardError
    existing_by_id = {}
  end
end

ruby_ver = ruby_description(options[:ruby])
native_env, native_ver = detect_native_env(options[:ruby])
bips_ver = benchmark_ips_version(options[:ruby])
commit = git_short_commit
baseline = load_baseline(BASELINE_PATH)

puts "Running #{selected.length}/#{all_workloads.length} head-to-head Nokogiri benchmarks via benchmark-ips #{bips_ver}..."
puts "  Ruby: #{ruby_ver}"
puts "  Native Nokogiri: #{native_ver} | JIT warmup=#{options[:warmup_jit]}s time=#{options[:time_jit]}s | Interp warmup=#{options[:warmup_interp]}s time=#{options[:time_interp]}s"
if baseline
  b_raw = baseline[:raw]
  puts "  Baseline (immutable): #{b_raw["label"] || "baseline"} · #{b_raw["runner"]} #{b_raw["benchmark_ips_version"]} · warmup=#{b_raw["warmup_s"]}s time=#{b_raw["time_s"]}s · commit #{b_raw["commit"]}"
end
puts

suite_t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
results = []

selected.each_with_index do |w, idx|
  print format("[%2d/%2d] %-26s ", idx + 1, selected.length, w.id)
  $stdout.flush

  # 1. Native Nokogiri (--zjit, --yjit, --disable-jit)
  cached = existing_by_id[w.id]
  native_error = nil
  if options[:skip_native] && cached && cached["native_zjit_ips"]
    native_ips = cached["native_zjit_ips"]
    native_stddev_pct = cached["native_stddev_pct"]
    native_ips_sd = cached["native_ips_sd"]
    native_us_per_op = cached["native_us_per_op"]
    native_iterations = cached["native_iterations"]
    native_allocs = cached["native_allocs_per_op"]
    native_status = "ok"
  else
    native_res = invoke_worker(
      ruby_bin: options[:ruby],
      jit_flags: ["--zjit"],
      mode: "native",
      phase: "bench",
      workload_id: w.id,
      warmup_s: options[:warmup_jit],
      time_s: options[:time_jit],
      env: native_env,
    )
    native_status = native_res["status"]
    native_ips = native_res["ops_per_sec"] || native_res["ips"]
    native_stddev_pct = native_res["stddev_pct"]
    native_ips_sd = native_res["ips_sd"]
    native_us_per_op = native_res["us_per_op"]
    native_iterations = native_res["iterations"]
    native_allocs = native_res["allocs_per_op"]
    native_error = native_res["error"] if native_status != "ok"
  end

  native_yjit_ips = nil
  native_yjit_stddev_pct = nil
  native_interp_ips = nil
  native_interp_stddev_pct = nil

  if native_status == "ok"
    if options[:skip_native] && cached && cached["native_yjit_ips"]
      native_yjit_ips = cached["native_yjit_ips"]
      native_yjit_stddev_pct = cached["native_yjit_stddev_pct"]
    else
      native_yjit_res = invoke_worker(
        ruby_bin: options[:ruby],
        jit_flags: ["--yjit"],
        mode: "native",
        phase: "bench",
        workload_id: w.id,
        warmup_s: options[:warmup_jit],
        time_s: options[:time_jit],
        env: native_env,
      )
      if native_yjit_res["status"] == "ok"
        native_yjit_ips = native_yjit_res["ops_per_sec"] || native_yjit_res["ips"]
        native_yjit_stddev_pct = native_yjit_res["stddev_pct"]
      end
    end

    if options[:skip_native] && cached && cached["native_interp_ips"]
      native_interp_ips = cached["native_interp_ips"]
      native_interp_stddev_pct = cached["native_interp_stddev_pct"]
    else
      native_interp_res = invoke_worker(
        ruby_bin: options[:ruby],
        jit_flags: ["--disable-jit"],
        mode: "native",
        phase: "bench",
        workload_id: w.id,
        warmup_s: options[:warmup_interp],
        time_s: options[:time_interp],
        env: native_env,
      )
      if native_interp_res["status"] == "ok"
        native_interp_ips = native_interp_res["ops_per_sec"] || native_interp_res["ips"]
        native_interp_stddev_pct = native_interp_res["stddev_pct"]
      end
    end
  end

  # 2. Pure-Ruby Nokogiri (--zjit)
  pure_zjit_res = invoke_worker(
    ruby_bin: options[:ruby],
    jit_flags: ["--zjit"],
    mode: "pure",
    phase: "bench",
    workload_id: w.id,
    warmup_s: options[:warmup_jit],
    time_s: options[:time_jit],
  )

  pure_zjit_ips = nil
  pure_zjit_stddev_pct = nil
  pure_zjit_ips_sd = nil
  pure_zjit_us_per_op = nil
  pure_zjit_iterations = nil
  pure_yjit_ips = nil
  pure_yjit_stddev_pct = nil
  pure_interp_ips = nil
  pure_interp_stddev_pct = nil
  pure_allocs = nil
  zjit_side_exits = nil
  zjit_probe_capped = nil
  ratio_vs_native = nil
  ratio_vs_native_yjit = nil
  ratio_vs_native_interp = nil
  zjit_speedup = nil
  yjit_speedup = nil
  zjit_vs_yjit = nil
  error_msg = nil

  final_status = if native_status != "ok"
    error_msg = "Native: #{native_error || "failed"}"
    "error"
  elsif pure_zjit_res["status"] == "pending"
    error_msg = pure_zjit_res["reason"]
    "pending"
  elsif pure_zjit_res["status"] != "ok"
    error_msg = pure_zjit_res["error"] || "Pure ZJIT failed"
    "error"
  else
    pure_zjit_ips = pure_zjit_res["ops_per_sec"] || pure_zjit_res["ips"]
    pure_zjit_stddev_pct = pure_zjit_res["stddev_pct"]
    pure_zjit_ips_sd = pure_zjit_res["ips_sd"]
    pure_zjit_us_per_op = pure_zjit_res["us_per_op"]
    pure_zjit_iterations = pure_zjit_res["iterations"]
    pure_allocs = pure_zjit_res["allocs_per_op"]

    # 3. Pure-Ruby (--yjit)
    pure_yjit_res = invoke_worker(
      ruby_bin: options[:ruby],
      jit_flags: ["--yjit"],
      mode: "pure",
      phase: "bench",
      workload_id: w.id,
      warmup_s: options[:warmup_jit],
      time_s: options[:time_jit],
    )
    if pure_yjit_res["status"] == "ok"
      pure_yjit_ips = pure_yjit_res["ops_per_sec"] || pure_yjit_res["ips"]
      pure_yjit_stddev_pct = pure_yjit_res["stddev_pct"]
    end

    # 4. Pure-Ruby (Interpreter, --disable-jit)
    pure_interp_res = invoke_worker(
      ruby_bin: options[:ruby],
      jit_flags: ["--disable-jit"],
      mode: "pure",
      phase: "bench",
      workload_id: w.id,
      warmup_s: options[:warmup_interp],
      time_s: options[:time_interp],
    )
    if pure_interp_res["status"] == "ok"
      pure_interp_ips = pure_interp_res["ops_per_sec"] || pure_interp_res["ips"]
      pure_interp_stddev_pct = pure_interp_res["stddev_pct"]
    end

    # 5. Pure-Ruby steady-state ZJIT side exits (separate un-timed probe with --zjit-stats-quiet)
    stats_res = invoke_worker(
      ruby_bin: options[:ruby],
      jit_flags: ["--zjit", "--zjit-stats-quiet"],
      mode: "pure",
      phase: "zjit_stats",
      workload_id: w.id,
      warmup_s: options[:warmup_jit],
      time_s: 0.25,
    )
    if stats_res["status"] == "ok"
      zjit_side_exits = stats_res["zjit_side_exits"]
      zjit_probe_capped = stats_res["zjit_probe_capped"]
    end

    ratio_vs_native = (pure_zjit_ips / native_ips).round(4) if native_ips && native_ips > 0
    ratio_vs_native_yjit = (pure_yjit_ips / native_yjit_ips).round(4) if pure_yjit_ips && native_yjit_ips && native_yjit_ips > 0
    ratio_vs_native_interp = (pure_interp_ips / native_interp_ips).round(4) if pure_interp_ips && native_interp_ips && native_interp_ips > 0
    zjit_speedup = (pure_zjit_ips / pure_interp_ips).round(4) if pure_interp_ips && pure_interp_ips > 0
    yjit_speedup = (pure_yjit_ips / pure_interp_ips).round(4) if pure_yjit_ips && pure_interp_ips && pure_interp_ips > 0
    zjit_vs_yjit = (pure_zjit_ips / pure_yjit_ips).round(4) if pure_zjit_ips && pure_yjit_ips && pure_yjit_ips > 0
    "ok"
  end

  entry = {
    "id" => w.id,
    "name" => w.name,
    "category" => w.category,
    "unit" => w.unit,
    "native_zjit_ips" => native_ips,
    "native_stddev_pct" => native_stddev_pct,
    "native_ips_sd" => native_ips_sd,
    "native_us_per_op" => native_us_per_op,
    "native_iterations" => native_iterations,
    "native_yjit_ips" => native_yjit_ips,
    "native_yjit_stddev_pct" => native_yjit_stddev_pct,
    "native_interp_ips" => native_interp_ips,
    "native_interp_stddev_pct" => native_interp_stddev_pct,
    "pure_zjit_ips" => pure_zjit_ips,
    "pure_zjit_stddev_pct" => pure_zjit_stddev_pct,
    "pure_zjit_ips_sd" => pure_zjit_ips_sd,
    "pure_zjit_us_per_op" => pure_zjit_us_per_op,
    "pure_zjit_iterations" => pure_zjit_iterations,
    "pure_yjit_ips" => pure_yjit_ips,
    "pure_yjit_stddev_pct" => pure_yjit_stddev_pct,
    "pure_interp_ips" => pure_interp_ips,
    "pure_interp_stddev_pct" => pure_interp_stddev_pct,
    "pure_yjit" => pure_yjit_ips ? { "ips" => pure_yjit_ips, "stddev_pct" => pure_yjit_stddev_pct } : nil,
    "native_yjit" => native_yjit_ips ? { "ips" => native_yjit_ips, "stddev_pct" => native_yjit_stddev_pct } : nil,
    "pure_interp" => pure_interp_ips ? { "ips" => pure_interp_ips, "stddev_pct" => pure_interp_stddev_pct } : nil,
    "native_interp" => native_interp_ips ? { "ips" => native_interp_ips, "stddev_pct" => native_interp_stddev_pct } : nil,
    "ratio_vs_native_zjit" => ratio_vs_native,
    "ratio_vs_native_yjit" => ratio_vs_native_yjit,
    "ratio_vs_native_interp" => ratio_vs_native_interp,
    "zjit_speedup" => zjit_speedup,
    "yjit_speedup" => yjit_speedup,
    "zjit_vs_yjit" => zjit_vs_yjit,
    "pure_allocs_per_op" => pure_allocs,
    "native_allocs_per_op" => native_allocs,
    "zjit_side_exits" => zjit_side_exits,
    "zjit_probe_capped" => zjit_probe_capped,
    "status" => final_status,
    "error" => error_msg,
  }
  if baseline
    entry.merge!(baseline_delta_fields(
      pure_zjit_ips: pure_zjit_ips,
      status: final_status,
      base_entry: baseline[:by_id][w.id],
    ))
  end
  results << entry

  if final_status == "ok"
    vs_base_str = if baseline
      r = entry["ratio_vs_baseline_zjit"]
      r ? format("  vs_base=%5.2fx", r) : "  vs_base=  n/a"
    else
      ""
    end
    exits_str = zjit_probe_capped ? "#{zjit_side_exits.inspect}(cap)" : zjit_side_exits.inspect
    puts format(
      "zjit=%9.1f/%9.1f [%5.2fx]%s  yjit=%9.1f/%9.1f [%5.2fx]  interp=%8.1f/%8.1f [%4.2fx]  z/y=%4.2fx  exits=%s",
      pure_zjit_ips,
      native_ips,
      ratio_vs_native || 0.0,
      vs_base_str,
      pure_yjit_ips || 0.0,
      native_yjit_ips || 0.0,
      ratio_vs_native_yjit || 0.0,
      pure_interp_ips || 0.0,
      native_interp_ips || 0.0,
      ratio_vs_native_interp || 0.0,
      zjit_vs_yjit || 0.0,
      exits_str,
    )
  elsif final_status == "pending"
    puts format("native=%9.1f (±%4.1f%%)  [PENDING: %s]", native_ips || 0.0, native_stddev_pct || 0.0, error_msg)
  else
    puts format("native=%9.1f (±%4.1f%%)  [ERROR: %s]", native_ips || 0.0, native_stddev_pct || 0.0, error_msg)
  end
  $stdout.flush
end

total_duration_s = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - suite_t0).round(2)

# Merge partial runs into existing benchmarks.json so dashboard retains all rows in canonical order
final_list = if is_full_run || existing_by_id.empty?
  results
else
  merged = existing_by_id.dup
  results.each { |r| merged[r["id"]] = r }
  all_workloads.filter_map { |w| merged[w.id] }
end

if baseline
  final_list = final_list.map do |entry|
    entry.merge(baseline_delta_fields(
      pure_zjit_ips: entry["pure_zjit_ips"],
      status: entry["status"],
      base_entry: baseline[:by_id][entry["id"]],
    ))
  end
end

ok_entries = final_list.select { |b| b["status"] == "ok" }
error_count = final_list.count { |b| b["status"] == "error" }
pending_count = final_list.count { |b| b["status"] == "pending" }
ratios = ok_entries.map { |b| b["ratio_vs_native_zjit"] }
yjit_ratios = ok_entries.map { |b| b["ratio_vs_native_yjit"] }
interp_ratios = ok_entries.map { |b| b["ratio_vs_native_interp"] }
geomean_ratio = geomean(ratios)
median_ratio = median(ratios)
geomean_speedup = geomean(ok_entries.map { |b| b["zjit_speedup"] })
geomean_vs_native_yjit = geomean(yjit_ratios)
median_vs_native_yjit = median(yjit_ratios)
faster_than_native_yjit = ok_entries.count { |b| b["ratio_vs_native_yjit"] && b["ratio_vs_native_yjit"] >= 1.0 }
at_native_parity_yjit = ok_entries.count { |b| b["ratio_vs_native_yjit"] && b["ratio_vs_native_yjit"] >= 0.95 }
slower_than_native_yjit = ok_entries.count { |b| b["ratio_vs_native_yjit"] && b["ratio_vs_native_yjit"] < 1.0 }
geomean_yjit_speedup = geomean(ok_entries.map { |b| b["yjit_speedup"] })
geomean_zjit_vs_yjit = geomean(ok_entries.map { |b| b["zjit_vs_yjit"] })
geomean_vs_native_interp = geomean(interp_ratios)
median_vs_native_interp = median(interp_ratios)
faster_than_native_interp = ok_entries.count { |b| b["ratio_vs_native_interp"] && b["ratio_vs_native_interp"] >= 1.0 }
faster_than_native = ok_entries.count { |b| b["ratio_vs_native_zjit"] && b["ratio_vs_native_zjit"] >= 1.0 }
at_native_parity = ok_entries.count { |b| b["ratio_vs_native_zjit"] && b["ratio_vs_native_zjit"] >= 0.95 }
slower_than_native = ok_entries.count { |b| b["ratio_vs_native_zjit"] && b["ratio_vs_native_zjit"] < 1.0 }
within_2x = ok_entries.count { |b| b["ratio_vs_native_zjit"] && b["ratio_vs_native_zjit"] >= 0.5 }

now_iso = Time.now.utc.iso8601

payload = {
  "updated_at" => now_iso,
  "commit" => commit,
  "ruby_version" => ruby_ver,
  "native_nokogiri_version" => native_ver,
  "runner" => "benchmark-ips",
  "benchmark_ips_version" => bips_ver,
  "warmup_s" => options[:warmup_jit],
  "time_s" => options[:time_jit],
  "interp_warmup_s" => options[:warmup_interp],
  "interp_time_s" => options[:time_interp],
  "duration_s" => total_duration_s,
  "summary" => {
    "geomean_ratio_vs_native_zjit" => geomean_ratio,
    "median_ratio_vs_native" => median_ratio,
    "geomean_zjit_speedup" => geomean_speedup,
    "geomean_vs_native_yjit" => geomean_vs_native_yjit,
    "median_vs_native_yjit" => median_vs_native_yjit,
    "faster_than_native_yjit" => faster_than_native_yjit,
    "at_native_parity_yjit" => at_native_parity_yjit,
    "slower_than_native_yjit" => slower_than_native_yjit,
    "geomean_yjit_speedup" => geomean_yjit_speedup,
    "geomean_zjit_vs_yjit" => geomean_zjit_vs_yjit,
    "geomean_vs_native_interp" => geomean_vs_native_interp,
    "median_vs_native_interp" => median_vs_native_interp,
    "faster_than_native_interp" => faster_than_native_interp,
    "benchmarks_total" => final_list.length,
    "benchmarks_ok" => ok_entries.length,
    "benchmarks_faster_than_native" => faster_than_native,
    "at_native_parity" => at_native_parity,
    "slower_than_native" => slower_than_native,
    "benchmarks_within_2x_native" => within_2x,
    "errors" => error_count,
    "pending" => pending_count,
  },
  "benchmarks" => final_list,
}

if baseline
  b_raw = baseline[:raw]
  matched_count = final_list.count { |b| b["ratio_vs_baseline_zjit"].is_a?(Numeric) }
  payload["baseline"] = {
    "label" => b_raw["label"] || "Pre-fix baseline",
    "commit" => b_raw["commit"],
    "recorded_in_commit" => b_raw["recorded_in_commit"],
    "updated_at" => b_raw["updated_at"],
    "runner" => b_raw["runner"],
    "benchmark_ips_version" => b_raw["benchmark_ips_version"],
    "warmup_s" => b_raw["warmup_s"],
    "time_s" => b_raw["time_s"],
    "config_matched" => (b_raw["warmup_s"] == options[:warmup_jit] && b_raw["time_s"] == options[:time_jit]),
    "matched" => matched_count,
    "total" => baseline[:by_id].length,
  }
end

puts
puts format(
  "Summary: total=%d  ok=%d  errors=%d  pending=%d  wall=%.1fs",
  final_list.length,
  ok_entries.length,
  error_count,
  pending_count,
  total_duration_s,
)
puts format(
  "  ZJIT   vs Native: geomean=%s  median=%s  faster(>=1x)=%d/%d  parity(>=0.95x)=%d  speedup_vs_interp=%s",
  geomean_ratio ? "#{geomean_ratio}x" : "n/a",
  median_ratio ? "#{median_ratio}x" : "n/a",
  faster_than_native,
  ok_entries.length,
  at_native_parity,
  geomean_speedup ? "#{geomean_speedup}x" : "n/a",
)
puts format(
  "  YJIT   vs Native: geomean=%s  median=%s  faster(>=1x)=%d/%d  parity(>=0.95x)=%d  speedup_vs_interp=%s  zjit/yjit=%s",
  geomean_vs_native_yjit ? "#{geomean_vs_native_yjit}x" : "n/a",
  median_vs_native_yjit ? "#{median_vs_native_yjit}x" : "n/a",
  faster_than_native_yjit,
  yjit_ratios.compact.length,
  at_native_parity_yjit,
  geomean_yjit_speedup ? "#{geomean_yjit_speedup}x" : "n/a",
  geomean_zjit_vs_yjit ? "#{geomean_zjit_vs_yjit}x" : "n/a",
)
puts format(
  "  Interp vs Native: geomean=%s  median=%s  faster(>=1x)=%d/%d",
  geomean_vs_native_interp ? "#{geomean_vs_native_interp}x" : "n/a",
  median_vs_native_interp ? "#{median_vs_native_interp}x" : "n/a",
  faster_than_native_interp,
  interp_ratios.compact.length,
)

if options[:write]
  atomic_write_json(benchmarks_path, payload)
  puts "Wrote #{benchmarks_path}"

  if is_full_run || options[:record]
    by_category = {}
    final_list.group_by { |b| b["category"] }.each do |cat, list|
      gm = geomean(list.select { |b| b["status"] == "ok" }.map { |b| b["ratio_vs_native_zjit"] })
      by_category[cat] = gm if gm
    end

    history_path = File.join(METRICS_DIR, "benchmark_history.jsonl")
    FileUtils.mkdir_p(METRICS_DIR)
    history_entry = {
      "timestamp" => now_iso,
      "commit" => commit,
      "label" => options[:label] || commit,
      "runner" => "benchmark-ips",
      "benchmarks_total" => final_list.length,
      "benchmarks_ok" => ok_entries.length,
      "errors" => error_count,
      "geomean_ratio_vs_native_zjit" => geomean_ratio,
      "median_ratio_vs_native" => median_ratio,
      "geomean_zjit_speedup" => geomean_speedup,
      "geomean_vs_native_yjit" => geomean_vs_native_yjit,
      "median_vs_native_yjit" => median_vs_native_yjit,
      "geomean_yjit_speedup" => geomean_yjit_speedup,
      "geomean_zjit_vs_yjit" => geomean_zjit_vs_yjit,
      "geomean_vs_native_interp" => geomean_vs_native_interp,
      "by_category" => by_category,
    }
    File.open(history_path, "a") { |f| f.puts(JSON.generate(history_entry)) }
    puts "Appended entry to #{history_path}"
  end
end
