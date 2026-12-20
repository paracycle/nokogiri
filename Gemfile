# frozen_string_literal: true

source "https://rubygems.org"

gemspec

group :development do
  gem "rake", "13.4.2"

  # tests
  gem "minitest", "6.1.0"
  gem "minitest-mock", "5.27.0"
  gem "minitest-parallel_fork", "2.1.1"
  gem "rubyzip", "~> 3.7.0"
  gem "simplecov", "1.2.0"

  # benchmarks
  gem "benchmark-ips", "~> 2.15"

  # rubocop
  gem "standard", "1.57.0"
  gem "rubocop-minitest", "0.41.0"
  gem "rubocop-packaging", "0.6.0"
  gem "rubocop-rake", "0.7.1"
end

group :rdoc do
  gem "rdoc", "8.1.0" unless ENV["CI"]
end
