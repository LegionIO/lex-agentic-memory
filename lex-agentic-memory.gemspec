# frozen_string_literal: true

require File.expand_path('lib/legion/extensions/agentic/memory/version', __dir__)

Gem::Specification.new do |spec|
  spec.name          = 'lex-agentic-memory'
  spec.version       = Legion::Extensions::Agentic::Memory::VERSION
  spec.authors       = ['Esity']
  spec.email         = ['matthewdiverson@gmail.com']

  spec.summary       = 'LEX Agentic Memory'
  spec.description   = 'LEX agentic memory domain: episodic, semantic, and working memory'
  spec.homepage      = 'https://github.com/LegionIO/lex-agentic-memory'
  spec.license       = 'MIT'
  spec.required_ruby_version = '>= 3.4'

  spec.metadata['homepage_uri']      = spec.homepage
  spec.metadata['source_code_uri']   = spec.homepage
  spec.metadata['changelog_uri']     = "#{spec.homepage}/blob/main/CHANGELOG.md"
  spec.metadata['rubygems_mfa_required'] = 'true'

  spec.files = Dir.chdir(__dir__) do
    Dir.glob('{lib,spec}/**/*.rb') + %w[lex-agentic-memory.gemspec Gemfile LICENSE README.md CHANGELOG.md]
  end
  spec.require_paths = ['lib']

  spec.add_dependency 'concurrent-ruby', '>= 1.2'
  spec.add_dependency 'legion-cache', '>= 1.3.19'
  spec.add_dependency 'legion-crypt', '>= 1.4.9'
  spec.add_dependency 'legion-data', '>= 1.11.12'
  spec.add_dependency 'legion-json', '>= 1.2.1'
  # Full exception dimensions require 1.5.23; earlier logging hooks still provide fallback counters.
  spec.add_dependency 'legion-logging', '>= 1.5.0'
  spec.add_dependency 'legion-settings', '>= 1.4.5'
  spec.add_dependency 'legion-transport', '>= 1.3.9'
  spec.add_dependency 'msgpack', '~> 1.7'
  spec.add_dependency 'sequel', '>= 5.70'

  spec.add_development_dependency 'rspec', '~> 3.13'
  spec.add_development_dependency 'rubocop'
  spec.add_development_dependency 'rubocop-legion'
  spec.add_development_dependency 'rubocop-rspec'
end
