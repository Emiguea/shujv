# frozen_string_literal: true

require "thor"

module Shujv
  class CLI < Thor
    package_name "shujv"
    map %w[--version -v] => :version

    class_option :environment,
                 aliases: "-e",
                 type: :string,
                 default: "default",
                 desc: "Database environment to use"

    class_option :config,
                 aliases: "-c",
                 type: :string,
                 desc: "Path to database config file"

    class_option :verbose,
                 aliases: "-V",
                 type: :boolean,
                 default: false,
                 desc: "Enable verbose output"

    def initialize(*args)
      super
      setup_logger
      load_configuration
    end

    desc "version", "Show shujv version"
    def version
      puts "Shujv v#{Shujv::VERSION}"
    end

    desc "config SUBCOMMAND ...ARGS", "Manage database configurations"
    subcommand "config", ConfigCLI

    desc "migrate SUBCOMMAND ...ARGS", "Manage database migrations"
    subcommand "migrate", MigrateCLI

    desc "backup SUBCOMMAND ...ARGS", "Manage database backups"
    subcommand "backup", BackupCLI

    desc "restore SUBCOMMAND ...ARGS", "Manage database restores"
    subcommand "restore", RestoreCLI

    desc "schedule SUBCOMMAND ...ARGS", "Manage scheduled tasks"
    subcommand "schedule", ScheduleCLI

    desc "connect", "Test database connection"
    def connect
      env = options[:environment].to_sym

      say "Testing connection to '#{env}' environment...", :yellow

      begin
        Shujv::Database.connect(env)
        say "Connection successful!", :green
      rescue => e
        say "Connection failed: #{e.message}", :red
        exit 1
      end
    end

    desc "status", "Show current database status"
    def status
      env = options[:environment].to_sym

      say "Shujv Status", :bold
      say "=" * 50

      migration = Shujv::Migration.new(env)
      status = migration.status

      say "\nMigrations:", :yellow
      say "  Current version: #{status[:current_version] || 'none'}"
      say "  Applied: #{status[:applied_count]}"
      say "  Pending: #{status[:pending_count]}"

      backup = Shujv::Backup.new(env)
      backups = backup.list(limit: 5)

      say "\nRecent Backups:", :yellow
      if backups.empty?
        say "  None"
      else
        backups.each do |b|
          size = format_size(b[:size])
          status_color = b[:valid] ? :green : :red
          say "  #{b[:timestamp]} (#{b[:strategy]}) - #{size} [#{b[:valid] ? 'VALID' : 'INVALID'}]", status_color
        end
      end

      scheduler = Shujv::Scheduler.new(env)
      jobs = scheduler.list_jobs

      say "\nScheduled Jobs:", :yellow
      if jobs.empty?
        say "  None"
      else
        jobs.each do |job|
          status = job["enabled"] ? "ENABLED" : "DISABLED"
          color = job["enabled"] ? :green : :yellow
          say "  #{job['id']} - #{job['type']} @ #{job['cron']} [#{status}]", color
        end
      end
    end

    no_commands do
      def setup_logger
        if options[:verbose]
          Shujv.logger.level = Logger::DEBUG
        else
          Shujv.logger.level = Logger::INFO
        end
      end

      def load_configuration
        config_path = options[:config] || Shujv::Configuration::DEFAULT_CONFIG_PATH
        Shujv.configure do |config|
          config.config_path = config_path
          config.load!
        end
      end

      def format_size(bytes)
        return "0 B" if bytes == 0

        units = %w[B KB MB GB TB]
        exp = (Math.log(bytes) / Math.log(1024)).to_i
        exp = [exp, units.size - 1].min
        size = bytes.to_f / (1024**exp)
        "%.2f %s" % [size, units[exp]]
      end
    end
  end

  class ConfigCLI < Thor
    class_option :environment, aliases: "-e", type: :string, default: "default"

    desc "list", "List all configured environments"
    def list
      envs = Shujv.configuration.environments

      if envs.empty?
        say "No environments configured", :yellow
        return
      end

      say "Configured Environments:", :bold
      envs.each do |name, config|
        say "\n  #{name}:", :green
        config.each do |key, value|
          if key.to_s == "password"
            say "    #{key}: #{'*' * 8}"
          else
            say "    #{key}: #{value}"
          end
        end
      end
    end

    desc "add NAME", "Add a new database environment"
    method_option :adapter, aliases: "-a", type: :string, required: true,
                  desc: "Database adapter (mysql, postgresql, redis, sqlite3)"
    method_option :host, aliases: "-H", type: :string, default: "localhost"
    method_option :port, aliases: "-p", type: :numeric
    method_option :database, aliases: "-d", type: :string, required: true
    method_option :username, aliases: "-u", type: :string
    method_option :password, aliases: "-P", type: :string
    method_option :encoding, type: :string, default: "utf8"
    def add(name)
      env_name = name.to_sym

      config = {
        adapter: options[:adapter],
        host: options[:host],
        port: options[:port],
        database: options[:database],
        username: options[:username],
        password: options[:password],
        encoding: options[:encoding]
      }.compact

      Shujv.configuration.add_environment(env_name, config)
      Shujv.configuration.save!

      say "Added environment: #{name}", :green
    end

    desc "remove NAME", "Remove a database environment"
    def remove(name)
      env_name = name.to_sym

      if Shujv.configuration[env_name].nil?
        say "Environment '#{name}' not found", :red
        exit 1
      end

      Shujv.configuration.remove_environment(env_name)
      Shujv.configuration.save!

      say "Removed environment: #{name}", :green
    end

    desc "test [NAME]", "Test connection to a database environment"
    def test(name = nil)
      env_name = (name || options[:environment]).to_sym

      if Shujv.configuration[env_name].nil?
        say "Environment '#{env_name}' not configured", :red
        exit 1
      end

      say "Testing connection to '#{env_name}'...", :yellow

      begin
        Shujv::Database.connect(env_name)
        say "Connection successful!", :green
      rescue => e
        say "Connection failed: #{e.message}", :red
        exit 1
      end
    end
  end

  class MigrateCLI < Thor
    class_option :environment, aliases: "-e", type: :string, default: "default"
    class_option :path, type: :string, desc: "Migrations path"

    desc "generate NAME [TYPE]", "Generate a new migration file"
    method_option :table, aliases: "-t", type: :string, desc: "Table name"
    method_option :column, aliases: "-C", type: :string, desc: "Column name"
    method_option :type, aliases: "-T", type: :string, default: "string",
                  desc: "Column type (string, integer, text, etc.)"
    def generate(name, type = "create_table")
      env = options[:environment].to_sym
      path = options[:path] || Shujv::Migration::DEFAULT_MIGRATIONS_PATH

      migration = Shujv::Migration.new(env, path)

      opts = {}
      opts[:table_name] = options[:table] if options[:table]
      opts[:column_name] = options[:column] if options[:column]
      opts[:column_type] = options[:type] if options[:type]

      result = migration.generate(name, type.to_sym, opts)

      say "Generated migration:", :green
      say "  File: #{result[:filepath]}"
      say "  Version: #{result[:timestamp]}"
    end

    desc "up [VERSION]", "Run pending migrations"
    method_option :version, aliases: "-v", type: :string, desc: "Target version"
    method_option :dry_run, aliases: "-n", type: :boolean, default: false,
                  desc: "Show what would be migrated without executing"
    method_option :no_transaction, type: :boolean, default: false,
                  desc: "Disable transactional migrations"
    def up(version = nil)
      env = options[:environment].to_sym
      path = options[:path] || Shujv::Migration::DEFAULT_MIGRATIONS_PATH

      Shujv::Database.connect(env)

      migration = Shujv::Migration.new(env, path)
      target_version = version || options[:version]

      result = migration.migrate(target_version, {
        dry_run: options[:dry_run],
        transactional: !options[:no_transaction]
      })

      if result.empty?
        say "No migrations to run", :yellow
      else
        if options[:dry_run]
          say "Dry run - would apply:", :yellow
        else
          say "Applied migrations:", :green
        end
        result.each do |m|
          say "  #{m[:version]} - #{m[:name]}"
        end
      end
    end

    desc "down [STEPS]", "Rollback migrations"
    method_option :steps, aliases: "-s", type: :numeric, default: 1,
                  desc: "Number of migrations to rollback"
    def down(steps = nil)
      env = options[:environment].to_sym
      path = options[:path] || Shujv::Migration::DEFAULT_MIGRATIONS_PATH

      Shujv::Database.connect(env)

      migration = Shujv::Migration.new(env, path)
      steps_to_rollback = steps ? steps.to_i : options[:steps]

      result = migration.rollback(steps_to_rollback)

      if result.empty?
        say "No migrations to rollback", :yellow
      else
        say "Rolled back migrations:", :green
        result.each do |m|
          say "  #{m[:version]} - #{m[:name]}"
        end
      end
    end

    desc "status", "Show migration status"
    def status
      env = options[:environment].to_sym
      path = options[:path] || Shujv::Migration::DEFAULT_MIGRATIONS_PATH

      Shujv::Database.connect(env)

      migration = Shujv::Migration.new(env, path)
      status = migration.status

      say "Migration Status", :bold
      say "=" * 50
      say "Current version: #{status[:current_version] || 'none'}"
      say "Applied: #{status[:applied_count]}"
      say "Pending: #{status[:pending_count]}"

      if status[:pending_count] > 0
        say "\nPending Migrations:", :yellow
        status[:pending].each do |m|
          say "  #{m[:version]} - #{m[:name]}"
        end
      end

      if status[:applied_count] > 0
        say "\nApplied Migrations:", :green
        status[:applied].last(10).each do |m|
          marker = m[:orphaned] ? " [ORPHANED]" : ""
          say "  #{m[:version]} - #{m[:name]}#{marker}"
        end
      end
    end

    desc "check", "Check for migration conflicts"
    def check
      env = options[:environment].to_sym
      path = options[:path] || Shujv::Migration::DEFAULT_MIGRATIONS_PATH

      Shujv::Database.connect(env)

      migration = Shujv::Migration.new(env, path)
      conflicts = migration.check_conflicts

      if conflicts.empty?
        say "No conflicts detected", :green
      else
        say "Conflicts detected:", :red
        conflicts.each do |c|
          say "  #{c[:version]}: #{c[:message]}"
        end
        exit 1
      end
    end
  end

  class BackupCLI < Thor
    class_option :environment, aliases: "-e", type: :string, default: "default"
    class_option :path, type: :string, desc: "Backup storage path"

    desc "create [STRATEGY]", "Create a database backup"
    method_option :strategy, aliases: "-s", type: :string, default: "full",
                  desc: "Backup strategy (full, incremental, differential)"
    method_option :tables, aliases: "-t", type: :array, desc: "Specific tables to backup"
    method_option :no_compression, type: :boolean, default: false, desc: "Disable compression"
    def create(strategy = nil)
      env = options[:environment].to_sym
      path = options[:path] || Shujv::Backup::DEFAULT_BACKUP_PATH
      backup_strategy = (strategy || options[:strategy]).to_sym

      Shujv::Database.connect(env)

      backup = Shujv::Backup.new(env, path)
      backup.compression_level = Zlib::NO_COMPRESSION if options[:no_compression]

      result = backup.create(backup_strategy, {
        tables: options[:tables]
      })

      say "Backup created:", :green
      say "  ID: #{result[:id]}"
      say "  Strategy: #{result[:strategy]}"
      say "  Timestamp: #{result[:timestamp]}"
      say "  Path: #{result[:path]}"
    end

    desc "list", "List all backups"
    method_option :strategy, aliases: "-s", type: :string, desc: "Filter by strategy"
    method_option :limit, aliases: "-l", type: :numeric, desc: "Limit number of results"
    def list
      env = options[:environment].to_sym
      path = options[:path] || Shujv::Backup::DEFAULT_BACKUP_PATH

      backup = Shujv::Backup.new(env, path)
      backups = backup.list({
        strategy: options[:strategy],
        limit: options[:limit]
      })

      if backups.empty?
        say "No backups found", :yellow
        return
      end

      say "Backups:", :bold
      backups.each do |b|
        size = format_size(b[:size])
        status_color = b[:valid] ? :green : :red
        status = b[:valid] ? "VALID" : "INVALID"
        say "\n  #{b[:id]}", :green
        say "    Timestamp: #{b[:timestamp]}"
        say "    Strategy: #{b[:strategy]}"
        say "    Size: #{size}"
        say "    Status: #{status}", status_color
      end
    end

    desc "verify BACKUP_ID", "Verify backup integrity"
    def verify(backup_id)
      env = options[:environment].to_sym
      path = options[:path] || Shujv::Backup::DEFAULT_BACKUP_PATH

      backup = Shujv::Backup.new(env, path)
      backup_info = backup.find(backup_id)

      unless backup_info
        say "Backup not found: #{backup_id}", :red
        exit 1
      end

      if backup.verify_integrity(backup_info[:path])
        say "Backup integrity verified: #{backup_id}", :green
      else
        say "Backup integrity check FAILED: #{backup_id}", :red
        exit 1
      end
    end

    desc "cleanup", "Clean up old backups"
    method_option :keep, aliases: "-k", type: :numeric, default: 10,
                  desc: "Number of backups to keep"
    method_option :older_than, type: :string, desc: "Delete backups older than (e.g., '30 days ago')"
    method_option :dry_run, aliases: "-n", type: :boolean, default: false,
                  desc: "Show what would be deleted without executing"
    def cleanup
      env = options[:environment].to_sym
      path = options[:path] || Shujv::Backup::DEFAULT_BACKUP_PATH

      backup = Shujv::Backup.new(env, path)

      result = backup.cleanup({
        keep: options[:keep],
        older_than: options[:older_than],
        dry_run: options[:dry_run]
      })

      if result.empty?
        say "No backups to clean up", :yellow
      else
        if options[:dry_run]
          say "Dry run - would delete:", :yellow
        else
          say "Deleted backups:", :green
        end
        result.each do |b|
          say "  #{b[:id]} - #{b[:timestamp]}"
        end
      end
    end

    no_commands do
      def format_size(bytes)
        return "0 B" if bytes == 0

        units = %w[B KB MB GB TB]
        exp = (Math.log(bytes) / Math.log(1024)).to_i
        exp = [exp, units.size - 1].min
        size = bytes.to_f / (1024**exp)
        "%.2f %s" % [size, units[exp]]
      end
    end
  end

  class RestoreCLI < Thor
    class_option :environment, aliases: "-e", type: :string, default: "default"
    class_option :backup_path, type: :string, desc: "Backup storage path"

    desc "backup BACKUP_ID", "Restore from a specific backup"
    method_option :tables, aliases: "-t", type: :array, desc: "Specific tables to restore"
    method_option :force, aliases: "-f", type: :boolean, default: false,
                  desc: "Force restore (drop existing tables first)"
    method_option :dry_run, aliases: "-n", type: :boolean, default: false,
                  desc: "Show what would be restored without executing"
    def backup(backup_id)
      env = options[:environment].to_sym
      backup_path = options[:backup_path] || Shujv::Backup::DEFAULT_BACKUP_PATH

      Shujv::Database.connect(env)

      restore = Shujv::Restore.new(env, backup_path)

      result = restore.restore(backup_id, {
        tables: options[:tables],
        force: options[:force],
        dry_run: options[:dry_run]
      })

      if result[:dry_run]
        say "Dry run - restore preview complete", :yellow
      else
        say "Restore completed:", :green
        say "  Backup ID: #{result[:backup_id]}"
        say "  Strategy: #{result[:strategy]}"
        say "  Timestamp: #{result[:timestamp]}"
        if result[:tables]&.any?
          say "  Tables: #{result[:tables].join(', ')}"
        end
        if result[:keys_count]
          say "  Keys: #{result[:keys_count]}"
        end
      end
    end

    desc "time TIME", "Restore from backup near a specific time"
    method_option :tolerance, aliases: "-T", type: :numeric, default: 3600,
                  desc: "Time tolerance in seconds (default: 3600 = 1 hour)"
    method_option :tables, aliases: "-t", type: :array, desc: "Specific tables to restore"
    method_option :force, aliases: "-f", type: :boolean, default: false,
                  desc: "Force restore (drop existing tables first)"
    def time(time_str)
      env = options[:environment].to_sym
      backup_path = options[:backup_path] || Shujv::Backup::DEFAULT_BACKUP_PATH

      Shujv::Database.connect(env)

      restore = Shujv::Restore.new(env, backup_path)

      result = restore.restore_by_time(time_str, {
        tolerance: options[:tolerance],
        tables: options[:tables],
        force: options[:force]
      })

      say "Restore completed:", :green
      say "  Backup ID: #{result[:backup_id]}"
      say "  Strategy: #{result[:strategy]}"
      say "  Timestamp: #{result[:timestamp]}"
    end

    desc "list", "List available restore points"
    method_option :strategy, aliases: "-s", type: :string, desc: "Filter by strategy"
    method_option :limit, aliases: "-l", type: :numeric, desc: "Limit number of results"
    def list
      env = options[:environment].to_sym
      backup_path = options[:backup_path] || Shujv::Backup::DEFAULT_BACKUP_PATH

      restore = Shujv::Restore.new(env, backup_path)
      points = restore.list_available_restore_points({
        strategy: options[:strategy],
        limit: options[:limit]
      })

      if points.empty?
        say "No restore points available", :yellow
        return
      end

      say "Available Restore Points:", :bold
      points.each do |p|
        size = format_size(p[:size])
        status_color = p[:valid] ? :green : :red
        say "\n  ID: #{p[:id]}", :green
        say "    Created: #{p[:created_at]}"
        say "    Strategy: #{p[:strategy]}"
        say "    Size: #{size}"
        say "    Valid: #{p[:valid]}", status_color
      end
    end

    no_commands do
      def format_size(bytes)
        return "0 B" if bytes == 0

        units = %w[B KB MB GB TB]
        exp = (Math.log(bytes) / Math.log(1024)).to_i
        exp = [exp, units.size - 1].min
        size = bytes.to_f / (1024**exp)
        "%.2f %s" % [size, units[exp]]
      end
    end
  end

  class ScheduleCLI < Thor
    class_option :environment, aliases: "-e", type: :string, default: "default"
    class_option :schedule_file, type: :string, desc: "Schedule file path"
    class_option :schedule_config, type: :string, desc: "Schedule config path"

    desc "add TYPE", "Add a scheduled job"
    method_option :type, aliases: "-t", type: :string, required: true,
                  desc: "Job type (backup, cleanup)"
    method_option :cron, aliases: "-c", type: :string, required: true,
                  desc: "Cron expression (e.g., '0 2 * * *')"
    method_option :strategy, aliases: "-s", type: :string, default: "full",
                  desc: "Backup strategy (for backup jobs)"
    method_option :keep, aliases: "-k", type: :numeric, default: 10,
                  desc: "Number of backups to keep"
    def add(type = nil)
      env = options[:environment].to_sym
      job_type = (type || options[:type]).to_sym

      scheduler = Shujv::Scheduler.new(
        env,
        options[:schedule_file],
        options[:schedule_config]
      )

      job = case job_type
            when :backup
              scheduler.add_backup_job({
                strategy: options[:strategy],
                cron: options[:cron],
                keep: options[:keep],
                environment: env
              })
            when :cleanup
              scheduler.add_cleanup_job({
                cron: options[:cron],
                keep: options[:keep],
                environment: env
              })
            else
              say "Unknown job type: #{job_type}", :red
              exit 1
            end

      say "Scheduled job added:", :green
      say "  ID: #{job[:id]}"
      say "  Type: #{job[:type]}"
      say "  Cron: #{job[:cron]}"
    end

    desc "remove JOB_ID", "Remove a scheduled job"
    def remove(job_id)
      env = options[:environment].to_sym

      scheduler = Shujv::Scheduler.new(
        env,
        options[:schedule_file],
        options[:schedule_config]
      )

      if scheduler.remove_job(job_id)
        say "Job removed: #{job_id}", :green
      else
        say "Job not found: #{job_id}", :red
        exit 1
      end
    end

    desc "list", "List all scheduled jobs"
    def list
      env = options[:environment].to_sym

      scheduler = Shujv::Scheduler.new(
        env,
        options[:schedule_file],
        options[:schedule_config]
      )

      jobs = scheduler.list_jobs

      if jobs.empty?
        say "No scheduled jobs", :yellow
        return
      end

      say "Scheduled Jobs:", :bold
      jobs.each do |job|
        status = job["enabled"] ? "ENABLED" : "DISABLED"
        color = job["enabled"] ? :green : :yellow
        say "\n  #{job['id']}", color
        say "    Type: #{job['type']}"
        say "    Cron: #{job['cron']}"
        say "    Status: #{status}", color
      end
    end

    desc "enable JOB_ID", "Enable a scheduled job"
    def enable(job_id)
      env = options[:environment].to_sym

      scheduler = Shujv::Scheduler.new(
        env,
        options[:schedule_file],
        options[:schedule_config]
      )

      if scheduler.enable_job(job_id)
        say "Job enabled: #{job_id}", :green
      else
        say "Job not found: #{job_id}", :red
        exit 1
      end
    end

    desc "disable JOB_ID", "Disable a scheduled job"
    def disable(job_id)
      env = options[:environment].to_sym

      scheduler = Shujv::Scheduler.new(
        env,
        options[:schedule_file],
        options[:schedule_config]
      )

      if scheduler.disable_job(job_id)
        say "Job disabled: #{job_id}", :yellow
      else
        say "Job not found: #{job_id}", :red
        exit 1
      end
    end

    desc "update", "Update system crontab"
    def update
      env = options[:environment].to_sym

      scheduler = Shujv::Scheduler.new(
        env,
        options[:schedule_file],
        options[:schedule_config]
      )

      if scheduler.update_cron
        say "Crontab updated successfully", :green
      else
        say "Failed to update crontab", :red
        exit 1
      end
    end

    desc "clear", "Clear scheduled jobs from crontab"
    def clear
      env = options[:environment].to_sym

      scheduler = Shujv::Scheduler.new(
        env,
        options[:schedule_file],
        options[:schedule_config]
      )

      if scheduler.clear_cron
        say "Crontab cleared", :yellow
      else
        say "Failed to clear crontab", :red
        exit 1
      end
    end

    desc "show", "Show generated crontab content"
    def show
      env = options[:environment].to_sym

      scheduler = Shujv::Scheduler.new(
        env,
        options[:schedule_file],
        options[:schedule_config]
      )

      content = scheduler.show_cron

      if content
        say "Generated Crontab:", :bold
        say content
      else
        say "No crontab generated", :yellow
      end
    end
  end
end
