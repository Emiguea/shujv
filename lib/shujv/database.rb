# frozen_string_literal: true

require "active_record"
require "redis"
require "redis-namespace"

module Shujv
  class Database
    class ConnectionPool
      def initialize
        @connections = {}
        @redis_connections = {}
      end

      def establish(name, config)
        adapter = config[:adapter].to_s

        if redis_adapter?(adapter)
          establish_redis(name, config)
        else
          establish_active_record(name, config)
        end
      end

      def disconnect(name = nil)
        if name
          disconnect_active_record(name) if @connections.key?(name)
          disconnect_redis(name) if @redis_connections.key?(name)
        else
          @connections.each_key { |k| disconnect_active_record(k) }
          @redis_connections.each_key { |k| disconnect_redis(k) }
          @connections.clear
          @redis_connections.clear
        end
      end

      def connection(name)
        if @redis_connections.key?(name)
          @redis_connections[name]
        else
          ActiveRecord::Base.connection_handler.retrieve_connection_pool(name)&.connection
        end
      end

      def active_record_connection(name)
        @connections[name]
      end

      def redis_connection(name)
        @redis_connections[name]
      end

      private

      def redis_adapter?(adapter)
        %w[redis].include?(adapter)
      end

      def establish_redis(name, config)
        redis_config = {
          host: config[:host] || "localhost",
          port: config[:port] || 6379,
          password: config[:password],
          db: config[:database]&.to_i || 0,
          timeout: config[:timeout] || 5.0
        }.compact

        redis = Redis.new(redis_config)
        namespace = config[:namespace] || "shujv"
        @redis_connections[name] = Redis::Namespace.new(namespace, redis: redis)
        Shujv.logger.info("Redis connection established: #{name}")
      end

      def establish_active_record(name, config)
        ar_config = config.dup
        ar_config[:adapter] = normalize_adapter(config[:adapter])

        ActiveRecord::Base.establish_connection(ar_config.merge(owner: name))
        @connections[name] = ar_config
        Shujv.logger.info("ActiveRecord connection established: #{name}")
      end

      def normalize_adapter(adapter)
        case adapter.to_s
        when "mysql", "mysql2" then "mysql2"
        when "postgresql", "pg" then "postgresql"
        when "sqlite3" then "sqlite3"
        else adapter.to_s
        end
      end

      def disconnect_active_record(name)
        pool = ActiveRecord::Base.connection_handler.retrieve_connection_pool(name)
        pool&.disconnect!
        @connections.delete(name)
        Shujv.logger.info("ActiveRecord connection closed: #{name}")
      end

      def disconnect_redis(name)
        redis = @redis_connections.delete(name)
        redis&.redis&.close
        Shujv.logger.info("Redis connection closed: #{name}")
      end
    end

    @@pool = ConnectionPool.new

    class << self
      def connect(name = :default, config = nil)
        unless config
          Shujv.configuration.load! unless Shujv.configuration.environments.any?
          config = Shujv.configuration[name]
          raise ConfigurationError, "No configuration found for: #{name}" unless config
        end

        Shujv.configuration.validate!(name)
        @@pool.establish(name, config)
      end

      def disconnect(name = nil)
        @@pool.disconnect(name)
      end

      def connection(name = :default)
        @@pool.connection(name)
      end

      def with_transaction(name = :default, &block)
        conn = connection(name)
        if conn.is_a?(Redis::Namespace)
          yield(conn)
        else
          ActiveRecord::Base.transaction(&block)
        end
      end

      def tables(name = :default)
        conn = connection(name)
        if conn.is_a?(Redis::Namespace)
          conn.keys
        else
          conn.tables
        end
      end

      def table_exists?(name, table_name)
        conn = connection(name)
        if conn.is_a?(Redis::Namespace)
          conn.exists?(table_name)
        else
          conn.table_exists?(table_name)
        end
      end

      def execute(name, sql)
        conn = connection(name)
        if conn.is_a?(Redis::Namespace)
          raise DatabaseError, "SQL execution not supported for Redis"
        else
          conn.execute(sql)
        end
      end
    end
  end
end
