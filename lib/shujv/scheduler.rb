# frozen_string_literal: true

require "yaml"
require "fileutils"
require "open3"

module Shujv
  class Scheduler
    DEFAULT_SCHEDULE_FILE = "config/schedule.rb"
    DEFAULT_SCHEDULE_CONFIG = "config/schedule.yml"

    attr_reader :schedule_file
    attr_reader :schedule_config
    attr_reader :environment

    def initialize(environment = :default, schedule_file = nil, schedule_config = nil)
      @environment = environment
      @schedule_file = schedule_file || DEFAULT_SCHEDULE_FILE
      @schedule_config = schedule_config || DEFAULT_SCHEDULE_CONFIG
    end

    def add_backup_job(options = {})
      strategy = options[:strategy] || :full
      cron = options[:cron] || "0 2 * * *"
      keep = options[:keep] || 10
      environment = options[:environment] || @environment

      job = {
        id: generate_job_id,
        type: "backup",
        strategy: strategy.to_s,
        cron: cron,
        environment: environment.to_s,
        keep: keep,
        enabled: true,
        created_at: Time.now.iso8601
      }

      config = load_schedule_config
      config["jobs"] ||= []
      config["jobs"] << job

      save_schedule_config(config)
      regenerate_schedule_file(config)

      Shujv.logger.info("Added backup job: #{job[:id]}")
      job
    end

    def add_cleanup_job(options = {})
      cron = options[:cron] || "0 4 * * 0"
      keep = options[:keep] || 10
      environment = options[:environment] || @environment

      job = {
        id: generate_job_id,
        type: "cleanup",
        cron: cron,
        environment: environment.to_s,
        keep: keep,
        enabled: true,
        created_at: Time.now.iso8601
      }

      config = load_schedule_config
      config["jobs"] ||= []
      config["jobs"] << job

      save_schedule_config(config)
      regenerate_schedule_file(config)

      Shujv.logger.info("Added cleanup job: #{job[:id]}")
      job
    end

    def remove_job(job_id)
      config = load_schedule_config
      config["jobs"] ||= []

      job = config["jobs"].find { |j| j["id"] == job_id }
      return false unless job

      config["jobs"].delete_if { |j| j["id"] == job_id }
      save_schedule_config(config)
      regenerate_schedule_file(config)

      Shujv.logger.info("Removed job: #{job_id}")
      true
    end

    def enable_job(job_id)
      config = load_schedule_config
      config["jobs"] ||= []

      job = config["jobs"].find { |j| j["id"] == job_id }
      return false unless job

      job["enabled"] = true
      save_schedule_config(config)
      regenerate_schedule_file(config)

      Shujv.logger.info("Enabled job: #{job_id}")
      true
    end

    def disable_job(job_id)
      config = load_schedule_config
      config["jobs"] ||= []

      job = config["jobs"].find { |j| j["id"] == job_id }
      return false unless job

      job["enabled"] = false
      save_schedule_config(config)
      regenerate_schedule_file(config)

      Shujv.logger.info("Disabled job: #{job_id}")
      true
    end

    def list_jobs
      config = load_schedule_config
      config["jobs"] || []
    end

    def update_cron
      schedule_dir = File.dirname(@schedule_file)
      FileUtils.mkdir_p(schedule_dir)

      cmd = ["whenever", "--update-crontab", "-f", @schedule_file]

      Open3.popen3(*cmd) do |stdin, stdout, stderr, wait_thr|
        exit_status = wait_thr.value
        if exit_status.success?
          Shujv.logger.info("Crontab updated successfully")
          true
        else
          error = stderr.read
          Shujv.logger.error("Failed to update crontab: #{error}")
          false
        end
      end
    end

    def clear_cron
      cmd = ["whenever", "--clear-crontab", "-f", @schedule_file]

      Open3.popen3(*cmd) do |stdin, stdout, stderr, wait_thr|
        exit_status = wait_thr.value
        if exit_status.success?
          Shujv.logger.info("Crontab cleared")
          true
        else
          error = stderr.read
          Shujv.logger.error("Failed to clear crontab: #{error}")
          false
        end
      end
    end

    def write_cron(output_file)
      cmd = ["whenever", "-f", @schedule_file, "-w", output_file]

      Open3.popen3(*cmd) do |stdin, stdout, stderr, wait_thr|
        exit_status = wait_thr.value
        if exit_status.success?
          Shujv.logger.info("Crontab written to: #{output_file}")
          true
        else
          error = stderr.read
          Shujv.logger.error("Failed to write crontab: #{error}")
          false
        end
      end
    end

    def show_cron
      cmd = ["whenever", "-f", @schedule_file]

      Open3.popen3(*cmd) do |stdin, stdout, stderr, wait_thr|
        exit_status = wait_thr.value
        if exit_status.success?
          stdout.read
        else
          error = stderr.read
          Shujv.logger.error("Failed to show crontab: #{error}")
          nil
        end
      end
    end

    private

    def generate_job_id
      "job_#{Time.now.to_i}_#{SecureRandom.hex(4)}"
    end

    def load_schedule_config
      if File.exist?(@schedule_config)
        YAML.load_file(@schedule_config) || {}
      else
        {}
      end
    end

    def save_schedule_config(config)
      dir = File.dirname(@schedule_config)
      FileUtils.mkdir_p(dir) unless Dir.exist?(dir)

      File.write(@schedule_config, config.to_yaml)
    end

    def regenerate_schedule_file(config)
      jobs = config["jobs"] || []
      enabled_jobs = jobs.select { |j| j["enabled"] }

      schedule_content = <<~SCHEDULE
        # This file is auto-generated by Shujv Scheduler
        # Manual changes may be overwritten

        set :output, {
          error: 'log/shujv_error.log',
          standard: 'log/shujv.log'
        }

        set :environment, ENV['RAILS_ENV'] || ENV['RACK_ENV'] || 'development'

        job_type :shujv_backup, 'cd :path && bundle exec shujv backup create :strategy -e :environment :flags'
        job_type :shujv_cleanup, 'cd :path && bundle exec shujv backup cleanup --keep :keep -e :environment'

      SCHEDULE

      enabled_jobs.each do |job|
        type = job["type"]
        cron = job["cron"]
        environment = job["environment"] || "default"

        case type
        when "backup"
          strategy = job["strategy"] || "full"
          keep = job["keep"] || 10
          flags = ""
          flags = " --keep #{keep}" if keep

          schedule_content << <<~JOB
            every '#{cron}' do
              shujv_backup '#{strategy}', environment: '#{environment}', flags: '#{flags.strip}'
            end

          JOB
        when "cleanup"
          keep = job["keep"] || 10

          schedule_content << <<~JOB
            every '#{cron}' do
              shujv_cleanup keep: '#{keep}', environment: '#{environment}'
            end

          JOB
        end
      end

      dir = File.dirname(@schedule_file)
      FileUtils.mkdir_p(dir) unless Dir.exist?(dir)

      File.write(@schedule_file, schedule_content)
      Shujv.logger.info("Regenerated schedule file: #{@schedule_file}")
    end
  end
end
