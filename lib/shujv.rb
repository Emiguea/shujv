# frozen_string_literal: true

require_relative "shujv/version"
require_relative "shujv/credential_manager"
require_relative "shujv/configuration"
require_relative "shujv/database"
require_relative "shujv/migration"
require_relative "shujv/schema_diff"
require_relative "shujv/migration_dependency"
require_relative "shujv/backup"
require_relative "shujv/restore"
require_relative "shujv/scheduler"
require_relative "shujv/cli"

module Shujv
  class Error < StandardError; end
  class ConfigurationError < Error; end
  class DatabaseError < Error; end
  class MigrationError < Error; end
  class BackupError < Error; end
  class RestoreError < Error; end
  class ConflictError < MigrationError; end
  class ValidationError < Error; end

  class << self
    attr_accessor :configuration
    attr_accessor :logger

    def configure
      self.configuration ||= Configuration.new
      yield(configuration) if block_given?
    end

    def logger
      @logger ||= Logger.new(STDOUT).tap do |l|
        l.level = Logger::INFO
        l.formatter = proc do |severity, datetime, progname, msg|
          "[#{datetime.strftime('%Y-%m-%d %H:%M:%S')}] #{severity}: #{msg}\n"
        end
      end
    end
  end
end
