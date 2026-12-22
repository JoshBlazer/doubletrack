# frozen_string_literal: true

# Exercises MysqlAdmin#copy against a real server and prints {check => true or what went
# wrong} as JSON. Run in shop's bundle, which has the client gems, by
# spec/integration/mysql_spec.rb: ruby -I lib spec/support/mysql_snapshot_check.rb URL
require "json"
require "timeout"
require "doubletrack/twin/mysql_admin"

settings = Doubletrack::Twin::Database.url_settings(ARGV.fetch(0))
admin = Doubletrack::Twin::MysqlAdmin.new(settings)
TEMPLATE = "dt_spec_#{Process.pid}_t"
OWN = "dt_spec_#{Process.pid}_own"

# A second connection, standing in for the app's.
app = admin.send(:connect)
query = ->(sql) { admin.send(:rows, app, sql) }
execute = ->(sql) { admin.send(:run, app, sql) }

# Everything that must be equal after a restore: structure, counters and rows.
state = lambda do |name|
  admin.send(:with_connection) do |c|
    contents = admin.send(:contents, c, name)
    rows = (contents.tables.keys + contents.views.keys).to_h { |t| [t, admin.send(:rows, c, "SELECT * FROM #{admin.send(:quote, t)}").sort_by(&:inspect)] }
    [contents.to_a, rows]
  end
end

results = {}
check = lambda do |name, &block|
  block.call
  Timeout.timeout(30) { admin.copy(TEMPLATE, OWN) }
  results[name] = (state.call(OWN) == state.call(TEMPLATE)) || "differs: #{state.call(OWN)} from #{state.call(TEMPLATE)}"
rescue => e
  results[name] = "#{e.class}: #{e.message}"
ensure
  app = admin.send(:connect) # a restore ends the app's connections
end

begin
  admin.recreate(TEMPLATE)
  execute.call("USE #{TEMPLATE}")
  execute.call("SET SESSION sql_mode = 'NO_AUTO_VALUE_ON_ZERO', time_zone = '+00:00'")
  [
    "CREATE TABLE users (id bigint NOT NULL AUTO_INCREMENT PRIMARY KEY, name varchar(50), shout varchar(50) GENERATED ALWAYS AS (upper(name)) STORED, " \
      "seen timestamp(6) NULL, doc json, raw varbinary(20), UNIQUE KEY (name))",
    "CREATE TABLE orders (id bigint NOT NULL AUTO_INCREMENT PRIMARY KEY, user_id bigint NOT NULL, cents int, FOREIGN KEY (user_id) REFERENCES users (id))",
    "CREATE TABLE `odd ``name` (`select` int, `a b` text)",
    "CREATE TABLE log (n int)",
    "INSERT INTO users (id, name, seen, doc, raw) VALUES (0, 'zero', '2026-03-29 01:30:00.123456', '{\"a\": [1, null]}', x'00FF27'), (7, 'it''s \\\\ é 🚂', NULL, NULL, NULL)",
    "INSERT INTO orders (user_id, cents) VALUES (0, 100), (7, 200)",
    "INSERT INTO `odd ``name` VALUES (1, 'x')",
    "CREATE VIEW b_view AS SELECT id FROM orders",
    "CREATE VIEW a_uses_b AS SELECT id FROM b_view", # sorts first, needs the other
    "CREATE TRIGGER log_orders AFTER INSERT ON orders FOR EACH ROW INSERT INTO log VALUES (NEW.id)"
  ].each { |sql| execute.call(sql) }

  on_own = lambda do |*statements|
    lambda do
      execute.call("USE #{OWN}")
      statements.each { |sql| execute.call(sql) }
    end
  end

  check.call("first restore") {}
  check.call("nothing changed") {}
  created = -> { query.call("SELECT table_name, create_time FROM information_schema.tables WHERE table_schema = '#{OWN}' AND table_type = 'BASE TABLE'").to_h }
  before = created.call
  sleep 1.1 # create_time has seconds
  check.call("rows changed, inserted and deleted", &on_own.call("UPDATE orders SET cents = 1 WHERE id = 1", "DELETE FROM orders WHERE id = 2"))
  after = created.call
  recopied = after.keys.reject { |t| after[t] == before[t] }
  results["only the changed table is copied"] = (recopied == ["orders"]) || "copied #{recopied}"
  check.call("a trigger wrote to another table", &on_own.call("INSERT INTO orders (user_id, cents) VALUES (7, 5)"))
  check.call("a rolled-back insert moved the counter", &on_own.call("START TRANSACTION", "INSERT INTO users (name) VALUES ('gone')", "ROLLBACK"))
  check.call("a parent table changed", &on_own.call("UPDATE users SET name = 'other' WHERE id = 7"))
  check.call("columns, tables and indexes added and dropped", &on_own.call("ALTER TABLE orders ADD COLUMN extra int", "CREATE TABLE more (id int)",
    "DROP TABLE `odd ``name`", "CREATE INDEX i ON log (n)"))
  check.call("a view and a trigger dropped", &on_own.call("DROP VIEW b_view", "DROP TRIGGER log_orders"))
  check.call("the database dropped", &on_own.call("DROP DATABASE #{OWN}"))
  check.call("another connection holds a lock", &on_own.call("START TRANSACTION", "UPDATE orders SET cents = 9", "SELECT * FROM users FOR UPDATE"))

  execute.call("CREATE PROCEDURE #{TEMPLATE}.p() SELECT 1")
  begin
    Doubletrack::Twin::MysqlAdmin.new(settings).copy(TEMPLATE, OWN)
    results["stored routines are refused"] = "copied without a word"
  rescue ArgumentError => e
    results["stored routines are refused"] = e.message.include?("stored routines and events are not supported yet: p") || e.message
  end
ensure
  admin.drop(TEMPLATE, OWN)
end
results["drop leaves nothing"] = admin.list("dt_spec_#{Process.pid}").empty?
puts JSON.generate(results)
