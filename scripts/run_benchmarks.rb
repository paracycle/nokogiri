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
METRICS_DIR = File.join(ROOT, "metrics")
WORKER_SCRIPT = File.join(ROOT, "bench", "worker.rb")
DEFAULT_RUBY = ENV.fetch("RUBY_HEAD", RbConfig.ruby)

options = {
  only: [],
  category: nil,
  warmup_jit: 55,
  warmup_interp: 8,
  measure_seconds: 0.5,
  record: false,
  write: true,
  label: nil,
  skip_native: false,
  ruby: DEFAULT_RUBY,
}

OptionParser.new do |opts|
  opts.banner = "Usage: ruby scripts/run_benchmarks.rb [options]"

  opts.on("--only IDS", String, "Comma-separated benchmark IDs to run") do |v|
    options[:only].concat(v.split(",").map(&:strip).reject(&:empty?))
  end
  opts.on("--category CAT", String, "Filter benchmarks by category (case-insensitive substring)") { |v| options[:category] = v.strip }
  opts.on("--warmup N", Integer, "JIT warmup iterations (default: #{options[:warmup_jit]})") { |v| options[:warmup_jit] = [v, 1].max }
  opts.on("--time SEC", Float, "Timed loop duration in seconds per benchmark (default: #{options[:measure_seconds]})") { |v| options[:measure_seconds] = [v, 0.1].max }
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

def native_nokogiri_version(ruby_bin)
  out = IO.popen([ruby_bin, "-rnokogiri", "-e", "print Nokogiri::VERSION"], err: File::NULL, &:read)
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
  positives = values.compact.select { |v| v.is_a?(Numeric) && v > 0 }
  return nil if positives.empty?

  Math.exp(positives.sum { |v| Math.log(v) } / positives.length).round(4)
end

def invoke_worker(ruby_bin:, jit_flags:, mode:, phase:, workload_id:, warmup_iters:, measure_seconds:)
  cmd = [ruby_bin, *jit_flags]
  cmd << "-I#{PURE_LIB}" if mode == "pure"
  cmd << WORKER_SCRIPT
  cmd << mode
  cmd << phase
  cmd << workload_id
  cmd << warmup_iters.to_s
  cmd << measure_seconds.to_s

  stdout, stderr, status = Open3.capture3(*cmd)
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

existing_by_id = {}
if File.exist?(benchmarks_path)
  begin
    JSON.parse(File.read(benchmarks_path)).fetch("benchmarks", []).each do |b|
      existing_by_id[b["id"]] = b
    end
  rescue StandardError
    existing_by_id = {}
  end
end

ruby_ver = ruby_description(options[:ruby])
native_ver = native_nokogiri_version(options[:ruby])
commit = git_short_commit

puts "Running #{selected.length}/#{all_workloads.length} head-to-head Nokogiri benchmarks on Ruby HEAD..."
puts "  Ruby: #{ruby_ver}"
puts "  Native Nokogiri: #{native_ver} | Warmup(JIT): #{options[:warmup_jit]} | Measure: #{options[:measure_seconds]}s"
puts

results = []

selected.each_with_index do |w, idx|
  print format("[%2d/%2d] %-20s ", idx + 1, selected.length, w.id)
  $stdout.flush

  # 1. Native Nokogiri (--zjit)
  cached = existing_by_id[w.id]
  if options[:skip_native] && cached && cached["native_zjit_ips"]
    native_ips = cached["native_zjit_ips"]
    native_allocs = cached["native_allocs_per_op"]
    native_status = "ok"
  else
    native_res = invoke_worker(
      ruby_bin: options[:ruby],
      jit_flags: ["--zjit"],
      mode: "native",
      phase: "bench",
      workload_id: w.id,
      warmup_iters: options[:warmup_jit],
      measure_seconds: options[:measure_seconds],
    )
    native_status = native_res["status"]
    native_ips = native_res["ips"]
    native_allocs = native_res["allocs_per_op"]
    if native_status != "ok"
      warn "\n  Native error on #{w.id}: #{native_res["error"]}"
    end
  end

  # 2. Pure-Ruby Nokogiri (--zjit)
  pure_zjit_res = invoke_worker(
    ruby_bin: options[:ruby],
    jit_flags: ["--zjit"],
    mode: "pure",
    phase: "bench",
    workload_id: w.id,
    warmup_iters: options[:warmup_jit],
    measure_seconds: options[:measure_seconds],
  )

  pure_zjit_ips = nil
  pure_yjit_ips = nil
  pure_interp_ips = nil
  pure_allocs = nil
  zjit_side_exits = nil
  ratio_vs_native = nil
  zjit_speedup = nil

  final_status = if native_status != "ok"
    "error"
  elsif pure_zjit_res["status"] == "pending"
    "pending"
  elsif pure_zjit_res["status"] != "ok"
    warn "\n  Pure ZJIT error on #{w.id}: #{pure_zjit_res["error"]}"
    "error"
  else
    pure_zjit_ips = pure_zjit_res["ips"]
    pure_allocs = pure_zjit_res["allocs_per_op"]

    # 3. Pure-Ruby (--yjit)
    pure_yjit_res = invoke_worker(
      ruby_bin: options[:ruby],
      jit_flags: ["--yjit"],
      mode: "pure",
      phase: "bench",
      workload_id: w.id,
      warmup_iters: options[:warmup_jit],
      measure_seconds: options[:measure_seconds],
    )
    pure_yjit_ips = pure_yjit_res["ips"] if pure_yjit_res["status"] == "ok"

    # 4. Pure-Ruby (Interpreter, no JIT)
    pure_interp_res = invoke_worker(
      ruby_bin: options[:ruby],
      jit_flags: [],
      mode: "pure",
      phase: "bench",
      workload_id: w.id,
      warmup_iters: options[:warmup_interp],
      measure_seconds: options[:measure_seconds],
    )
    pure_interp_ips = pure_interp_res["ips"] if pure_interp_res["status"] == "ok"

    # 5. Pure-Ruby steady-state ZJIT side exits (--zjit --zjit-stats-quiet)
    stats_res = invoke_worker(
      ruby_bin: options[:ruby],
      jit_flags: ["--zjit", "--zjit-stats-quiet"],
      mode: "pure",
      phase: "zjit_stats",
      workload_id: w.id,
      warmup_iters: options[:warmup_jit],
      measure_seconds: 0.2,
    )
    zjit_side_exits = stats_res["zjit_side_exits"] if stats_res["status"] == "ok"

    ratio_vs_native = (pure_zjit_ips / native_ips).round(4) if native_ips && native_ips > 0
    zjit_speedup = (pure_zjit_ips / pure_interp_ips).round(4) if pure_interp_ips && pure_interp_ips > 0
    "ok"
  end

  entry = {
    "id" => w.id,
    "name" => w.name,
    "category" => w.category,
    "unit" => w.unit,
    "native_zjit_ips" => native_ips,
    "pure_zjit_ips" => pure_zjit_ips,
    "pure_yjit_ips" => pure_yjit_ips,
    "pure_interp_ips" => pure_interp_ips,
    "ratio_vs_native_zjit" => ratio_vs_native,
    "zjit_speedup" => zjit_speedup,
    "pure_allocs_per_op" => pure_allocs,
    "native_allocs_per_op" => native_allocs,
    "zjit_side_exits" => zjit_side_exits,
    "status" => final_status,
  }
  results << entry

  if final_status == "ok"
    puts format(
      "native=%10.1f  pure_zjit=%10.1f (%5.2fx)  yjit=%10.1f  interp=%9.1f (zjit %.2fx)  allocs=%s  exits=%s",
      native_ips,
      pure_zjit_ips,
      ratio_vs_native || 0.0,
      pure_yjit_ips || 0.0,
      pure_interp_ips || 0.0,
      zjit_speedup || 0.0,
      pure_allocs.inspect,
      zjit_side_exits.inspect,
    )
  elsif final_status == "pending"
    puts format("native=%10.1f ops/s (allocs=%7.1f)  [pure: pending]", native_ips || 0.0, native_allocs || 0.0)
  else
    puts "[ERROR]"
  end
end

# Merge partial runs into existing benchmarks.json so dashboard retains all 17 rows
final_list = if is_full_run || existing_by_id.empty?
  results
else
  merged = existing_by_id.dup
  results.each { |r| merged[r["id"]] = r }
  all_workloads.filter_map { |w| merged[w.id] }
end

ok_entries = final_list.select { |b| b["status"] == "ok" }
geomean_ratio = geomean(ok_entries.map { |b| b["ratio_vs_native_zjit"] })
geomean_speedup = geomean(ok_entries.map { |b| b["zjit_speedup"] })
faster_than_native = ok_entries.count { |b| b["ratio_vs_native_zjit"] && b["ratio_vs_native_zjit"] >= 1.0 }
within_2x = ok_entries.count { |b| b["ratio_vs_native_zjit"] && b["ratio_vs_native_zjit"] >= 0.5 }

now_iso = Time.now.utc.iso8601

payload = {
  "updated_at" => now_iso,
  "commit" => commit,
  "ruby_version" => ruby_ver,
  "native_nokogiri_version" => native_ver,
  "summary" => {
    "geomean_ratio_vs_native_zjit" => geomean_ratio,
    "geomean_zjit_speedup" => geomean_speedup,
    "benchmarks_total" => final_list.length,
    "benchmarks_faster_than_native" => faster_than_native,
    "benchmarks_within_2x_native" => within_2x,
  },
  "benchmarks" => final_list,
}

puts
puts format(
  "Summary: total=%d  ok=%d  pending=%d  faster_than_native=%d  within_2x=%d  geomean_vs_native=%s  geomean_zjit_speedup=%s",
  final_list.length,
  ok_entries.length,
  final_list.count { |b| b["status"] == "pending" },
  faster_than_native,
  within_2x,
  geomean_ratio ? "#{geomean_ratio}x" : "pending",
  geomean_speedup ? "#{geomean_speedup}x" : "pending",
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
      "geomean_ratio_vs_native_zjit" => geomean_ratio,
      "geomean_zjit_speedup" => geomean_speedup,
      "by_category" => by_category,
    }
    File.open(history_path, "a") { |f| f.puts(JSON.generate(history_entry)) }
    puts "Appended entry to #{history_path}"
  end
end
