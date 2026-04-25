# frozen_string_literal: true

require_relative "lib/shujv/version"

Gem::Specification.new do |spec|
  spec.name          = "shujv"
  spec.version       = Shujv::VERSION
  spec.authors       = ["Your Name"]
  spec.email         = ["your@email.com"]

  spec.summary       = "Database Migration & Backup Assistant"
  spec.description   = "A Ruby-based database migration and backup assistant with support for MySQL, PostgreSQL, and Redis. Built with Thor CLI interface."
  spec.homepage      = "https://github.com/yourname/shujv"
  spec.license       = "GPL-3.0-or-later"
  spec.required_ruby_version = ">= 2.7.0"

  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = spec.homepage

  spec.files = Dir.chdir(File.expand_path(__dir__)) do
    `git ls-files -z`.split("\x0").reject do |f|
      (f == __FILE__) || f.match(%r{\A(?:(?:test|spec|features)/|\.(?:git|travis|circleci)|appveyor)})
    end
  end

  spec.bindir        = "exe"
  spec.executables   = spec.files.grep(%r{\Aexe/}) { |f| File.basename(f) }
  spec.require_paths = ["lib"]

  spec.add_dependency "thor", "~> 1.3"
  spec.add_dependency "activerecord", "~> 7.0"
  spec.add_dependency "pg", "~> 1.5"
  spec.add_dependency "mysql2", "~> 0.5"
  spec.add_dependency "redis", "~> 5.0"
  spec.add_dependency "redis-namespace", "~> 1.10"
  spec.add_dependency "whenever", "~> 1.0"
  spec.add_dependency "zlib", "~> 3.0"
  spec.add_dependency "yaml", "~> 0.2"
  spec.add_dependency "json", "~> 2.6"
  spec.add_dependency "securerandom", "~> 0.3"
  spec.add_dependency "digest", "~> 3.1"
end
