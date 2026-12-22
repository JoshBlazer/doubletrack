# frozen_string_literal: true

require "doubletrack/recorder/recorder"

RSpec.describe Doubletrack::Recorder::Recorder do
  it "names the table of a write, in each database's syntax" do
    {
      %(INSERT INTO "orders" ("a") VALUES (?)) => "orders",
      "INSERT OR IGNORE INTO orders (a) VALUES (1)" => "orders",
      "UPDATE OR REPLACE orders SET a = 1" => "orders",
      "DELETE FROM `orders` WHERE id = 1" => "orders",
      "INSERT IGNORE INTO `orders` (`a`) VALUES (1)" => "orders",
      "INSERT LOW_PRIORITY IGNORE INTO orders (a) VALUES (1)" => "orders",
      "REPLACE INTO orders (a) VALUES (1)" => "orders",
      "UPDATE IGNORE `orders` SET a = 1" => "orders",
      "DELETE `orders` FROM `orders` INNER JOIN `users` ON 1 = 1" => "orders",
      "DELETE o.* FROM orders o JOIN users u ON 1 = 1" => "orders"
    }.each { |sql, table| expect([sql, sql[described_class::SQL_TABLE, 1]]).to eq([sql, table]) }
  end
end
