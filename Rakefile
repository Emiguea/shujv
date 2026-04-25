# frozen_string_literal: true

require "bundler/gem_tasks"
require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.libs << "test"
  t.libs << "lib"
  t.test_files = FileList["test/**/*_test.rb"]
end

task default: :test

namespace :db do
  desc "Create database structure"
  task :create do
    require_relative "lib/shujv"
    puts "Database creation handled by shujv CLI"
    puts "Use: shujv migrate generate CreateUsers"
  end

  desc "Run pending migrations"
  task :migrate do
    require_relative "lib/shujv"
    Shujv.configuration.load!
    Shujv::Database.connect(:default)
    migration = Shujv::Migration.new(:default)
    migration.migrate
  end

  desc "Rollback last migration"
  task :rollback do
    require_relative "lib/shujv"
    Shujv.configuration.load!
    Shujv::Database.connect(:default)
    migration = Shujv::Migration.new(:default)
    migration.rollback(1)
  end

  desc "Show migration status"
  task :status do
    require_relative "lib/shujv"
    Shujv.configuration.load!
    Shujv::Database.connect(:default)
    migration = Shujv::Migration.new(:default)
    status = migration.status

    puts "Current version: #{status[:current_version] || 'none'}"
    puts "Applied: #{status[:applied_count]}"
    puts "Pending: #{status[:pending_count]}"
  end
end

namespace :backup do
  desc "Create a full backup"
  task :full do
    require_relative "lib/shujv"
    Shujv.configuration.load!
    Shujv::Database.connect(:default)
    backup = Shujv::Backup.new(:default)
    result = backup.create(:full)
    puts "Backup created: #{result[:id]}"
  end

  desc "List all backups"
  task :list do
    require_relative "lib/shujv"
    Shujv.configuration.load!
    backup = Shujv::Backup.new(:default)
    backups = backup.list

    if backups.empty?
      puts "No backups found"
    else
      backups.each do |b|
        puts "#{b[:timestamp]} - #{b[:strategy]} - #{b[:id]}"
      end
    end
  end
end

namespace :schema do
  desc "Compare schema between two environments (usage: rake schema:diff[env1,env2] or rake 'schema:diff[env1,env2,html]')"
  task :diff, [:env1, :env2, :format] do |_, args|
    require_relative "lib/shujv"
    env1 = args[:env1]&.to_sym || :default
    env2 = args[:env2]&.to_sym
    format = args[:format]&.to_sym || :terminal

    unless env2
      puts "Usage: rake schema:diff[env1,env2] or rake 'schema:diff[env1,env2,html]'"
      puts "Example: rake schema:diff[development,staging]"
      puts "         rake 'schema:diff[development,staging,html]' > diff.html"
      exit 1
    end

    Shujv.configuration.load!
    diff = Shujv::SchemaDiff.new(env1, env2)

    case format
    when :html
      puts diff.to_html
    else
      puts diff.to_terminal
    end
  end
end

namespace :migration do
  desc "Analyze migration dependencies and detect cycles (usage: rake migration:deps or rake migration:deps[dot])"
  task :deps, [:format] do |_, args|
    require_relative "lib/shujv"
    format = args[:format]&.to_sym || :terminal

    dependency = Shujv::MigrationDependency.new

    case format
    when :dot
      puts dependency.to_dot
    else
      puts dependency.to_terminal
    end
  end

  desc "Check for circular dependencies in migrations"
  task :check_cycles do
    require_relative "lib/shujv"
    dependency = Shujv::MigrationDependency.new
    dependency.analyze
    cycles = dependency.detect_cycles

    if cycles.empty?
      puts "✓ No circular dependencies found"
      exit 0
    else
      puts "✗ Circular dependencies detected!"
      cycles.each_with_index do |cycle, idx|
        cycle_migrations = cycle.map do |v|
          m = dependency.instance_variable_get(:@graph)[v]&.dig(:migration)
          m ? "#{v} (#{m[:name]})" : v.to_s
        end
        puts "  Cycle #{idx + 1}: #{cycle_migrations.join(' → ')}"
      end
      exit 1
    end
  end
end
