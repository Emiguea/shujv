# frozen_string_literal: true

require "zlib"
require "json"
require "digest"
require "fileutils"
require "securerandom"
require "open3"

module Shujv
  class Backup
    DEFAULT_BACKUP_PATH = "db/backups"
    MAX_CHUNK_SIZE = 100 * 1024 * 1024

    STRATEGIES = %i[full incremental differential].freeze
    COMPRESSION_LEVELS = { none: 0, fastest: 1, default: 6, best: 9 }.freeze

    attr_reader :environment
    attr_reader :backup_path
    attr_accessor :compression_level
    attr_accessor :chunk_size

    def initialize(environment = :default, backup_path = nil)
      @environment = environment
      @backup_path = backup_path || DEFAULT_BACKUP_PATH
      @compression_level = Zlib::DEFAULT_COMPRESSION
      @chunk_size = MAX_CHUNK_SIZE
    end

    def create(strategy = :full, options = {})
      strategy = strategy.to_sym
      validate_strategy(strategy)

      timestamp = Time.now.strftime("%Y%m%d%H%M%S")
      backup_id = generate_backup_id
      backup_dir = File.join(@backup_path, @environment.to_s, timestamp)

      FileUtils.mkdir_p(backup_dir)

      metadata = {
        id: backup_id,
        environment: @environment,
        strategy: strategy,
        timestamp: timestamp,
        created_at: Time.now.iso8601,
        compression: compression_enabled?,
        chunks: [],
        checksums: {}
      }

      config = Shujv.configuration[@environment]
      adapter = config[:adapter].to_s

      begin
        case adapter
        when "mysql", "mysql2"
          backup_mysql(backup_dir, metadata, strategy, options)
        when "postgresql", "pg"
          backup_postgresql(backup_dir, metadata, strategy, options)
        when "redis"
          backup_redis(backup_dir, metadata, strategy, options)
        else
          raise BackupError, "Unsupported adapter: #{adapter}"
        end

        metadata_path = File.join(backup_dir, "metadata.json")
        File.write(metadata_path, JSON.pretty_generate(metadata))

        Shujv.logger.info("Backup created: #{backup_id} (#{strategy})")

        {
          id: backup_id,
          path: backup_dir,
          metadata: metadata,
          strategy: strategy,
          timestamp: timestamp
        }
      rescue => e
        FileUtils.rm_rf(backup_dir) if Dir.exist?(backup_dir)
        Shujv.logger.error("Backup failed: #{e.message}")
        raise BackupError, "Backup failed: #{e.message}"
      end
    end

    def list(options = {})
      env_path = File.join(@backup_path, @environment.to_s)
      return [] unless Dir.exist?(env_path)

      backups = Dir.glob(File.join(env_path, "*")).select do |path|
        File.directory?(path) && File.exist?(File.join(path, "metadata.json"))
      end

      backups = backups.map do |path|
        metadata = load_metadata(path)
        next unless metadata

        {
          id: metadata["id"],
          path: path,
          strategy: metadata["strategy"]&.to_sym,
          timestamp: metadata["timestamp"],
          created_at: metadata["created_at"],
          size: calculate_backup_size(path),
          valid: verify_integrity(path, quiet: true)
        }
      end.compact

      if options[:strategy]
        backups = backups.select { |b| b[:strategy] == options[:strategy].to_sym }
      end

      if options[:limit]
        backups = backups.first(options[:limit].to_i)
      end

      backups.sort_by { |b| b[:timestamp] }.reverse
    end

    def find(backup_id)
      env_path = File.join(@backup_path, @environment.to_s)
      return nil unless Dir.exist?(env_path)

      Dir.glob(File.join(env_path, "*")).each do |path|
        next unless File.directory?(path)
        metadata_path = File.join(path, "metadata.json")
        next unless File.exist?(metadata_path)

        metadata = JSON.parse(File.read(metadata_path))
        if metadata["id"] == backup_id
          return {
            id: backup_id,
            path: path,
            metadata: metadata,
            strategy: metadata["strategy"]&.to_sym,
            timestamp: metadata["timestamp"],
            size: calculate_backup_size(path)
          }
        end
      end

      nil
    end

    def find_by_time(time_str, tolerance = 3600)
      target_time = Time.parse(time_str)
      backups = list

      best_match = nil
      best_diff = nil

      backups.each do |backup|
        backup_time = Time.parse(backup[:created_at])
        diff = (backup_time - target_time).abs

        next if diff > tolerance

        if best_diff.nil? || diff < best_diff
          best_diff = diff
          best_match = backup
        end
      end

      best_match
    end

    def verify_integrity(backup_path, options = {})
      quiet = options[:quiet] || false
      metadata_path = File.join(backup_path, "metadata.json")

      unless File.exist?(metadata_path)
        Shujv.logger.error("Metadata file missing") unless quiet
        return false
      end

      metadata = JSON.parse(File.read(metadata_path))
      checksums = metadata["checksums"] || {}

      checksums.each do |filename, expected_checksum|
        file_path = File.join(backup_path, filename)

        unless File.exist?(file_path)
          Shujv.logger.error("Missing file: #{filename}") unless quiet
          return false
        end

        actual_checksum = Digest::SHA256.file(file_path).hexdigest
        if actual_checksum != expected_checksum
          Shujv.logger.error("Checksum mismatch: #{filename}") unless quiet
          return false
        end
      end

      Shujv.logger.info("Backup integrity verified: #{backup_path}") unless quiet
      true
    end

    def cleanup(options = {})
      keep = options[:keep] || 10
      older_than = options[:older_than]
      dry_run = options[:dry_run] || false

      backups = list

      to_delete = if older_than
        cutoff = Time.parse(older_than)
        backups.select { |b| Time.parse(b[:created_at]) < cutoff }
      else
        backups.drop(keep)
      end

      if dry_run
        Shujv.logger.info("Dry run - would delete:")
        to_delete.each { |b| Shujv.logger.info("  #{b[:id]} - #{b[:timestamp]}") }
        return to_delete
      end

      deleted = []
      to_delete.each do |backup|
        if File.exist?(backup[:path])
          FileUtils.rm_rf(backup[:path])
          deleted << backup
          Shujv.logger.info("Deleted backup: #{backup[:id]}")
        end
      end

      deleted
    end

    private

    def validate_strategy(strategy)
      unless STRATEGIES.include?(strategy)
        raise BackupError, "Invalid strategy: #{strategy}. Valid: #{STRATEGIES.join(', ')}"
      end
    end

    def generate_backup_id
      SecureRandom.uuid
    end

    def compression_enabled?
      @compression_level != Zlib::NO_COMPRESSION
    end

    def backup_mysql(backup_dir, metadata, strategy, options)
      config = Shujv.configuration[@environment]
      database = config[:database]

      base_backup = find_base_backup(strategy) if strategy != :full

      tables = options[:tables] || list_mysql_tables(config)

      tables.each do |table|
        need_backup = if strategy == :full
          true
        elsif base_backup
          table_modified_since?(config, table, base_backup[:created_at])
        else
          true
        end

        next unless need_backup

        table_file = File.join(backup_dir, "#{table}.sql")
        dump_mysql_table(config, table, table_file)

        process_backup_file(table_file, metadata, "#{table}.sql")
      end

      metadata[:tables] = tables
      metadata[:base_backup_id] = base_backup[:id] if base_backup
    end

    def backup_postgresql(backup_dir, metadata, strategy, options)
      config = Shujv.configuration[@environment]
      database = config[:database]

      base_backup = find_base_backup(strategy) if strategy != :full

      tables = options[:tables] || list_postgresql_tables(config)

      tables.each do |table|
        need_backup = if strategy == :full
          true
        elsif base_backup
          table_modified_since?(config, table, base_backup[:created_at])
        else
          true
        end

        next unless need_backup

        table_file = File.join(backup_dir, "#{table}.sql")
        dump_postgresql_table(config, table, table_file)

        process_backup_file(table_file, metadata, "#{table}.sql")
      end

      metadata[:tables] = tables
      metadata[:base_backup_id] = base_backup[:id] if base_backup
    end

    def backup_redis(backup_dir, metadata, strategy, options)
      conn = Database.connection(@environment)
      base_backup = find_base_backup(strategy) if strategy != :full

      all_keys = conn.keys("*")

      keys_to_backup = if strategy == :full || !base_backup
        all_keys
      else
        last_backup_time = Time.parse(base_backup[:created_at])
        all_keys.select do |key|
          key_modified_since?(conn, key, last_backup_time)
        end
      end

      return if keys_to_backup.empty?

      redis_data = {}
      keys_to_backup.each do |key|
        type = conn.type(key)
        redis_data[key] = {
          type: type,
          value: get_redis_value(conn, key, type)
        }
      end

      data_file = File.join(backup_dir, "redis_data.json")
      File.write(data_file, JSON.pretty_generate(redis_data))

      process_backup_file(data_file, metadata, "redis_data.json")

      metadata[:keys_count] = keys_to_backup.size
      metadata[:base_backup_id] = base_backup[:id] if base_backup
    end

    def process_backup_file(filepath, metadata, filename)
      if compression_enabled?
        compressed_file = "#{filepath}.gz"
        compress_file(filepath, compressed_file)
        File.delete(filepath)
        filepath = compressed_file
        filename = "#{filename}.gz"
      end

      checksum = Digest::SHA256.file(filepath).hexdigest
      metadata[:checksums][filename] = checksum

      file_size = File.size(filepath)
      if file_size > @chunk_size
        chunks = split_into_chunks(filepath, filename, metadata)
        metadata[:chunks] += chunks
        File.delete(filepath)
      end
    end

    def compress_file(source, destination)
      Zlib::GzipWriter.open(destination, @compression_level) do |gz|
        File.open(source, "rb") do |file|
          while chunk = file.read(1024 * 1024)
            gz.write(chunk)
          end
        end
      end
    end

    def split_into_chunks(filepath, filename, metadata)
      chunks = []
      chunk_num = 0
      chunk_prefix = "#{filename}.part"

      File.open(filepath, "rb") do |file|
        while chunk = file.read(@chunk_size)
          chunk_filename = "#{chunk_prefix}#{chunk_num}"
          chunk_path = File.join(File.dirname(filepath), chunk_filename)
          File.write(chunk_path, chunk)

          chunks << {
            filename: chunk_filename,
            original: filename,
            index: chunk_num,
            size: chunk.size,
            checksum: Digest::SHA256.hexdigest(chunk)
          }

          chunk_num += 1
        end
      end

      chunks
    end

    def find_base_backup(strategy)
      backups = list

      if strategy == :incremental
        return backups.first
      elsif strategy == :differential
        full_backups = backups.select { |b| b[:strategy] == :full }
        return full_backups.first
      end

      nil
    end

    def list_mysql_tables(config)
      conn = Database.connection(@environment)
      conn.tables
    end

    def list_postgresql_tables(config)
      conn = Database.connection(@environment)
      conn.tables
    end

    def dump_mysql_table(config, table, output_file)
      needs_creds = config[:password] && !CredentialManager.check_home_credentials("mysql")

      if needs_creds
        CredentialManager.with_mysql_config(config) do |cnf_file|
          cmd = build_mysqldump_command(config, table, cnf_file)
          execute_dump_command(cmd, output_file)
        end
      else
        cmd = build_mysqldump_command(config, table)
        execute_dump_command(cmd, output_file)
      end
    end

    def dump_postgresql_table(config, table, output_file)
      needs_creds = config[:password] && !CredentialManager.check_home_credentials("postgresql")

      if needs_creds
        CredentialManager.with_pgpass_file(config) do
          cmd = build_pg_dump_command(config, table)
          execute_dump_command(cmd, output_file)
        end
      else
        cmd = build_pg_dump_command(config, table)
        execute_dump_command(cmd, output_file)
      end
    end

    def build_mysqldump_command(config, table, defaults_file = nil)
      cmd = ["mysqldump"]

      if defaults_file
        cmd << "--defaults-extra-file=#{defaults_file}"
      else
        cmd << "-h" << config[:host] if config[:host]
        cmd << "-P" << config[:port].to_s if config[:port]
        cmd << "-u" << config[:username] if config[:username]
      end

      cmd << "--single-transaction"
      cmd << "--quick"
      cmd << config[:database]
      cmd << table
      cmd
    end

    def build_pg_dump_command(config, table)
      cmd = ["pg_dump"]
      cmd << "-h" << config[:host] if config[:host]
      cmd << "-p" << config[:port].to_s if config[:port]
      cmd << "-U" << config[:username] if config[:username]
      cmd << "-d" << config[:database]
      cmd << "-t" << table
      cmd << "--no-owner"
      cmd << "--no-privileges"

      cmd
    end

    def execute_dump_command(cmd, output_file)
      if cmd.is_a?(Array) && cmd[0].is_a?(Hash)
        env = cmd[0]
        args = cmd[1..-1].flatten
        Open3.popen3(env, *args) do |stdin, stdout, stderr, wait_thr|
          File.open(output_file, "wb") { |f| f.write(stdout.read) }
          exit_status = wait_thr.value
          unless exit_status.success?
            error = stderr.read
            raise BackupError, "Dump failed: #{error}"
          end
        end
      else
        Open3.popen3(*cmd) do |stdin, stdout, stderr, wait_thr|
          File.open(output_file, "wb") { |f| f.write(stdout.read) }
          exit_status = wait_thr.value
          unless exit_status.success?
            error = stderr.read
            raise BackupError, "Dump failed: #{error}"
          end
        end
      end
    end

    def table_modified_since?(config, table, since_time)
      true
    end

    def key_modified_since?(conn, key, since_time)
      true
    end

    def get_redis_value(conn, key, type)
      case type
      when "string" then conn.get(key)
      when "list" then conn.lrange(key, 0, -1)
      when "set" then conn.smembers(key)
      when "zset" then conn.zrange(key, 0, -1, with_scores: true)
      when "hash" then conn.hgetall(key)
      else nil
      end
    end

    def load_metadata(path)
      metadata_path = File.join(path, "metadata.json")
      return nil unless File.exist?(metadata_path)

      JSON.parse(File.read(metadata_path))
    rescue JSON::ParserError
      nil
    end

    def calculate_backup_size(path)
      return 0 unless Dir.exist?(path)

      Dir.glob(File.join(path, "**/*")).inject(0) do |sum, file|
        File.file?(file) ? sum + File.size(file) : sum
      end
    end
  end
end
