# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "etc"

module Shujv
  class CredentialManager
    MYSQL_CNF_TEMPLATE = <<~CNF
      [client]
      user=%<username>s
      password=%<password>s
      host=%<host>s
      port=%<port>s
    CNF

    PG_PASS_TEMPLATE = "%<host>s:%<port>s:%<database>s:%<username>s:%<password>s"

    class << self
      def with_mysql_config(config, &block)
        raise ArgumentError, "Block required" unless block_given?

        temp_file = nil
        begin
          temp_file = create_temp_mysql_cnf(config)
          block.call(temp_file)
        ensure
          if temp_file && File.exist?(temp_file)
            File.delete(temp_file)
            Shujv.logger.debug("Removed temporary MySQL config: #{temp_file}")
          end
        end
      end

      def with_pgpass_file(config, &block)
        raise ArgumentError, "Block required" unless block_given?

        temp_file = nil
        original_pgpassfile = ENV["PGPASSFILE"]
        original_pgpassword = ENV.delete("PGPASSWORD")

        begin
          temp_file = create_temp_pgpass(config)
          ENV["PGPASSFILE"] = temp_file

          block.call
        ensure
          if temp_file && File.exist?(temp_file)
            File.delete(temp_file)
            Shujv.logger.debug("Removed temporary pgpass file: #{temp_file}")
          end

          if original_pgpassfile
            ENV["PGPASSFILE"] = original_pgpassfile
          else
            ENV.delete("PGPASSFILE")
          end

          if original_pgpassword
            ENV["PGPASSWORD"] = original_pgpassword
          end
        end
      end

      def home_pgpass_path
        home = Etc.getpwuid.dir rescue ENV["HOME"]
        home ? File.join(home, ".pgpass") : nil
      end

      def home_mycnf_path
        home = Etc.getpwuid.dir rescue ENV["HOME"]
        home ? File.join(home, ".my.cnf") : nil
      end

      def check_home_credentials(adapter)
        case adapter.to_s
        when "mysql", "mysql2"
          path = home_mycnf_path
          path && File.exist?(path) && safe_permissions?(path)
        when "postgresql", "pg"
          path = home_pgpass_path
          path && File.exist?(path) && safe_permissions?(path)
        else
          false
        end
      end

      private

      def create_temp_mysql_cnf(config)
        content = format(MYSQL_CNF_TEMPLATE,
          username: escape_mysql_value(config[:username] || ""),
          password: escape_mysql_value(config[:password] || ""),
          host: escape_mysql_value(config[:host] || "localhost"),
          port: config[:port] || 3306
        )

        temp_file = create_secure_temp_file("mysql_cnf_", ".cnf")
        File.write(temp_file, content)
        set_secure_permissions(temp_file)

        Shujv.logger.debug("Created temporary MySQL config: #{temp_file}")
        temp_file
      end

      def create_temp_pgpass(config)
        content = format(PG_PASS_TEMPLATE,
          host: config[:host] || "localhost",
          port: config[:port] || 5432,
          database: config[:database] || "*",
          username: config[:username] || "*",
          password: escape_pgpass_value(config[:password] || "")
        )

        temp_file = create_secure_temp_file("pgpass_", "")
        File.write(temp_file, content)
        set_secure_permissions(temp_file)

        Shujv.logger.debug("Created temporary pgpass file: #{temp_file}")
        temp_file
      end

      def create_secure_temp_file(prefix, suffix)
        temp_dir = Dir.tmpdir
        filename = "#{prefix}#{SecureRandom.hex(16)}#{suffix}"
        filepath = File.join(temp_dir, filename)

        File.open(filepath, File::RDWR | File::CREAT | File::EXCL, 0o600) do |f|
          f.flock(File::LOCK_EX)
        end

        filepath
      end

      def set_secure_permissions(path)
        if Gem.win_platform?
          Shujv.logger.debug("Windows platform, skipping Unix permission setting")
        else
          File.chmod(0o600, path)
        end
      end

      def safe_permissions?(path)
        return true if Gem.win_platform?

        stat = File.stat(path)
        (stat.mode & 0o077) == 0
      end

      def escape_mysql_value(value)
        return "" unless value

        value.to_s.gsub(/[\\\r\n\032'"]/) do |c|
          case c
          when "\\" then "\\\\"
          when "\r" then "\\r"
          when "\n" then "\\n"
          when "\032" then "\\Z"
          when "'" then "\\'"
          when '"' then '\\"'
          else c
          end
        end
      end

      def escape_pgpass_value(value)
        return "" unless value

        value.to_s.gsub(/[\\:]/) do |c|
          "\\#{c}"
        end
      end
    end
  end
end
