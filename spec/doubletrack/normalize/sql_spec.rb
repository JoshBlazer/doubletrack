# frozen_string_literal: true

require "doubletrack/normalize/sql"

RSpec.describe Doubletrack::Normalize::Sql do
  def norm(sql) = described_class.call(sql)

  it "canonicalizes whitespace, identifier quoting and placeholders" do
    a = norm(%(INSERT INTO "orders" ("user_id", "total_cents")\n  VALUES (?, ?) RETURNING "id"))
    b = norm("INSERT INTO `orders` (`user_id`, `total_cents`) VALUES ($1, $2) RETURNING id")
    expect(a).to eq(b)
    expect(a["sql"]).to eq("INSERT INTO orders (user_id, total_cents) VALUES (?, ?) RETURNING id")
    expect(a["literals"]).to eq([])
  end

  it "moves inline literals out of the text, in order" do
    out = norm(%(UPDATE "orders" SET "status" = 'cancelled', "total_cents" = 1999, "note" = 'it''s', "x" = NULL WHERE "id" = 3))
    expect(out["sql"]).to eq("UPDATE orders SET status = ?, total_cents = ?, note = ?, x = ? WHERE id = ?")
    expect(out["literals"]).to eq(["cancelled", 1999, "it's", nil, 3])
  end

  it "does not treat digits inside identifiers as literals" do
    expect(norm(%(UPDATE "t1" SET "col2" = ?))["literals"]).to eq([])
  end

  it "keeps booleans and decimals as literals" do
    expect(norm("UPDATE t SET a = TRUE, b = 1.50, c = -2")["literals"]).to eq([true, 1.5, -2])
  end

  describe "MySQL" do
    def mysql(sql) = described_class.call(sql, mysql: true)

    def named(sql) = mysql(sql).then { |c| described_class.name_literals(c["sql"], c["literals"]) }

    it "reads backslash escapes, doubled quotes and double-quoted strings" do
      out = mysql(%q(UPDATE `t` SET `a` = 'it\'s', `b` = 'C:\\\\', `c` = 'x''y\nz', `d` = "say ""hi""", `e` = '100\%'))
      expect(out["sql"]).to eq("UPDATE t SET a = ?, b = ?, c = ?, d = ?, e = ?")
      expect(out["literals"]).to eq(["it's", "C:\\", "x'y\nz", 'say "hi"', "100%"])
    end

    it "keeps binary literals whole" do
      expect(mysql("INSERT INTO `t` (`raw`) VALUES (x'00ff27')")).to eq("sql" => "INSERT INTO t (raw) VALUES (?)", "literals" => ["x'00ff27'"])
    end

    it "leaves the standard reading alone: a backslash is a character there" do
      expect(norm(%q(UPDATE "t" SET "a" = 'C:\\', "b" = 'x'))["literals"]).to eq(["C:\\", "x"])
    end

    it "names the values of a single-row insert, an update and a delete by column" do
      expect(named("INSERT INTO `orders` (`user_id`, `status`) VALUES (1, 'pending')")).to eq([{"user_id" => 1, "status" => "pending"}, []])
      expect(named("UPDATE `orders` SET `orders`.`status` = 'cancelled', `orders`.`note` = NULL WHERE `orders`.`id` = 3"))
        .to eq([{"status" => "cancelled", "note" => nil, "id" => 3}, []])
      expect(named("DELETE FROM `orders` WHERE `orders`.`id` = 3")).to eq([{"id" => 3}, []])
    end

    it "leaves a value without a plain column, or whose column is taken, where it was" do
      expect(named("UPDATE t SET n = n + 1, s = 'a' WHERE s = 'b' AND x >= 5 LIMIT 2")).to eq([{"s" => "a"}, [1, "b", 5, 2]])
      expect(named("INSERT INTO t (a, b) VALUES (1, 2), (3, 4)")).to eq([{}, [1, 2, 3, 4]])
      expect(named("INSERT INTO t (a, b) VALUES (1, NOW())")).to eq([{}, [1]])
      expect(named("INSERT INTO t (a) VALUES (1) ON DUPLICATE KEY UPDATE a = 2, b = 3")).to eq([{"a" => 1, "b" => 3}, [2]])
      expect(named("UPDATE t SET a = 1 WHERE id = ?")).to eq([{}, [1]])
    end
  end

  describe "properties" do
    random = Random.new(3)

    it "is idempotent on its own output, and sensitive to literal values" do
      100.times do
        value = random.rand(10_000)
        text = random.bytes(3).unpack1("H*")
        sql = %(UPDATE "orders"  SET "a" = #{value}, "b" = '#{text}' WHERE "id" = ?)
        once = norm(sql)
        expect(norm(once["sql"])["sql"]).to eq(once["sql"])
        expect(once["literals"]).to eq([value, text])
        expect(norm(sql.sub(value.to_s, (value + 1).to_s))).not_to eq(once)
      end
    end
  end
end
