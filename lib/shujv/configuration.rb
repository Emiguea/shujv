# frozen_string_literal: true

require "yaml"
require "erb"
require "json"

module Shujv
  class Configuration
    DEFAULT_CONFIG_PATH = "config/database.yml"

    attr_reader :config_path
    attr_accessor :environments

    def initialize(config_path = nil)
      @config_path = config_path || DEFAULT_CONFIG_PATH
      @environments = {}
      @connections = {}
    end

    def load!
      if File.exist?(@config_path)
        content = ERB.new(File.read(@config_path)).result
        config = YAML.safe_load(content, permitted_classes: [Symbol])
        @environments = config.transform_keys(&:to_sym) if config
      end
      self
    end

    def save!
      dir = File.dirname(@config_path)
      FileUtils.mkdir_p(dir) unless Dir.exist?(dir)

      File.write(@config_path, @environments.to_yaml)
      self
    end

    def add_environment(name, config)
      name = name.to_sym
      env_config = {
        adapter: config[:adapter].to_s,
        host: config[:host] || "localhost",
        port: config[:port] || default_port(config[:adapter]),
        database: config[:database],
        username: config[:username],
        password: config[:password],
        encoding: config[:encoding] || "utf8",
        pool: config[:pool] || 5,
        timeout: config[:timeout] || 5000
      }.compact

      @environments[name] = env_config
      self
    end

    def remove_environment(name)
      @environments.delete(name.to_sym)
      self
    end

    def [](name)
      @environments[name.to_sym]
    end

    def databases
      @environments.keys
    end

    def validate!(name)
      env = self[name]
      raise ConfigurationError, "Environment '#{name}' not configured" unless env

      required = %i[adapter database]
      missing = required.select { |k| env[k].nil? }
      raise ConfigurationError, "Missing required fields: #{missing.join(', ')}" unless missing.empty?

      validate_adapter(env[:adapter])
      true
    end

    private

    def default_port(adapter)
      case adapter.to_s
      when "mysql", "mysql2" then 3306
      when "postgresql", "pg" then 5432
      when "redis" then 6379
      else 0
      end
    end

    def validate_adapter(adapter)
      valid = %w[mysql mysql2 postgresql pg redis sqlite3]
      unless valid.include?(adapter.to_s)
        raise ConfigurationError, "Unsupported adapter: #{adapter}. Valid: #{valid.join(', ')}"
      end
    end
  end
end
