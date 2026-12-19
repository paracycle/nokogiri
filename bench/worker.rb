# frozen_string_literal: true

# Clean isolated subprocess worker for a single benchmark workload & mode.
# Usage:
#   ruby [jit flags] [-Ilib] bench/worker.rb <mode:native|pure> <phase:bench|zjit_stats> <workload_id> <warmup_iters> <measure_seconds>

require "json"

mode = ARGV.fetch(0)
phase = ARGV.fetch(1)
workload_id = ARGV.fetch(2)
warmup_iters = Integer(ARGV.fetch(3))
measure_seconds = Float(ARGV.fetch(4))

ROOT = File.expand_path("..", __dir__)

if mode == "pure" && defined?(Gem)
  version_file = File.join(ROOT, "lib", "nokogiri", "version.rb")
  pure_version = File.exist?(version_file) ? (File.read(version_file)[/VERSION\s*=\s*"([^"]+)"/, 1] || "1.20.0.dev") : "1.20.0.dev"
  spec = Gem::Specification.new do |s|
    s.name = "nokogiri"
    s.version = pure_version
    s.summary = "nokogiri-pure"
    s.authors = ["nokogiri-pure"]
    s.require_paths = ["lib"]
  end
  spec.loaded_from = File.join(ROOT, "nokogiri-pure.gemspec")
  spec.instance_variable_set(:@full_gem_path, ROOT)
  Gem.loaded_specs["nokogiri"] = spec
end

def emit(payload)
  $stdout.puts("__BENCH_JSON__#{JSON.generate(payload)}")
  $stdout.flush
end

begin
  require "nokogiri"
  require_relative "workloads"

  if mode == "pure" && (!Nokogiri.respond_to?(:pure_ruby?) || !Nokogiri.pure_ruby?)
    emit("status" => "error", "error" => "Expected pure-Ruby Nokogiri, loaded native gem instead")
    exit 0
  end

  workload = BenchWorkloads.find(workload_id)
  unless workload
    emit("status" => "error", "error" => "Unknown workload: #{workload_id}")
    exit 0
  end

  ctx = workload.setup.call
  runner = workload.run

  # Smoke check first call (triggers pending errors immediately if unimplemented)
  first_result = runner.call(ctx)
  if first_result.nil?
    emit("status" => "error", "error" => "Workload returned nil")
    exit 0
  end

  # Warmup loop: ensure >= warmup_iters calls (past ZJIT DEFAULT_CALL_THRESHOLD=30)
  # and >= 0.15s for fast ops so JIT compilation & CPU frequency stabilize before timing.
  warmup_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  warmup_min_time = (warmup_iters >= 30) ? 0.15 : 0.05
  warmup_max_deadline = warmup_start + 3.0
  w = 1
  loop do
    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    break if w >= warmup_iters && ((now - warmup_start) >= warmup_min_time || w >= 500)
    break if w >= 50 && now >= warmup_max_deadline

    runner.call(ctx)
    w += 1
  end

  if phase == "zjit_stats"
    unless defined?(RubyVM::ZJIT) && RubyVM::ZJIT.respond_to?(:stats_enabled?) && RubyVM::ZJIT.stats_enabled?
      emit("status" => "ok", "zjit_side_exits" => nil)
      exit 0
    end

    RubyVM::ZJIT.reset_stats!
    stats_start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    stats_deadline = stats_start + [measure_seconds, 0.25].min
    iters = 0
    loop do
      runner.call(ctx)
      iters += 1
      break if iters >= 5 && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= stats_deadline
    end

    stats = RubyVM::ZJIT.stats
    emit(
      "status" => "ok",
      "zjit_side_exits" => stats[:side_exit_count].to_i,
      "stats_iters" => iters,
    )
    exit 0
  end

  # Clean heap before timed window to minimize warmup garbage noise
  GC.start

  # Timed throughput loop (>= measure_seconds and >= 5 iterations)
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  deadline = t0 + measure_seconds
  iters = 0
  loop do
    runner.call(ctx)
    iters += 1
    break if iters >= 5 && Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
  end
  elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
  ips = iters.to_f / elapsed

  # Steady-state allocation measurement (post-timing so GC.start does not perturb IPS)
  alloc_iters = [[(ips * 0.05).round, 5].max, 50].min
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
    "ips" => ips.round(2),
    "iters" => iters,
    "elapsed_s" => elapsed.round(4),
    "allocs_per_op" => allocs_per_op,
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
