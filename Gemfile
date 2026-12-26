# frozen_string_literal: true

source "https://rubygems.org"

# Specify your gem's dependencies in phronomy.gemspec
gemspec

gem "rake", "~> 13.0"

gem "rspec", "~> 3.0"

# Audit the complete development bundle before releasing the gem.
gem "bundler-audit", "~> 0.9.3", require: false

# Public API type-signature validation
gem "rbs", "~> 4.1.0", require: false

# Property-based testing
gem "rantly", "~> 2.0"

# Patched SimpleCov releases require Ruby 3.3 or newer. The regular test
# suite and dependency audit also run on Ruby 3.2 without coverage.
if Gem.ruby_version >= Gem::Version.new("3.3")
  gem "simplecov", ">= 1.3.3", require: false
  gem "simplecov-lcov", require: false
end

gem "webrick", "~> 1.8"
gem "ostruct"  # removed from Ruby stdlib in Ruby 3.5+ / JRuby 10 (Ruby 4.0)
gem "csv"      # removed from Ruby stdlib in Ruby 3.4+
gem "base64"   # removed from Ruby stdlib in Ruby 3.4+

group :lint do
  gem "irb"
  gem "standard", "~> 1.56.0"
end

# OpenTelemetry SDK for tracer adapter tests (not required at runtime)
gem "opentelemetry-sdk", require: false

# HTTP stubbing for LangfuseTracer unit tests
gem "webmock", require: false

# ActiveRecord for the CRuby pgvector integration tests.
group :crb do
  gem "activerecord", "~> 8.0.5", ">= 8.0.5.2"
end

# YARD for API documentation generation
gem "yard", require: false

# Mutation testing (optional; not in the default CI gate — run via nightly workflow or scripts/run_mutation.sh)
gem "mutant-rspec", "~> 0.15.1", require: false
