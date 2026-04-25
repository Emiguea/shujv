# frozen_string_literal: true

module Shujv
  class MigrationDependency
    COLORS = {
      red: "\e[31m",
      green: "\e[32m",
      yellow: "\e[33m",
      blue: "\e[34m",
      magenta: "\e[35m",
      cyan: "\e[36m",
      reset: "\e[0m"
    }.freeze

    attr_reader :migrations_path

    def initialize(migrations_path = nil)
      @migrations_path = migrations_path || Migration::DEFAULT_MIGRATIONS_PATH
      @graph = {}
      @migrations = []
    end

    def analyze
      @migrations = load_migrations
      parse_dependencies
      detect_cycles
      topological_sort
    end

    def load_migrations
      return [] unless Dir.exist?(@migrations_path)

      Dir.glob(File.join(@migrations_path, "*_*.rb")).map do |file|
        filename = File.basename(file)
        match = filename.match(/^(\d+)_(.+)\.rb$/)
        next unless match

        {
          version: match[1].to_i,
          name: match[2],
          filename: filename,
          filepath: file,
          content: File.read(file)
        }
      end.compact.sort_by { |m| m[:version] }
    end

    def parse_dependencies
      @graph = {}
      @migrations.each do |migration|
        dependencies = parse_migration_dependencies(migration)
        @graph[migration[:version]] = {
          migration: migration,
          dependencies: dependencies[:dependencies],
          referenced_tables: dependencies[:referenced_tables],
          referencing_tables: dependencies[:referencing_tables]
        }
      end
      @graph
    end

    def parse_migration_dependencies(migration)
      content = migration[:content]
      dependencies = []
      referenced_tables = Set.new
      referencing_tables = Set.new

      create_table_matches = content.scan(/create_table\s+:(\w+)/)
      create_table_matches.each do |match|
        referencing_tables.add(match[0].to_sym)
      end

      add_reference_matches = content.scan(/add_reference\s+:(\w+)\s*,\s*:(\w+)(?:\s*,\s*(.*?))?(?:\s*,\s*foreign_key:\s*true)?\s*\n/)
      add_reference_matches.each do |match|
        from_table = match[0].to_sym
        to_table = match[1].to_s.pluralize.to_sym
        referencing_tables.add(from_table)
        referenced_tables.add(to_table)

        other_migration = find_migration_creating_table(to_table)
        if other_migration && other_migration[:version] != migration[:version]
          dependencies << {
            from: migration[:version],
            to: other_migration[:version],
            type: :reference,
            from_table: from_table,
            to_table: to_table
          }
        end
      end

      add_foreign_key_matches = content.scan(/add_foreign_key\s+:(\w+)\s*,\s*:(\w+)/)
      add_foreign_key_matches.each do |match|
        from_table = match[0].to_sym
        to_table = match[1].to_sym
        referencing_tables.add(from_table)
        referenced_tables.add(to_table)

        other_migration = find_migration_creating_table(to_table)
        if other_migration && other_migration[:version] != migration[:version]
          dependencies << {
            from: migration[:version],
            to: other_migration[:version],
            type: :foreign_key,
            from_table: from_table,
            to_table: to_table
          }
        end
      end

      t_reference_matches = content.scan(/t\.(?:references|belongs_to)\s+:(\w+)/)
      t_reference_matches.each do |match|
        to_table = match[0].to_s.pluralize.to_sym
        referenced_tables.add(to_table)

        current_table_match = content.match(/create_table\s+:(\w+)/)
        if current_table_match
          from_table = current_table_match[1].to_sym
          referencing_tables.add(from_table)

          other_migration = find_migration_creating_table(to_table)
          if other_migration && other_migration[:version] != migration[:version]
            dependencies << {
              from: migration[:version],
              to: other_migration[:version],
              type: :reference,
              from_table: from_table,
              to_table: to_table
            }
          end
        end
      end

      {
        dependencies: dependencies.uniq,
        referenced_tables: referenced_tables.to_a,
        referencing_tables: referencing_tables.to_a
      }
    end

    def find_migration_creating_table(table_name)
      table_name = table_name.to_s
      @migrations.find do |m|
        m[:content].include?("create_table :#{table_name}") ||
          m[:content].include?("create_table :#{table_name.to_s.singularize}")
      end
    end

    def detect_cycles
      visited = Set.new
      rec_stack = Set.new
      cycles = []

      @graph.each_key do |version|
        result = dfs_detect_cycle(version, visited, rec_stack, [])
        cycles.concat(result) if result
      end

      cycles.uniq
    end

    def dfs_detect_cycle(version, visited, rec_stack, path)
      return nil unless @graph.key?(version)

      node = @graph[version]
      cycles = []

      if rec_stack.include?(version)
        cycle_start = path.index(version)
        if cycle_start
          cycle_path = path[cycle_start..-1] + [version]
          return [cycle_path]
        end
        return nil
      end

      return nil if visited.include?(version)

      visited.add(version)
      rec_stack.add(version)
      new_path = path + [version]

      node[:dependencies].each do |dep|
        result = dfs_detect_cycle(dep[:to], visited, rec_stack, new_path)
        cycles.concat(result) if result
      end

      rec_stack.delete(version)
      cycles.empty? ? nil : cycles.uniq
    end

    def topological_sort
      in_degree = Hash.new(0)
      @graph.each_key { |v| in_degree[v] = 0 }

      @graph.each do |version, node|
        node[:dependencies].each do |dep|
          in_degree[dep[:from]] += 1 if @graph.key?(dep[:from])
        end
      end

      queue = []
      in_degree.each do |version, degree|
        queue << version if degree == 0
      end

      sorted = []
      while queue.any?
        current = queue.shift
        sorted << current

        @graph.each do |version, node|
          node[:dependencies].each do |dep|
            if dep[:to] == current && @graph.key?(version)
              in_degree[version] -= 1
              queue << version if in_degree[version] == 0
            end
          end
        end
      end

      has_cycle = sorted.size != @graph.size
      {
        sorted: sorted,
        has_cycle: has_cycle,
        order: sorted.map { |v| @graph[v]&.dig(:migration) }.compact
      }
    end

    def to_terminal(result = nil)
      result ||= analyze
      cycles = detect_cycles

      output = []
      output << colorize("=" * 80, :cyan)
      output << colorize("Migration Dependency Analysis", :cyan)
      output << colorize("=" * 80, :cyan)
      output << ""

      output << colorize("Migrations Found (#{@migrations.size}):", :magenta)
      @migrations.each do |m|
        output << "  #{m[:version]} - #{m[:name]}"
      end
      output << ""

      output << colorize("Dependency Graph:", :magenta)
      @graph.each do |version, node|
        migration = node[:migration]
        deps = node[:dependencies]

        if deps.empty?
          output << "  #{colorize(version.to_s, :blue)} - #{migration[:name]} (no dependencies)"
        else
          output << "  #{colorize(version.to_s, :blue)} - #{migration[:name]} depends on:"
          deps.each do |dep|
            dep_migration = @graph[dep[:to]]&.dig(:migration)
            dep_name = dep_migration ? dep_migration[:name] : "unknown"
            type_label = dep[:type] == :foreign_key ? "FK" : "REF"
            output << "    #{colorize('→', :yellow)} #{dep[:to]} - #{dep_name} (#{type_label}: #{dep[:from_table]} → #{dep[:to_table]})"
          end
        end
      end
      output << ""

      if cycles.empty?
        output << colorize("✓ No circular dependencies found", :green)
      else
        output << colorize("✗ Circular dependencies detected!", :red)
        cycles.each_with_index do |cycle, idx|
          cycle_migrations = cycle.map do |v|
            m = @graph[v]&.dig(:migration)
            m ? "#{v} (#{m[:name]})" : v.to_s
          end
          output << "  Cycle #{idx + 1}: #{colorize(cycle_migrations.join(' → '), :red)}"
        end
      end
      output << ""

      if result[:has_cycle]
        output << colorize("⚠ Cannot determine execution order due to circular dependencies", :yellow)
      else
        output << colorize("Recommended Execution Order:", :magenta)
        result[:order].each_with_index do |m, idx|
          output << "  #{idx + 1}. #{m[:version]} - #{m[:name]}"
        end
      end

      output.join("\n")
    end

    def to_dot(result = nil)
      result ||= analyze
      cycles = detect_cycles

      dot = <<~DOT
        digraph MigrationDependencies {
          rankdir=LR;
          node [shape=box, style=filled, fillcolor="#e8f4f8", fontname="Arial", fontsize=10];
          edge [fontname="Arial", fontsize=8];

      DOT

      cycle_versions = Set.new
      cycles.each do |cycle|
        cycle.each { |v| cycle_versions.add(v) }
      end

      @graph.each do |version, node|
        migration = node[:migration]
        label = "#{version}\\n#{migration[:name]}"

        if cycle_versions.include?(version)
          dot << "  \"#{version}\" [label=\"#{label}\", fillcolor=\"#ffcccc\"];\n"
        else
          dot << "  \"#{version}\" [label=\"#{label}\"];\n"
        end
      end

      @graph.each do |version, node|
        node[:dependencies].each do |dep|
          label = "#{dep[:type]}\\n#{dep[:from_table]}→#{dep[:to_table]}"
          is_cycle = cycles.any? do |cycle|
            cycle.include?(version) && cycle.include?(dep[:to])
          end
          color = is_cycle ? "red" : "blue"
          dot << "  \"#{version}\" -> \"#{dep[:to]}\" [label=\"#{label}\", color=\"#{color}\"];\n"
        end
      end

      dot << "}\n"
      dot
    end

    private

    def colorize(text, color)
      "#{COLORS[color]}#{text}#{COLORS[:reset]}"
    end
  end
end
