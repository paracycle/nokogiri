# frozen_string_literal: true

# Clean isolated subprocess worker for a single benchmark workload & mode,
# backed by off-the-shelf `benchmark-ips` (Benchmark.ips).
#
# Usage:
#   ruby [jit flags] [-Ilib] bench/worker.rb <mode:native|pure> <phase:bench|zjit_stats> <workload_id> <warmup_seconds> <time_seconds>

require "json"

mode = ARGV.fetch(0)
phase = ARGV.fetch(1)
workload_id = ARGV.fetch(2)
warmup_s = Float(ARGV.fetch(3))
time_s = Float(ARGV.fetch(4))

ROOT = File.expand_path("..", __dir__)

def emit(payload)
  $stdout.puts("__BENCH_JSON__#{JSON.generate(payload)}")
  $stdout.flush
end

begin
  require "benchmark/ips"
rescue LoadError => e
  emit("status" => "error", "error" => "Missing benchmark-ips gem: #{e.message}")
  exit 0
end

if mode == "pure" && defined?(Gem)
  version_file = File.join(ROOT, "lib", "nokogiri", "version.rb")
  version_file = File.join(ROOT, "lib", "nokogiri", "version", "constant.rb") unless File.exist?(version_file)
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

begin
  require "nokogiri"
  require_relative "workloads"

  is_pure = Nokogiri.respond_to?(:pure_ruby?) && Nokogiri.pure_ruby?
  if mode == "pure" && !is_pure
    emit("status" => "error", "error" => "Expected pure-Ruby Nokogiri, loaded native gem instead")
    exit 0
  elsif mode == "native" && is_pure
    emit("status" => "error", "error" => "Expected native Nokogiri, loaded pure-Ruby lib instead")
    exit 0
  end

  workload = BenchWorkloads.find(workload_id)
  unless workload
    emit("status" => "error", "error" => "Unknown workload: #{workload_id}")
    exit 0
  end

  ctx = workload.setup.call
  runner = workload.run

  # Smoke check first call (surfaces unimplemented APIs or runtime crashes immediately)
  first_result = runner.call(ctx)
  if first_result.nil?
    emit("status" => "error", "error" => "Workload returned nil")
    exit 0
  end

  if phase == "zjit_stats"
    unless defined?(RubyVM::ZJIT) && RubyVM::ZJIT.respond_to?(:stats_enabled?) && RubyVM::ZJIT.stats_enabled?
      emit("status" => "ok", "zjit_side_exits" => nil, "stats_iters" => 0)
      exit 0
    end

    # Warm up ZJIT past DEFAULT_CALL_THRESHOLD=30 AND the v1->v2 recompile window
    # (~60 calls, since num_exits_until_invalidate = max(5, call_threshold) = 30)
    # so we measure true steady-state side exits rather than cold warmup exits.
    # Under --zjit-stats-quiet, multi-MB workloads (>0.4s/call) are bounded by
    # a 12s wall-time budget.
    t_first = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    runner.call(ctx)
    single_call_s = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t_first

    warmup_target = if single_call_s < 0.15
      80
    elsif single_call_s < 0.4
      50
    else
      6
    end
    warmup_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    w = 2
    while w < warmup_target
      break if w >= 3 && (Process.clock_gettime(Process::CLOCK_MONOTONIC) - warmup_start) >= 12.0

      runner.call(ctx)
      w += 1
    end

    # Separate post-warmup steady-state side-exit probe (5-20 iters, bounded on slow ops).
    RubyVM::ZJIT.reset_stats!
    probe_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    probe_iters = 0
    loop do
      runner.call(ctx)
      probe_iters += 1
      elapsed_p = Process.clock_gettime(Process::CLOCK_MONOTONIC) - probe_start
      break if probe_iters >= 20
      break if probe_iters >= 5 && elapsed_p >= 0.2
      break if probe_iters >= 2 && elapsed_p >= 0.5
      break if probe_iters >= 1 && elapsed_p >= 1.0
    end

    stats = RubyVM::ZJIT.stats
    emit(
      "status" => "ok",
      "zjit_side_exits" => stats[:side_exit_count].to_i,
      "stats_iters" => probe_iters,
    )
    exit 0
  end

  # Clean heap prior to un-instrumented Benchmark.ips measurement
  GC.start

  report = Benchmark.ips(quiet: true) do |x|
    x.config(warmup: warmup_s, time: time_s)
    x.report(workload.id) { runner.call(ctx) }
  end

  entry = report.entries.first
  ips = entry.ips.to_f
  ips_sd = entry.ips_sd.to_f
  stddev_pct = entry.error_percentage.to_f
  us_per_op = ips > 0.0 ? (1_000_000.0 / ips) : nil
  iterations = entry.iterations

  # Separate post-Benchmark.ips steady-state allocation probe while JIT is already hot
  alloc_iters = if ips < 3.0
    3
  elsif ips < 100.0
    5
  else
    [[(ips * 0.05).round, 5].max, 20].min
  end

  GC.start
  before_allocs = GC.stat(:total_allocated_objects)
  a = 0
  while a < alloc_iters
    runner.call(ctx)
    a += 1
  end
  after_allocs = GC.stat(:total_allocated_objects)
  allocs_per_op = ((after_allocs - before_allocs).to_f / alloc_iters).round(1)

  emit(
    "status" => "ok",
    "ops_per_sec" => ips.round(2),
    "ips" => ips.round(2),
    "ips_sd" => ips_sd.round(2),
    "stddev_pct" => stddev_pct.round(2),
    "us_per_op" => us_per_op ? us_per_op.round(2) : nil,
    "iterations" => iterations,
    "allocs_per_op" => allocs_per_op,
    "alloc_probe_iters" => alloc_iters,
    "benchmark_ips_version" => Benchmark::IPS::VERSION,
    "nokogiri_version" => defined?(Nokogiri::VERSION) ? Nokogiri::VERSION : nil,
  )
rescue LoadError, NotImplementedError, NoMethodError, NameError => e
  if mode == "pure"
    emit("status" => "pending", "reason" => "#{e.class}: #{e.message}")
  else
    emit("status" => "error", "error" => "#{e.class}: #{e.message}")
  end
rescue StandardError => e
  emit("status" => "error", "error" => "#{e.class}: #{e.message}")
end
