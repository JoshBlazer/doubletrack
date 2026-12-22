# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tmpdir"

# Exit check for MySQL (ADR 0041), the M10 checks on another server. Runs when
# SHOP_DATABASE_URL is a mysql2:// or trilogy:// URL of a MySQL 8.0+ server and
# BUNDLE_WITH=mysql installed shop's client gems (CI job "integration shop on MySQL").
RSpec.describe "doubletrack on shop with MySQL", :integration do
  root = File.expand_path("../..", __dir__)
  shop = File.join(root, "fixtures/apps/shop")

  def cli(root, *args)
    Open3.capture3(RbConfig.ruby, File.join(root, "exe/doubletrack"), *args, chdir: root)
  end

  def in_app(app, gemfile, *command)
    Bundler.with_unbundled_env do
      env = {"BUNDLE_GEMFILE" => File.join(app, gemfile), "BUNDLE_WITH" => "mysql", "SHOP_DATABASE_URL" => ENV["SHOP_DATABASE_URL"]}
      Open3.capture2e(env, "bundle", "exec", *command, chdir: app)
    end
  end

  before(:all) do
    unless ENV["SHOP_DATABASE_URL"].to_s.match?(/\A(mysql2|trilogy):/)
      skip "set SHOP_DATABASE_URL to a mysql2:// or trilogy:// URL (and BUNDLE_WITH=mysql) to run the MySQL checks"
    end

    @tmp = Dir.mktmpdir("doubletrack-mysql-")
    @stdout, @stderr, @status = cli(root, "run", shop, "--out", File.join(@tmp, "runs"), "--seed", "42",
      "--baseline", File.join(@tmp, "baseline.yml"))
    @results = Dir.glob(File.join(@tmp, "runs", "*")).find { |d| File.directory?(d) }
    raise "doubletrack run failed: #{@stdout}\n#{@stderr}" unless @results

    @run = JSON.parse(File.read(File.join(@results, "run.json")))
    @findings = JSON.parse(File.read(File.join(@results, "findings.json")))["findings"]
    @repros = JSON.parse(File.read(File.join(@results, "repros.json")))
  end

  after(:all) { FileUtils.rm_rf(@tmp) if @tmp }

  it "replays every twin on its own MySQL database" do
    expect(@status.exitstatus).to eq(1), "#{@stdout}\n#{@stderr}"
    %w[control_a control_a_prime candidate_b].each do |role|
      expect(@run.dig("twins", role, "database", "adapter")).to eq("mysql")
      expect(@run.dig("twins", role, "database", "name")).to match(/\Adt_\h{10}_#{role}\z/)
    end
    expect(@run.dig("snapshots", "default", "tables")).to include("orders" => 0)
  end

  it "is deterministic: control A and control A′ agree everywhere (M2), as on SQLite" do
    expect(@run.dig("noise", "a_vs_a_prime_differences")).to eq(0)
  end

  it "finds shop's change with a verified reproduction (M3/M4), with the same finding id as on SQLite" do
    expect(@findings.map { |f| f["id"] }).to eq(["f-bb3068808cf1"])
    expect(@repros["repros"].map { |r| r["status"] }).to eq(["reproduced"])
    expect(@repros["repros"].first["snapshot"]).to end_with(".mysql.json")
  end

  it "ships a reproduction that passes on the current Rails and fails on the next, run for real" do
    file = File.join(@results, @repros["repros"].first["file"])
    output, status = in_app(shop, "Gemfile", "ruby", "-I", File.join(root, "lib"), "-Itest", file)
    expect(status).to be_success, output
    output, status = in_app(shop, "Gemfile.next", "ruby", "-I", File.join(root, "lib"), "-Itest", file)
    expect(status).not_to be_success, output
    expect(output).to include("unexpected end of input")
  end

  it "restores a snapshot exactly, whatever a session did to the database" do
    output, status = in_app(shop, "Gemfile", "ruby", "-I", File.join(root, "lib"), File.join(root, "spec/support/mysql_snapshot_check.rb"),
      ENV.fetch("SHOP_DATABASE_URL"))
    expect(status).to be_success, output
    results = JSON.parse(output.lines.last)
    expect(results.reject { |_, result| result == true }).to eq({})
    expect(results.size).to eq(13)
  end

  it "leaves no database behind" do
    script = 'require "doubletrack/twin/mysql_admin"; include Doubletrack::Twin; ' \
             'puts "left:" + MysqlAdmin.new(Database.url_settings(ENV.fetch("SHOP_DATABASE_URL"))).list("dt_").join(",")'
    output, status = in_app(shop, "Gemfile", "ruby", "-I", File.join(root, "lib"), "-e", script)
    expect(status).to be_success, output
    expect(output.lines.last.strip).to eq("left:")
  end
end
