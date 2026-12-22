# frozen_string_literal: true

require_relative "database"

module Doubletrack
  module Twin
    # Database-level statements for MySQL twins (ADR 0041, docs/design/mysql.md), on a
    # separate connection made with the app's own client gem (mysql2 or trilogy), never
    # through the app's pool.
    class MysqlAdmin
      MIN_VERSION = [8, 0].freeze
      LOCK_WAIT_S = 60
      # Settings of the app's connection that this one must not have: which database, how
      # Active Record uses the connection, and limits meant for the app's own queries.
      NOT_FORWARDED = %w[adapter database encoding charset collation variables init_command strict prepared_statements
        pool timeout checkout_timeout idle_timeout reaping_frequency read_timeout write_timeout].freeze

      TRILOGY_SSL_MODES = {"DISABLED" => :SSL_DISABLED, "PREFERRED" => :SSL_PREFERRED_NOVERIFY, "REQUIRED" => :SSL_REQUIRED_NOVERIFY,
                           "VERIFY_CA" => :SSL_VERIFY_CA, "VERIFY_IDENTITY" => :SSL_VERIFY_IDENTITY}.freeze

      # One database's structure. tables: name => CREATE TABLE; views: name => CREATE VIEW;
      # triggers: name => {"table", "sql_mode", "sql"}.
      Contents = Struct.new(:tables, :views, :triggers)

      # @param settings [Hash] the app's connection configuration, string keys
      def initialize(settings)
        @driver = settings.fetch("adapter")
        require @driver
        @settings = settings
        @templates = {}
        @checksums = {}
      end

      # @return [Hash] what to change in the app's Active Record configuration to reach `name`
      def connection_to(name) = {database: name}

      def ensure_database!(name)
        with_connection do |c|
          check_version!(c)
          create(c, name)
        end
      rescue client_error => e
        raise unless error_code(e) == 1044 # access denied to the database

        raise ArgumentError, "#{e.message}. Doubletrack gives each app process its own database: " \
          "GRANT ALL PRIVILEGES ON `dt\\_%`.* TO the user of the test database (docs/design/mysql.md)"
      end

      # A fresh, empty database (dropping one left over from an earlier run).
      def recreate(name)
        [@templates, @checksums].each { |cache| cache.delete(name) }
        with_connection { |c| reset(c, name) }
      end

      # Makes `name` equal to `template`, copying only the tables that differ: by their
      # definition, which includes the AUTO_INCREMENT counter, or by CHECKSUM TABLE.
      def copy(template, name)
        with_connection do |c|
          end_connections(c, name)
          wanted = @templates[template] ||= contents(c, template)
          current = exists_on?(c, name) ? contents(c, name) : nil
          unless current && current.views == wanted.views && current.triggers == wanted.triggers
            reset(c, name)
            current = Contents.new({}, {}, {})
            rebuilt = true
          end
          changed = changed_tables(c, template, name, wanted, current)
          use(c, name)
          (current.tables.keys - wanted.tables.keys).chain(changed & current.tables.keys).each { |t| run(c, "DROP TABLE #{quote(t)}") }
          changed.each { |t| run(c, wanted.tables.fetch(t)) }
          changed.each { |t| copy_rows(c, template, t) }
          wanted.triggers.each_value { |t| create_trigger(c, t) if changed.include?(t["table"]) }
          create_views(c, wanted.views) if rebuilt
        end
      end

      def exists?(name) = with_connection { |c| exists_on?(c, name) }

      # Bytes InnoDB reports for the database's tables and indexes.
      def size(name)
        with_connection do |c|
          run(c, "SET SESSION information_schema_stats_expiry = 0")
          rows(c, "SELECT COALESCE(SUM(data_length + index_length), 0) FROM information_schema.tables WHERE table_schema = #{literal(c, name)}").first.first.to_i
        end
      end

      def drop(*names)
        with_connection do |c|
          names.each do |n|
            end_connections(c, n)
            run(c, "DROP DATABASE IF EXISTS #{quote(n)}")
          end
        end
      end

      # Databases named with the given prefix (leftovers of crashed runs).
      def list(prefix)
        with_connection do |c|
          rows(c, "SELECT schema_name FROM information_schema.schemata ORDER BY schema_name").flatten.select { |n| n.start_with?(prefix) }
        end
      end

      private

      def reset(connection, name)
        end_connections(connection, name)
        run(connection, "DROP DATABASE IF EXISTS #{quote(name)}")
        create(connection, name)
      end

      # With the character set the app's own `db:create` would use.
      def create(connection, name)
        collation = @settings["collation"]
        charset = @settings["charset"] || @settings["encoding"] || "utf8mb4"
        default = collation ? "COLLATE #{quote(collation)}" : "CHARACTER SET #{quote(charset)}"
        run(connection, "CREATE DATABASE IF NOT EXISTS #{quote(name)} DEFAULT #{default}")
      end

      def exists_on?(connection, name)
        rows(connection, "SELECT 1 FROM information_schema.schemata WHERE schema_name = #{literal(connection, name)}").any?
      end

      # Ends every other connection on `name`: those the app's own threads hold could keep a
      # table locked (RISKS R18). A user may always end their own connections.
      def end_connections(connection, name)
        own = rows(connection, "SELECT CONNECTION_ID()").first.first
        rows(connection, "SHOW FULL PROCESSLIST").each do |id, _user, _host, database, *|
          next if id == own || database != name

          begin
            run(connection, "KILL #{Integer(id)}")
          rescue client_error => e
            raise unless error_code(e) == 1094 # it has ended already
          end
        end
      end

      # Selected first: SHOW CREATE VIEW names the database only when it isn't the current one.
      def contents(connection, name)
        use(connection, name)
        kinds = rows(connection, "SHOW FULL TABLES").to_h
        refuse_routines!(connection, name)
        Contents.new(
          kinds.select { |_, kind| kind == "BASE TABLE" }.to_h { |t, _| [t, rows(connection, "SHOW CREATE TABLE #{quote(t)}").first[1]] },
          kinds.select { |_, kind| kind == "VIEW" }.to_h { |v, _| [v, rows(connection, "SHOW CREATE VIEW #{quote(v)}").first[1]] },
          rows(connection, "SHOW TRIGGERS").to_h do |trigger, _event, table, *|
            _, sql_mode, sql = rows(connection, "SHOW CREATE TRIGGER #{quote(trigger)}").first
            [trigger, {"table" => table, "sql_mode" => sql_mode, "sql" => sql}]
          end
        )
      end

      def refuse_routines!(connection, name)
        schema = literal(connection, name)
        found = rows(connection, "SELECT routine_name FROM information_schema.routines WHERE routine_schema = #{schema} " \
          "UNION ALL SELECT event_name FROM information_schema.events WHERE event_schema = #{schema}").flatten
        return if found.empty?

        raise ArgumentError, "MySQL stored routines and events are not supported yet: #{found.join(", ")} (docs/design/mysql.md)"
      end

      def changed_tables(connection, template, name, wanted, current)
        same = wanted.tables.keys.select { |t| current.tables[t] == wanted.tables[t] }
        expected = @checksums[template] ||= checksums(connection, template, wanted.tables.keys)
        actual = checksums(connection, name, same)
        wanted.tables.keys - same.select { |t| actual.fetch(t) == expected.fetch(t) }
      end

      # @return [Hash] table => checksum of its rows, whatever their order
      def checksums(connection, database, tables)
        return {} if tables.empty?

        values = rows(connection, "CHECKSUM TABLE #{tables.map { |t| "#{quote(database)}.#{quote(t)}" }.join(", ")}").map(&:last)
        tables.zip(values).to_h
      end

      # Every column but the generated ones, which MySQL computes and doesn't let us set.
      def copy_rows(connection, template, table)
        columns = rows(connection, "SELECT column_name FROM information_schema.columns WHERE table_schema = #{literal(connection, template)} " \
          "AND table_name = #{literal(connection, table)} AND generation_expression = '' ORDER BY ordinal_position").flatten
        list = columns.map { |column| quote(column) }.join(", ")
        run(connection, "INSERT INTO #{quote(table)} (#{list}) SELECT #{list} FROM #{quote(template)}.#{quote(table)}")
      end

      def create_trigger(connection, trigger)
        run(connection, "SET SESSION sql_mode = #{literal(connection, trigger["sql_mode"])}")
        run(connection, trigger["sql"])
      ensure
        run(connection, "SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO'")
      end

      # A view may use another that comes later, so go round until all are created.
      def create_views(connection, views)
        until views.empty?
          left = views.reject do |_, sql|
            run(connection, sql)
            true
          rescue client_error => e
            raise unless error_code(e) == 1146 # no such table (yet)

            @view_error = e
            false
          end
          raise @view_error if left.size == views.size

          views = left
        end
      end

      def use(connection, name) = run(connection, "USE #{quote(name)}")

      def check_version!(connection)
        text = rows(connection, "SELECT VERSION()").first.first.to_s
        raise ArgumentError, "MariaDB (#{text}) is not supported yet: Doubletrack needs MySQL 8.0 or newer" if text.match?(/mariadb/i)
        return if (text.scan(/\d+/).first(2).map(&:to_i) <=> MIN_VERSION) >= 0

        raise ArgumentError, "MySQL #{text} is too old: Doubletrack needs 8.0 or newer (docs/design/mysql.md)"
      end

      def quote(name) = "`#{name.to_s.gsub("`", "``")}`"

      def literal(connection, text) = "'#{connection.escape(text.to_s)}'"

      # @return [Array<Array>]
      def rows(connection, sql)
        result = run(connection, sql)
        (@driver == "trilogy") ? result.rows : result.to_a
      end

      def run(connection, sql)
        (@driver == "trilogy") ? connection.query(sql) : connection.query(sql, as: :array)
      end

      def client_error = (@driver == "trilogy") ? Trilogy::Error : Mysql2::Error

      def error_code(error) = (@driver == "trilogy") ? error.error_code : error.error_number

      # Session settings are mysqldump's: a row with id 0 keeps it, times are copied
      # unconverted, and tables can be created and filled in any order.
      def with_connection
        connection = connect
        run(connection, "SET NAMES utf8mb4")
        run(connection, "SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO', time_zone = '+00:00', foreign_key_checks = 0, " \
          "unique_checks = 0, lock_wait_timeout = #{LOCK_WAIT_S}")
        yield connection
      ensure
        connection&.close
      end

      # Values from a URL are strings, and the clients want numbers for ports and timeouts.
      def connect
        options = @settings.except(*NOT_FORWARDED).compact.to_h do |key, value|
          [key.to_sym, (value.is_a?(String) && key.match?(/\A(port|connect_timeout)\z/)) ? Integer(value) : value]
        end
        return Mysql2::Client.new(options) unless @driver == "trilogy"

        # As Active Record's Trilogy adapter: the socket wins over the host, and ssl_mode takes
        # mysql2's names.
        options.delete(:host) if options[:socket]
        mode = options[:ssl_mode].to_s.upcase.delete_prefix("SSL_MODE_")
        options[:ssl_mode] = Trilogy.const_get(TRILOGY_SSL_MODES[mode]) if TRILOGY_SSL_MODES.key?(mode)
        Trilogy.new(options)
      end
    end
  end
end
