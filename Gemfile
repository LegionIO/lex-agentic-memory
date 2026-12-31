# frozen_string_literal: true

source 'https://rubygems.org'

gemspec

data_companion = File.expand_path('.ci-dependencies/legion-data', __dir__)
gem 'legion-data', path: data_companion if File.directory?(data_companion)

gem 'rubocop-legion'

# Build against the preview ABI instead of loading the precompiled SQLite extension.
gem 'sqlite3', force_ruby_platform: RUBY_VERSION.start_with?('4.1.') && RUBY_PATCHLEVEL.negative?
