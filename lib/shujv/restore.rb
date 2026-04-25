# frozen_string_literal: true

require "zlib"
require "json"
require "digest"
require "fileutils"
require "open3"

module Shujv
  class Restore
    attr_reader :environment
    attr_reader :backup_path

    def initialize(environment = :default, backup_path = nil)
      @environment = environment
      @backup_path = backup_path || Backup::DEFAULT_BACKUP_PATH
      @backup = Backup.new(environment, backup_path)
    end

    def restore(backup_id, options = {})
      backup = @backup.find(backup_id)
      raise RestoreError, "Backup not found: #{backup_id}" unless backup

      dry_run = options[:dry_run] || false
      force = options[:force] || false
      tables = options[:tables]

      Shujv.logger.info("Verifying backup integrity...")
      unless @backup.verify_integrity(backup[:path])
        raise RestoreError, "Backup integrity check failed"
      end

      metadata = JSON.parse(File.read(File.join(backup[:path], "metadata.json")))
      strategy = metadata["strategy"]&.to_sym

      work_dir = prepare_work_directory(backup[:path], metadata)

      begin
        config = Shujv.configuration[@environment]
        adapter = config[:adapter].to_s

        if dry_run
          Shujv.logger.info("Dry run - would restore:")
          if tables
            Shujv.logger.info("  Tables: #{tables.join(', ')}")
          else
            Shujv.logger.info("  Full database restore")
          end
          return { dry_run: true, backup_id: backup_id }
        end

        case adapter
        when "mysql", "mysql2"
          restore_mysql(work_dir, metadata, tables, force)
        when "postgresql", "pg"
          restore_postgresql(work_dir, metadata, tables, force)
        when "redis"
          restore_redis(work_dir, metadata, force)
        else
          raise RestoreError, "Unsupported adapter: #{adapter}"
        end

        rebuild_indexes_and_triggers(adapter)

        Shujv.logger.info("Restore completed: #{backup_id}")

        {
          backup_id: backup_id,
          strategy: strategy,
          timestamp: metadata["timestamp"],
          tables: metadata["tables"] || [],
          keys_count: metadata["keys_count"]
        }
      ensure
        FileUtils.rm_rf(work_dir) if work_dir && Dir.exist?(work_dir)
      end
    end

    def restore_by_time(time_str, options = {})
      tolerance = options[:tolerance] || 3600
      backup = @backup.find_by_time(time_str, tolerance)

      unless backup
        raise RestoreError, "No backup found near #{time_str} (tolerance: #{tolerance}s)"
      end

      Shujv.logger.info("Found backup: #{backup[:id]} (created at #{backup[:created_at]})")

      restore(backup[:id], options)
    end

    def list_available_restore_points(options = {})
      backups = @backup.list(options)
      backups.map do |backup|
        {
          id: backup[:id],
          timestamp: backup[:timestamp],
          created_at: backup[:created_at],
          strategy: backup[:strategy],
          size: backup[:size],
          valid: backup[:valid]
        }
      end
    end

    def verify_and_prepare(backup_id)
      backup = @backup.find(backup_id)
      raise RestoreError, "Backup not found: #{backup_id}" unless backup

      unless @backup.verify_integrity(backup[:path])
        raise RestoreError, "Backup integrity check failed"
      end

      metadata = JSON.parse(File.read(File.join(backup[:path], "metadata.json")))

      {
        backup: backup,
        metadata: metadata,
        ready: true
      }
    end

    private

    def prepare_work_directory(backup_dir, metadata)
      work_dir = File.join(Dir.tmpdir, "shujv_restore_#{Time.now.to_i}_#{SecureRandom.hex(4)}")
      FileUtils.mkdir_p(work_dir)

      chunks = metadata["chunks"] || []
      if chunks.any?
        reassemble_chunks(backup_dir, work_dir, chunks)
      end

      Dir.glob(File.join(backup_dir, "*")).each do |file|
        next if File.directory?(file)
        next if File.basename(file) == "metadata.json"
        next if chunks.any? { |c| c[:filename] == File.basename(file) }

        dest = File.join(work_dir, File.basename(file))
        FileUtils.cp(file, dest)
      end

      Dir.glob(File.join(work_dir, "*.gz")).each do |gz_file|
        decompress_file(gz_file)
      end

      work_dir
    end

    def reassemble_chunks(backup_dir, work_dir, chunks)
      grouped = chunks.group_by { |c| c[:original] }

      grouped.each do |original, file_chunks|
        sorted_chunks = file_chunks.sort_by { |c| c[:index] }
        output_path = File.join(work_dir, original)

        File.open(output_path, "wb") do |output|
          sorted_chunks.each do |chunk|
            chunk_path = File.join(backup_dir, chunk[:filename])
            chunk_data = File.binread(chunk_path)

            actual_checksum = Digest::SHA256.hexdigest(chunk_data)
            if actual_checksum != chunk[:checksum]
              raise RestoreError, "Chunk #{chunk[:filename]} checksum mismatch"
            end

            output.write(chunk_data)
          end
        end
      end
    end

    def decompress_file(gz_file)
      output_file = gz_file.sub(/\.gz$/, "")

      Zlib::GzipReader.open(gz_file) do |gz|
        File.open(output_file, "wb") do |out|
          while chunk = gz.read(1024 * 1024)
            out.write(chunk)
          end
        end
      end

      File.delete(gz_file)
    end

    def restore_mysql(work_dir, metadata, tables, force)
      config = Shujv.configuration[@environment]
      sql_files = Dir.glob(File.join(work_dir, "*.sql"))

      backup_tables = metadata["tables"] || []
      tables_to_restore = tables || backup_tables

      sql_files.each do |sql_file|
        table_name = File.basename(sql_file, ".sql")

        next unless tables_to_restore.include?(table_name)

        if force
          drop_mysql_table(config, table_name)
        end

        execute_mysql_sql(config, sql_file)
        Shujv.logger.info("Restored table: #{table_name}")
      end
    end

    def restore_postgresql(work_dir, metadata, tables, force)
      config = Shujv.configuration[@environment]
      sql_files = Dir.glob(File.join(work_dir, "*.sql"))

      backup_tables = metadata["tables"] || []
      tables_to_restore = tables || backup_tables

      sql_files.each do |sql_file|
        table_name = File.basename(sql_file, ".sql")

        next unless tables_to_restore.include?(table_name)

        if force
          drop_postgresql_table(config, table_name)
        end

        execute_postgresql_sql(config, sql_file)
        Shujv.logger.info("Restored table: #{table_name}")
      end
    end

    def restore_redis(work_dir, metadata, force)
      conn = Database.connection(@environment)
      data_file = File.join(work_dir, "redis_data.json")

      unless File.exist?(data_file)
        raise RestoreError, "Redis data file not found in backup"
      end

      redis_data = JSON.parse(File.read(data_file))

      redis_data.each do |key, data|
        if force
          conn.del(key)
        end

        type = data["type"]
        value = data["value"]

        restore_redis_key(conn, key, type, value)
      end

      Shujv.logger.info("Restored #{redis_data.size} keys to Redis")
    end

    def restore_redis_key(conn, key, type, value)
      case type
      when "string"
        conn.set(key, value)
      when "list"
        value.each { |item| conn.rpush(key, item) }
      when "set"
        value.each { |item| conn.sadd(key, item) }
      when "zset"
        value.each do |(member, score)|
          conn.zadd(key, score, member)
        end
      when "hash"
        conn.hset(key, value)
      end
    end

    def drop_mysql_table(config, table_name)
      conn = Database.connection(@environment)
      begin
        conn.execute("DROP TABLE IF EXISTS `#{table_name}`")
        Shujv.logger.info("Dropped table (force mode): #{table_name}")
      rescue => e
        Shujv.logger.warn("Failed to drop table #{table_name}: #{e.message}")
      end
    end

    def drop_postgresql_table(config, table_name)
      conn = Database.connection(@environment)
      begin
        conn.execute("DROP TABLE IF EXISTS #{table_name} CASCADE")
        Shujv.logger.info("Dropped table (force mode): #{table_name}")
      rescue => e
        Shujv.logger.warn("Failed to drop table #{table_name}: #{e.message}")
      end
    end

    def execute_mysql_sql(config, sql_file)
      needs_creds = config[:password] && !CredentialManager.check_home_credentials("mysql")

      if needs_creds
        CredentialManager.with_mysql_config(config) do |cnf_file|
          cmd = build_mysql_command(config, sql_file, cnf_file)
          execute_restore_command(cmd)
        end
      else
        cmd = build_mysql_command(config, sql_file)
        execute_restore_command(cmd)
      end
    end

    def execute_postgresql_sql(config, sql_file)
      needs_creds = config[:password] && !CredentialManager.check_home_credentials("postgresql")

      if needs_creds
        CredentialManager.with_pgpass_file(config) do
          cmd = build_psql_command(config, sql_file)
          execute_restore_command(cmd)
        end
      else
        cmd = build_psql_command(config, sql_file)
        execute_restore_command(cmd)
      end
    end

    def build_mysql_command(config, sql_file, defaults_file = nil)
      cmd = ["mysql"]

      if defaults_file
        cmd << "--defaults-extra-file=#{defaults_file}"
      else
        cmd << "-h" << config[:host] if config[:host]
        cmd << "-P" << config[:port].to_s if config[:port]
        cmd << "-u" << config[:username] if config[:username]
      end

      cmd << config[:database]
      cmd << "-e" << "source #{sql_file}"
      cmd
    end

    def build_psql_command(config, sql_file)
      cmd = ["psql"]
      cmd << "-h" << config[:host] if config[:host]
      cmd << "-p" << config[:port].to_s if config[:port]
      cmd << "-U" << config[:username] if config[:username]
      cmd << "-d" << config[:database]
      cmd << "-f" << sql_file
      cmd << "-q"

      cmd
    end

    def execute_restore_command(cmd)
      if cmd.is_a?(Array) && cmd[0].is_a?(Hash)
        env = cmd[0]
        args = cmd[1..-1].flatten
        Open3.popen3(env, *args) do |stdin, stdout, stderr, wait_thr|
          exit_status = wait_thr.value
          unless exit_status.success?
            error = stderr.read
            raise RestoreError, "Restore command failed: #{error}"
          end
        end
      else
        Open3.popen3(*cmd) do |stdin, stdout, stderr, wait_thr|
          exit_status = wait_thr.value
          unless exit_status.success?
            error = stderr.read
            raise RestoreError, "Restore command failed: #{error}"
          end
        end
      end
    end

    def rebuild_indexes_and_triggers(adapter)
      return if adapter == "redis"

      conn = Database.connection(@environment)
      tables = conn.tables

      tables.each do |table|
        begin
          Shujv.logger.info("Rebuilding indexes for table: #{table}")
          rebuild_table_indexes(conn, table, adapter)
        rescue => e
          Shujv.logger.warn("Failed to rebuild indexes for #{table}: #{e.message}")
        end
      end
    end

    def rebuild_table_indexes(conn, table, adapter)
      case adapter
      when "mysql", "mysql2"
        conn.execute("ANALYZE TABLE `#{table}`")
      when "postgresql", "pg"
        conn.execute("ANALYZE #{table}")
        conn.execute("REINDEX TABLE #{table}")
      end
    end
  end
end
