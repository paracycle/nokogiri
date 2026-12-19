# frozen_string_literal: true

require "minitest/test_task"

def nokogiri_test_task_configuration(t)
  t.libs << "test"
  t.verbose = true if ENV["TESTGLOB"]
  t.test_prelude = 'require "simplecov_prelude"' if t.respond_to?(:test_prelude)
end

def nokogiri_test_case_configuration(t)
  nokogiri_test_task_configuration(t)
  t.test_globs = ENV["TESTGLOB"] || "test/**/test_*.rb"
end

def nokogiri_test_bench_configuration(t)
  nokogiri_test_task_configuration(t)
  t.test_globs = "test/**/bench_*.rb"
end

Minitest::TestTask.create do |t|
  nokogiri_test_case_configuration(t)
end

namespace "test" do
  Minitest::TestTask.create("bench") do |t|
    nokogiri_test_bench_configuration(t)
  end
end
