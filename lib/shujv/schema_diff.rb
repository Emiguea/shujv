# frozen_string_literal: true

require "active_record"
require "erb"
require "cgi"

module Shujv
  class SchemaDiff
    COLORS = {
      red: "\e[31m",
      green: "\e[32m",
      yellow: "\e[33m",
      blue: "\e[34m",
      magenta: "\e[35m",
      cyan: "\e[36m",
      reset: "\e[0m"
    }.freeze

    attr_reader :env1, :env2, :env1_config, :env2_config

    def initialize(env1, env2)
      @env1 = env1
      @env2 = env2
      @env1_config = Shujv.configuration[env1]
      @env2_config = Shujv.configuration[env2]
      validate_environments!
    end

    def compare
      connect_environments

      tables1 = get_tables(env1)
      tables2 = get_tables(env2)

      diff = {
        added_tables: [],
        removed_tables: [],
        modified_tables: {},
        env1_tables_count: tables1.size,
        env2_tables_count: tables2.size,
        env1_name: env1.to_s,
        env2_name: env2.to_s
      }

      all_tables = (tables1 + tables2).uniq.sort

      all_tables.each do |table|
        in_env1 = tables1.include?(table)
        in_env2 = tables2.include?(table)

        if in_env1 && !in_env2
          diff[:removed_tables] << table
        elsif !in_env1 && in_env2
          diff[:added_tables] << table
        else
          table_diff = compare_table(table)
          diff[:modified_tables][table] = table_diff unless table_diff.empty?
        end
      end

      diff
    end

    def to_terminal(diff = nil)
      diff ||= compare

      output = []
      output << colorize("=" * 80, :cyan)
      output << colorize("Schema Diff: #{env1} <-> #{env2}", :cyan)
      output << colorize("=" * 80, :cyan)
      output << ""

      output << colorize("Tables Summary:", :magenta)
      output << "  #{colorize(env1.to_s, :blue)}: #{diff[:env1_tables_count]} tables"
      output << "  #{colorize(env2.to_s, :blue)}: #{diff[:env2_tables_count]} tables"
      output << ""

      unless diff[:added_tables].empty?
        output << colorize("New Tables (only in #{env2}):", :green)
        diff[:added_tables].each do |table|
          output << "  #{colorize('+', :green)} #{table}"
        end
        output << ""
      end

      unless diff[:removed_tables].empty?
        output << colorize("Removed Tables (only in #{env1}):", :red)
        diff[:removed_tables].each do |table|
          output << "  #{colorize('-', :red)} #{table}"
        end
        output << ""
      end

      unless diff[:modified_tables].empty?
        output << colorize("Modified Tables:", :yellow)
        diff[:modified_tables].each do |table, table_diff|
          output << "  #{colorize(table, :yellow)}:"
          output << table_diff_to_terminal(table_diff, "    ")
          output << ""
        end
      end

      if diff[:added_tables].empty? && diff[:removed_tables].empty? && diff[:modified_tables].empty?
        output << colorize("No differences found between the two environments.", :green)
      end

      output.join("\n")
    end

    def to_html(diff = nil)
      diff ||= compare
      render_html_template(diff)
    end

    private

    def render_html_template(diff)
      template = <<~ERB
        <!DOCTYPE html>
        <html lang="en">
        <head>
          <meta charset="UTF-8">
          <meta name="viewport" content="width=device-width, initial-scale=1.0">
          <title><%= h("Schema Diff: #{diff[:env1_name]} <-> #{diff[:env2_name]}") %></title>
          <style>
            * { margin: 0; padding: 0; box-sizing: border-box; }
            body { font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif; line-height: 1.6; background: #f5f5f5; padding: 20px; }
            .container { max-width: 1200px; margin: 0 auto; background: white; border-radius: 8px; box-shadow: 0 2px 10px rgba(0,0,0,0.1); overflow: hidden; }
            .header { background: linear-gradient(135deg, #667eea 0%, #764ba2 100%); color: white; padding: 30px; text-align: center; }
            .header h1 { font-size: 24px; margin-bottom: 10px; }
            .header .subtitle { opacity: 0.9; font-size: 16px; }
            .summary { padding: 20px; background: #f8f9fa; border-bottom: 1px solid #eee; }
            .summary h2 { color: #333; margin-bottom: 15px; }
            .summary-grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(200px, 1fr)); gap: 15px; }
            .summary-item { background: white; padding: 15px; border-radius: 6px; text-align: center; }
            .summary-item .label { color: #666; font-size: 14px; margin-bottom: 5px; }
            .summary-item .value { font-size: 28px; font-weight: bold; }
            .summary-item.added .value { color: #28a745; }
            .summary-item.removed .value { color: #dc3545; }
            .summary-item.modified .value { color: #ffc107; }
            .section { padding: 20px; }
            .section h2 { color: #333; margin-bottom: 15px; padding-bottom: 10px; border-bottom: 2px solid #eee; }
            .diff-item { margin-bottom: 20px; }
            .table-header { font-weight: bold; padding: 10px 15px; border-radius: 6px 6px 0 0; }
            .table-header.added { background: #d4edda; color: #155724; }
            .table-header.removed { background: #f8d7da; color: #721c24; }
            .table-header.modified { background: #fff3cd; color: #856404; }
            .table-content { background: #fff; border: 1px solid #eee; border-radius: 0 0 6px 6px; padding: 15px; }
            .column-diff { display: flex; align-items: center; padding: 8px 12px; margin: 5px 0; border-radius: 4px; }
            .column-diff.added { background: #f0fff4; border-left: 3px solid #28a745; }
            .column-diff.removed { background: #fff5f5; border-left: 3px solid #dc3545; }
            .column-diff.modified { background: #fffbf0; border-left: 3px solid #ffc107; }
            .column-diff .symbol { font-weight: bold; margin-right: 10px; width: 20px; }
            .column-diff .name { font-weight: bold; margin-right: 15px; min-width: 150px; }
            .column-diff .type { color: #666; margin-right: 15px; min-width: 120px; }
            .column-diff .details { color: #888; font-size: 14px; }
            .column-diff.modified .old { color: #dc3545; text-decoration: line-through; margin-right: 10px; }
            .column-diff.modified .new { color: #28a745; font-weight: bold; }
            .empty { color: #888; font-style: italic; padding: 10px; }
          </style>
        </head>
        <body>
          <div class="container">
            <div class="header">
              <h1>Schema Diff Report</h1>
              <div class="subtitle">Comparing: <strong><%= h(diff[:env1_name]) %></strong> vs <strong><%= h(diff[:env2_name]) %></strong></div>
            </div>
            
            <div class="summary">
              <h2>Summary</h2>
              <div class="summary-grid">
                <div class="summary-item">
                  <div class="label">Tables in <%= h(diff[:env1_name]) %></div>
                  <div class="value"><%= h(diff[:env1_tables_count]) %></div>
                </div>
                <div class="summary-item">
                  <div class="label">Tables in <%= h(diff[:env2_name]) %></div>
                  <div class="value"><%= h(diff[:env2_tables_count]) %></div>
                </div>
                <div class="summary-item added">
                  <div class="label">New Tables</div>
                  <div class="value"><%= h(diff[:added_tables].size) %></div>
                </div>
                <div class="summary-item removed">
                  <div class="label">Removed Tables</div>
                  <div class="value"><%= h(diff[:removed_tables].size) %></div>
                </div>
                <div class="summary-item modified">
                  <div class="label">Modified Tables</div>
                  <div class="value"><%= h(diff[:modified_tables].size) %></div>
                </div>
              </div>
            </div>

            <% unless diff[:added_tables].empty? %>
            <div class="section">
              <h2>New Tables (only in <%= h(diff[:env2_name]) %>)</h2>
              <% diff[:added_tables].each do |table| %>
                <div class="diff-item">
                  <div class="table-header added">+ <%= h(table) %></div>
                  <div class="table-content">
                    <%= render_table_columns_html(env2, table) %>
                  </div>
                </div>
              <% end %>
            </div>
            <% end %>

            <% unless diff[:removed_tables].empty? %>
            <div class="section">
              <h2>Removed Tables (only in <%= h(diff[:env1_name]) %>)</h2>
              <% diff[:removed_tables].each do |table| %>
                <div class="diff-item">
                  <div class="table-header removed">- <%= h(table) %></div>
                  <div class="table-content">
                    <%= render_table_columns_html(env1, table) %>
                  </div>
                </div>
              <% end %>
            </div>
            <% end %>

            <% unless diff[:modified_tables].empty? %>
            <div class="section">
              <h2>Modified Tables</h2>
              <% diff[:modified_tables].each do |table, table_diff| %>
                <div class="diff-item">
                  <div class="table-header modified">~ <%= h(table) %></div>
                  <div class="table-content">
                    <%= render_table_diff_html(table_diff) %>
                  </div>
                </div>
              <% end %>
            </div>
            <% end %>

            <% if diff[:added_tables].empty? && diff[:removed_tables].empty? && diff[:modified_tables].empty? %>
            <div class="section">
              <div class="empty">No differences found between the two environments.</div>
            </div>
            <% end %>
          </div>
        </body>
        </html>
      ERB

      renderer = ERB.new(template, trim_mode: "-")
      context = HtmlContext.new(self, diff)
      context.instance_eval(renderer.src)
    end

    class HtmlContext
      def initialize(schema_diff, diff)
        @schema_diff = schema_diff
        @diff = diff
      end

      def h(text)
        return "" if text.nil?
        CGI.escapeHTML(text.to_s)
      end

      def method_missing(name, *args, &block)
        if @schema_diff.respond_to?(name, true)
          @schema_diff.send(name, *args, &block)
        else
          super
        end
      end

      def respond_to_missing?(name, include_private = false)
        @schema_diff.respond_to?(name, include_private) || super
      end
    end

    def render_table_columns_html(env, table)
      columns = get_columns(env, table)
      indexes = get_indexes(env, table)

      html = +""
      html << "<div style='margin-bottom: 15px;'><strong>Columns:</strong></div>"
      
      columns.each do |name, col|
        details = []
        details << "NOT NULL" unless col[:null]
        details << "default: #{col[:default]}" if col[:default]
        details << "limit: #{col[:limit]}" if col[:limit]
        details_str = details.empty? ? "" : " (#{details.join(', ')})"
        
        html << "<div class='column-diff'>" \
                 "<span class='name'>#{h(name)}</span>" \
                 "<span class='type'>#{h(col[:sql_type])}</span>" \
                 "<span class='details'>#{h(details_str)}</span>" \
                 "</div>"
      end

      unless indexes.empty?
        html << "<div style='margin: 20px 0 10px 0;'><strong>Indexes:</strong></div>"
        indexes.each do |name, idx|
          cols = idx[:columns].join(', ')
          unique = idx[:unique] ? " UNIQUE" : ""
          
          html << "<div class='column-diff'>" \
                   "<span class='name'>#{h(name)}</span>" \
                   "<span class='type'>INDEX#{h(unique)}</span>" \
                   "<span class='details'>(#{h(cols)})</span>" \
                   "</div>"
        end
      end

      html
    end

    def render_table_diff_html(table_diff)
      html = +""

      if table_diff[:columns]
        html << "<div style='margin-bottom: 10px;'><strong>Columns:</strong></div>"
        table_diff[:columns].each do |col_name, col_diff|
          case col_diff[:type]
          when :added
            col = col_diff[:column]
            details = []
            details << "NOT NULL" unless col[:null]
            details << "default: #{col[:default]}" if col[:default]
            details << "limit: #{col[:limit]}" if col[:limit]
            details_str = details.empty? ? "" : " (#{details.join(', ')})"
            
            html << "<div class='column-diff added'>" \
                     "<span class='symbol'>+</span>" \
                     "<span class='name'>#{h(col_name)}</span>" \
                     "<span class='type'>#{h(col[:sql_type])}</span>" \
                     "<span class='details'>#{h(details_str)}</span>" \
                     "</div>"
          when :removed
            col = col_diff[:column]
            details = []
            details << "NOT NULL" unless col[:null]
            details << "default: #{col[:default]}" if col[:default]
            details << "limit: #{col[:limit]}" if col[:limit]
            details_str = details.empty? ? "" : " (#{details.join(', ')})"
            
            html << "<div class='column-diff removed'>" \
                     "<span class='symbol'>-</span>" \
                     "<span class='name'>#{h(col_name)}</span>" \
                     "<span class='type'>#{h(col[:sql_type])}</span>" \
                     "<span class='details'>#{h(details_str)}</span>" \
                     "</div>"
          when :modified
            changes_html = col_diff[:changes].map do |c|
              "#{h(c[:attribute])}: <span class='old'>#{h(c[:from])}</span> → <span class='new'>#{h(c[:to])}</span>"
            end.join(", ")
            
            html << "<div class='column-diff modified'>" \
                     "<span class='symbol'>~</span>" \
                     "<span class='name'>#{h(col_name)}</span>" \
                     "<span class='details'>#{changes_html}</span>" \
                     "</div>"
          end
        end
      end

      if table_diff[:indexes]
        html << "<div style='margin: 20px 0 10px 0;'><strong>Indexes:</strong></div>"
        table_diff[:indexes].each do |idx_name, idx_diff|
          case idx_diff[:type]
          when :added
            idx = idx_diff[:index]
            cols = idx[:columns].join(', ')
            unique = idx[:unique] ? " UNIQUE" : ""
            
            html << "<div class='column-diff added'>" \
                     "<span class='symbol'>+</span>" \
                     "<span class='name'>#{h(idx_name)}</span>" \
                     "<span class='type'>INDEX#{h(unique)}</span>" \
                     "<span class='details'>(#{h(cols)})</span>" \
                     "</div>"
          when :removed
            idx = idx_diff[:index]
            cols = idx[:columns].join(', ')
            unique = idx[:unique] ? " UNIQUE" : ""
            
            html << "<div class='column-diff removed'>" \
                     "<span class='symbol'>-</span>" \
                     "<span class='name'>#{h(idx_name)}</span>" \
                     "<span class='type'>INDEX#{h(unique)}</span>" \
                     "<span class='details'>(#{h(cols)})</span>" \
                     "</div>"
          when :modified
            changes_html = idx_diff[:changes].map do |c|
              "#{h(c[:attribute])}: <span class='old'>#{h(c[:from])}</span> → <span class='new'>#{h(c[:to])}</span>"
            end.join(", ")
            
            html << "<div class='column-diff modified'>" \
                     "<span class='symbol'>~</span>" \
                     "<span class='name'>#{h(idx_name)}</span>" \
                     "<span class='details'>#{changes_html}</span>" \
                     "</div>"
          end
        end
      end

      html
    end

    def h(text)
      return "" if text.nil?
      CGI.escapeHTML(text.to_s)
    end

    def validate_environments!
      unless env1_config
        raise ConfigurationError, "Environment '#{env1}' not configured"
      end

      unless env2_config
        raise ConfigurationError, "Environment '#{env2}' not configured"
      end

      if redis?(env1_config) || redis?(env2_config)
        raise ConfigurationError, "Schema diff not supported for Redis"
      end
    end

    def connect_environments
      Database.connect(env1)
      Database.connect(env2)
    end

    def get_tables(env)
      conn = Database.connection(env)
      tables = conn.tables
      tables - [Migration::SCHEMA_TABLE, Migration::AR_INTERNAL_TABLE]
    end

    def compare_table(table)
      columns1 = get_columns(env1, table)
      columns2 = get_columns(env2, table)
      indexes1 = get_indexes(env1, table)
      indexes2 = get_indexes(env2, table)

      diff = {}

      all_columns = (columns1.keys + columns2.keys).uniq
      column_diff = {}
      all_columns.each do |col|
        in_env1 = columns1.key?(col)
        in_env2 = columns2.key?(col)

        if in_env1 && !in_env2
          column_diff[col] = { type: :removed, column: columns1[col] }
        elsif !in_env1 && in_env2
          column_diff[col] = { type: :added, column: columns2[col] }
        else
          col1 = columns1[col]
          col2 = columns2[col]
          changes = compare_columns(col1, col2)
          column_diff[col] = { type: :modified, from: col1, to: col2, changes: changes } unless changes.empty?
        end
      end
      diff[:columns] = column_diff unless column_diff.empty?

      all_indexes = (indexes1.keys + indexes2.keys).uniq
      index_diff = {}
      all_indexes.each do |idx|
        in_env1 = indexes1.key?(idx)
        in_env2 = indexes2.key?(idx)

        if in_env1 && !in_env2
          index_diff[idx] = { type: :removed, index: indexes1[idx] }
        elsif !in_env1 && in_env2
          index_diff[idx] = { type: :added, index: indexes2[idx] }
        else
          idx1 = indexes1[idx]
          idx2 = indexes2[idx]
          changes = compare_indexes(idx1, idx2)
          index_diff[idx] = { type: :modified, from: idx1, to: idx2, changes: changes } unless changes.empty?
        end
      end
      diff[:indexes] = index_diff unless index_diff.empty?

      diff
    end

    def get_columns(env, table)
      conn = Database.connection(env)
      columns = conn.columns(table)
      columns.each_with_object({}) do |col, hash|
        hash[col.name.to_sym] = {
          name: col.name,
          type: col.type,
          sql_type: col.sql_type,
          null: col.null,
          default: col.default,
          limit: col.limit,
          precision: col.precision,
          scale: col.scale
        }
      end
    end

    def get_indexes(env, table)
      conn = Database.connection(env)
      indexes = conn.indexes(table)
      indexes.each_with_object({}) do |idx, hash|
        hash[idx.name.to_sym] = {
          name: idx.name,
          columns: idx.columns,
          unique: idx.unique,
          using: idx.using,
          where: idx.where,
          orders: idx.orders
        }
      end
    end

    def compare_columns(col1, col2)
      changes = []
      changes << { attribute: :type, from: col1[:type], to: col2[:type] } if col1[:type] != col2[:type]
      changes << { attribute: :sql_type, from: col1[:sql_type], to: col2[:sql_type] } if col1[:sql_type] != col2[:sql_type]
      changes << { attribute: :null, from: col1[:null], to: col2[:null] } if col1[:null] != col2[:null]
      changes << { attribute: :default, from: col1[:default], to: col2[:default] } if col1[:default] != col2[:default]
      changes << { attribute: :limit, from: col1[:limit], to: col2[:limit] } if col1[:limit] != col2[:limit]
      changes << { attribute: :precision, from: col1[:precision], to: col2[:precision] } if col1[:precision] != col2[:precision]
      changes << { attribute: :scale, from: col1[:scale], to: col2[:scale] } if col1[:scale] != col2[:scale]
      changes
    end

    def compare_indexes(idx1, idx2)
      changes = []
      changes << { attribute: :columns, from: idx1[:columns], to: idx2[:columns] } if idx1[:columns] != idx2[:columns]
      changes << { attribute: :unique, from: idx1[:unique], to: idx2[:unique] } if idx1[:unique] != idx2[:unique]
      changes << { attribute: :using, from: idx1[:using], to: idx2[:using] } if idx1[:using] != idx2[:using]
      changes << { attribute: :where, from: idx1[:where], to: idx2[:where] } if idx1[:where] != idx2[:where]
      changes << { attribute: :orders, from: idx1[:orders], to: idx2[:orders] } if idx1[:orders] != idx2[:orders]
      changes
    end

    def table_diff_to_terminal(table_diff, indent = "")
      output = []

      if table_diff[:columns]
        table_diff[:columns].each do |col_name, col_diff|
          case col_diff[:type]
          when :added
            output << "#{indent}#{colorize('+', :green)} #{col_name} (#{col_diff[:column][:sql_type]})"
          when :removed
            output << "#{indent}#{colorize('-', :red)} #{col_name} (#{col_diff[:column][:sql_type]})"
          when :modified
            changes = col_diff[:changes].map { |c| "#{c[:attribute]}: #{c[:from]} -> #{c[:to]}" }.join(", ")
            output << "#{indent}#{colorize('~', :yellow)} #{col_name} (#{changes})"
          end
        end
      end

      if table_diff[:indexes]
        table_diff[:indexes].each do |idx_name, idx_diff|
          case idx_diff[:type]
          when :added
            cols = idx_diff[:index][:columns].join(', ')
            unique = idx_diff[:index][:unique] ? " UNIQUE" : ""
            output << "#{indent}#{colorize('+', :green)} INDEX #{idx_name} (#{cols})#{unique}"
          when :removed
            cols = idx_diff[:index][:columns].join(', ')
            unique = idx_diff[:index][:unique] ? " UNIQUE" : ""
            output << "#{indent}#{colorize('-', :red)} INDEX #{idx_name} (#{cols})#{unique}"
          when :modified
            changes = idx_diff[:changes].map { |c| "#{c[:attribute]}: #{c[:from]} -> #{c[:to]}" }.join(", ")
            output << "#{indent}#{colorize('~', :yellow)} INDEX #{idx_name} (#{changes})"
          end
        end
      end

      output.join("\n")
    end

    def colorize(text, color)
      "#{COLORS[color]}#{text}#{COLORS[:reset]}"
    end

    def redis?(config)
      config && %w[redis].include?(config[:adapter].to_s)
    end
  end
end
