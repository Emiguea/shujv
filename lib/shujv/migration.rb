# frozen_string_literal: true

require "active_record"
require "fileutils"
require "securerandom"

module Shujv
  class Migration
    DEFAULT_MIGRATIONS_PATH = "db/migrate"
    SCHEMA_TABLE = "schema_migrations"
    AR_INTERNAL_TABLE = "ar_internal_metadata"

    attr_reader :migrations_path
    attr_reader :environment

    def initialize(environment = :default, migrations_path = nil)
      @environment = environment
      @migrations_path = migrations_path || DEFAULT_MIGRATIONS_PATH
      @applied_migrations = nil
    end

    def generate(name, type = :create_table, options = {})
      timestamp = Time.now.strftime("%Y%m%d%H%M%S")
      class_name = camelize(name)
      filename = "#{timestamp}_#{underscore(name)}.rb"
      filepath = File.join(@migrations_path, filename)

      FileUtils.mkdir_p(@migrations_path)

      content = generate_migration_template(class_name, type, options)

      File.write(filepath, content)
      Shujv.logger.info("Generated migration: #{filename}")

      { timestamp: timestamp, filename: filename, filepath: filepath }
    end

    def migrate(version = nil, options = {})
      target_version = version ? version.to_i : nil
      dry_run = options[:dry_run] || false
      transactional = options[:transactional] != false

      migrations = pending_migrations

      if migrations.empty?
        Shujv.logger.info("No pending migrations")
        return []
      end

      if target_version
        migrations = migrations.select do |m|
          if current_version
            target_version > current_version ? m[:version] <= target_version : m[:version] >= target_version
          else
            m[:version] <= target_version
          end
        end
      end

      conflicts = check_conflicts(migrations)
      unless conflicts.empty?
        raise ConflictError, "Migration conflicts detected: #{conflicts.map { |c| c[:message] }.join(', ')}"
      end

      if dry_run
        Shujv.logger.info("Dry run - would apply:")
        migrations.each { |m| Shujv.logger.info("  #{m[:version]} - #{m[:name]}") }
        return migrations
      end

      applied = []
      begin
        if transactional && !redis?
          Database.with_transaction(@environment) do
            migrations.each do |migration|
              apply_migration(migration)
              applied << migration
            end
          end
        else
          migrations.each do |migration|
            apply_migration(migration)
            applied << migration
          end
        end
      rescue => e
        Shujv.logger.error("Migration failed at #{applied.last&.dig(:version)}: #{e.message}")
        raise MigrationError, "Migration failed: #{e.message}"
      end

      applied
    end

    def rollback(steps = 1)
      applied = applied_migrations.last(steps)

      if applied.empty?
        Shujv.logger.info("No migrations to rollback")
        return []
      end

      rolled_back = []
      applied.reverse.each do |migration|
        rollback_migration(migration)
        rolled_back << migration
      end

      rolled_back
    end

    def status
      {
        current_version: current_version,
        pending_count: pending_migrations.count,
        applied_count: applied_migrations.count,
        pending: pending_migrations,
        applied: applied_migrations
      }
    end

    def check_conflicts(migrations = nil)
      migrations ||= pending_migrations
      conflicts = []

      applied_versions = applied_migrations.map { |m| m[:version] }.to_set

      migrations.each do |migration|
        if applied_versions.include?(migration[:version])
          conflicts << {
            version: migration[:version],
            type: :duplicate_version,
            message: "Migration #{migration[:version]} already applied"
          }
        end
      end

      timestamps = migrations.map { |m| m[:version] }
      if timestamps.size != timestamps.uniq.size
        duplicates = timestamps.group_by { |t| t }.select { |_, v| v.size > 1 }.keys
        duplicates.each do |dup|
          conflicts << {
            version: dup,
            type: :timestamp_collision,
            message: "Duplicate timestamp #{dup} in pending migrations"
          }
        end
      end

      conflicts
    end

    def pending_migrations
      applied = applied_versions
      all_migrations.select { |m| !applied.include?(m[:version]) }.sort_by { |m| m[:version] }
    end

    def applied_migrations
      return [] unless schema_table_exists?

      versions = schema_versions.sort
      versions.map do |version|
        migration = all_migrations.find { |m| m[:version] == version }
        if migration
          migration.merge(applied: true)
        else
          { version: version, name: "unknown", filepath: nil, applied: true, orphaned: true }
        end
      end
    end

    def current_version
      applied_versions.max
    end

    def all_migrations
      return [] unless Dir.exist?(@migrations_path)

      Dir.glob(File.join(@migrations_path, "*_*.rb")).map do |file|
        filename = File.basename(file)
        match = filename.match(/^(\d+)_(.+)\.rb$/)
        next unless match

        {
          version: match[1].to_i,
          name: match[2],
          filename: filename,
          filepath: file
        }
      end.compact.sort_by { |m| m[:version] }
    end

    private

    def generate_migration_template(class_name, type, options)
      table_name = options[:table_name] || underscore(class_name).pluralize

      case type
      when :create_table
        <<~MIGRATION
          class #{class_name} < ActiveRecord::Migration[7.0]
            def change
              create_table :#{table_name} do |t|
                # t.string :name
                # t.text :description
                # t.integer :status, default: 0
                # t.datetime :deleted_at

                t.timestamps
              end

              # add_index :#{table_name}, :name
            end
          end
        MIGRATION
      when :add_column
        column_name = options[:column_name] || "new_column"
        column_type = options[:column_type] || "string"
        <<~MIGRATION
          class #{class_name} < ActiveRecord::Migration[7.0]
            def change
              add_column :#{table_name}, :#{column_name}, :#{column_type}
              # add_index :#{table_name}, :#{column_name}
            end
          end
        MIGRATION
      when :remove_column
        column_name = options[:column_name] || "old_column"
        <<~MIGRATION
          class #{class_name} < ActiveRecord::Migration[7.0]
            def change
              remove_column :#{table_name}, :#{column_name}
            end
          end
        MIGRATION
      when :add_index
        column_name = options[:column_name] || "name"
        <<~MIGRATION
          class #{class_name} < ActiveRecord::Migration[7.0]
            def change
              add_index :#{table_name}, :#{column_name}
              # add_index :#{table_name}, [:column1, :column2], unique: true
            end
          end
        MIGRATION
      else
        <<~MIGRATION
          class #{class_name} < ActiveRecord::Migration[7.0]
            def change
              # Your migration code here
            end
          end
        MIGRATION
      end
    end

    def apply_migration(migration)
      if redis?
        apply_redis_migration(migration)
      else
        apply_ar_migration(migration)
      end
    end

    def apply_ar_migration(migration)
      load migration[:filepath]
      migration_class = Object.const_get(camelize(migration[:name]))

      migration_class.new.up
      record_version(migration[:version])

      Shujv.logger.info("Applied migration: #{migration[:version]} - #{migration[:name]}")
    end

    def apply_redis_migration(migration)
      load migration[:filepath]
      migration_class = Object.const_get(camelize(migration[:name]))
      instance = migration_class.new
      instance.instance_variable_set(:@redis, Database.connection(@environment))

      if instance.respond_to?(:up)
        instance.up
      elsif instance.respond_to?(:change)
        instance.change
      end

      record_version(migration[:version])
      Shujv.logger.info("Applied Redis migration: #{migration[:version]} - #{migration[:name]}")
    end

    def rollback_migration(migration)
      if redis?
        rollback_redis_migration(migration)
      else
        rollback_ar_migration(migration)
      end
    end

    def rollback_ar_migration(migration)
      return unless migration[:filepath] && File.exist?(migration[:filepath])

      load migration[:filepath]
      migration_class = Object.const_get(camelize(migration[:name]))

      migration_class.new.down
      remove_version(migration[:version])

      Shujv.logger.info("Rolled back migration: #{migration[:version]} - #{migration[:name]}")
    end

    def rollback_redis_migration(migration)
      return unless migration[:filepath] && File.exist?(migration[:filepath])

      load migration[:filepath]
      migration_class = Object.const_get(camelize(migration[:name]))
      instance = migration_class.new
      instance.instance_variable_set(:@redis, Database.connection(@environment))

      if instance.respond_to?(:down)
        instance.down
      end

      remove_version(migration[:version])
      Shujv.logger.info("Rolled back Redis migration: #{migration[:version]} - #{migration[:name]}")
    end

    def schema_table_exists?
      if redis?
        conn = Database.connection(@environment)
        conn.exists?("schema:versions")
      else
        conn = Database.connection(@environment)
        conn&.table_exists?(SCHEMA_TABLE)
      end
    end

    def create_schema_table!
      if redis?
        conn = Database.connection(@environment)
        conn.sadd("schema:versions", [])
      else
        conn = Database.connection(@environment)
        return if conn.table_exists?(SCHEMA_TABLE)

        conn.create_table SCHEMA_TABLE, id: false do |t|
          t.string :version, null: false
        end
        conn.add_index SCHEMA_TABLE, :version, unique: true, name: "unique_schema_migrations"

        unless conn.table_exists?(AR_INTERNAL_TABLE)
          conn.create_table AR_INTERNAL_TABLE, primary_key: :key, id: :string do |t|
            t.string :value
            t.datetime :created_at
            t.datetime :updated_at
          end
          now = Time.now
          conn.execute(
            "INSERT INTO #{AR_INTERNAL_TABLE} (key, value, created_at, updated_at) VALUES ('environment', '#{@environment}', '#{now.iso8601}', '#{now.iso8601}')"
          )
        end
      end
    end

    def schema_versions
      return [] unless schema_table_exists?

      if redis?
        conn = Database.connection(@environment)
        conn.smembers("schema:versions").map(&:to_i).sort
      else
        conn = Database.connection(@environment)
        conn.select_values("SELECT version FROM #{SCHEMA_TABLE} ORDER BY version").map(&:to_i)
      end
    end

    def record_version(version)
      create_schema_table! unless schema_table_exists?

      if redis?
        conn = Database.connection(@environment)
        conn.sadd("schema:versions", version.to_s)
      else
        conn = Database.connection(@environment)
        conn.execute("INSERT INTO #{SCHEMA_TABLE} (version) VALUES ('#{version}')")
      end
    end

    def remove_version(version)
      return unless schema_table_exists?

      if redis?
        conn = Database.connection(@environment)
        conn.srem("schema:versions", version.to_s)
      else
        conn = Database.connection(@environment)
        conn.execute("DELETE FROM #{SCHEMA_TABLE} WHERE version = '#{version}'")
      end
    end

    def applied_versions
      return [] unless schema_table_exists?
      schema_versions
    end

    def redis?
      config = Shujv.configuration[@environment]
      config && %w[redis].include?(config[:adapter].to_s)
    end

    def camelize(str)
      str.to_s.split('_').collect(&:capitalize).join
    end

    def underscore(str)
      str.to_s.gsub(/([A-Z]+)([A-Z][a-z])/, '\1_\2').gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
    end
  end
end
