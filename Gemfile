# frozen_string_literal: true

source 'https://rubygems.org'

gemspec

# PR checks stage the Data models used by this release.
data_path = File.expand_path('.ci-dependencies/legion-data', __dir__)
gem 'legion-data', path: data_path, require: false if File.directory?(data_path)

gem 'rubocop-legion'
