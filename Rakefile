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
