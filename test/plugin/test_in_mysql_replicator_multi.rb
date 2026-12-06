require 'helper'
require 'fluent/test/driver/input'
require 'fake_mysql_client'
require 'timeout'

class MysqlReplicatorMultiInputTest < Test::Unit::TestCase
  def setup
    Fluent::Test.setup
  end

  CONFIG = %[
    manager_host      localhost
    manager_port      3306
    manager_username  foo
    manager_password  bar
    tag               replicator.${name}.${event}.${primary_key}
  ]

  def create_driver(conf=CONFIG)
    Fluent::Test::Driver::Input.new(Fluent::Plugin::MysqlReplicatorMultiInput).configure(conf)
  end

  def test_configure
    assert_raise(Fluent::ConfigError) {
      d = create_driver('')
    }
    d = create_driver(CONFIG)
    assert_equal 'localhost', d.instance.manager_host
    assert_equal 3306, d.instance.manager_port
    assert_equal 'replicator_manager', d.instance.manager_database
  end

  # Returns the plugin instance with a fake manager database, whose queries are answered by the block.
  def instance_with_manager(conf=CONFIG, &responder)
    instance = create_driver(conf).instance
    manager = FakeMysqlClient.new(&responder)
    instance.define_singleton_method(:get_manager_connection) { manager }
    [instance, manager]
  end

  def setting(overrides = {})
    {
      'name' => 'users', 'query' => 'SELECT id, name FROM users ORDER BY id', 'prepared_query' => '',
      'primary_key' => 'id', 'interval' => 60, 'retry_interval' => 30, 'json_columns' => nil,
      'enable_delete' => 1, 'enable_loose_insert' => 0, 'enable_loose_delete' => 0, 'enable_retry' => 0,
    }.merge(overrides)
  end

  def users(*ids)
    ids.map {|id| {'id' => id, 'name' => "user#{id}"} }
  end

  # Runs poll(config) for one poll per table, and returns the events of each poll as [tag, record]. A table is the
  # rows of the query, or a Proc that returns them. The sleep after each poll moves on to the next table, and
  # hash_tables is a FakeHashTables that is written at once (bulk_insert_count 1).
  def run_polls(config, *tables, origin: nil, hash_tables: FakeHashTables.new)
    instance, manager = instance_with_manager(CONFIG + "bulk_insert_count 1\n") {|sql| hash_tables.call(sql) }
    instance.instance_variable_set(:@manager_db, manager)
    # Another connection to the manager database, such as one that reads the deletes, sees the same hash_tables.
    instance.define_singleton_method(:get_manager_connection) { FakeMysqlClient.new {|sql| hash_tables.call(sql) } }
    instance.instance_variable_set(:@mutex, Mutex.new)
    instance.instance_variable_set(:@running, true)
    instance.instance_variable_set(:@hash_table_bulk_insert, [])
    instance.instance_variable_set(:@hash_table_bulk_insert_last_time, Time.now)
    polls = [[]]
    instance.define_singleton_method(:emit_record) {|tag, record| polls.last << [tag, record] }
    instance.define_singleton_method(:get_origin_connection) do |_config, _reconnect = true|
      FakeMysqlClient.new do |sql|
        next origin.call(sql) if origin && sql != config['query']
        next [] unless sql == config['query']
        table = tables[polls.size - 1]
        table.respond_to?(:call) ? table.call : table
      end
    end
    instance.define_singleton_method(:sleep) do |seconds|
      next unless seconds == config['interval']
      if polls.size >= tables.size
        @running = false
      else
        polls << []
      end
    end
    @polled_instance = instance
    Timeout.timeout(10) { instance.poll(config) }
    polls
  end

  def logs(level)
    @polled_instance.log.out.logs.grep(/\[#{level}\]/)
  end

  def deletes(events)
    events.select {|tag, _| tag.include?('.delete.') }.map {|_, record| record['id'] }
  end

  # value_format iso8601 sends DATETIME and DECIMAL values with their microseconds and without the exponent, in the rows
  # and in the rows of nested queries. The hashes are taken from these strings, so the first poll after the option is
  # set sends the row again as an update, and a change only in the microseconds is an update.
  def test_value_format_iso8601
    row = lambda do |usec|
      {'id' => 1, 'ts' => Time.new(2026, 1, 1, 0, 0, Rational(usec, 1_000_000), '+09:00'), 'price' => BigDecimal('1.50'),
       'day' => Date.new(2026, 1, 1), 'items' => 'SELECT price FROM items WHERE user_id = ${id}'}
    end
    origin = ->(sql) { [{'price' => BigDecimal('12')}] }
    hash_tables = FakeHashTables.new
    default, = run_polls(setting, [row.call(100_000)], origin: origin, hash_tables: hash_tables)
    assert_equal({'id' => 1, 'ts' => '2026-01-01 00:00:00 +0900', 'price' => '0.15e1', 'day' => '2026-01-01',
                  'items' => [{'price' => '0.12e2'}]}, default.first.last)

    define_singleton_method(:create_driver) {|conf = CONFIG| super(conf + "value_format iso8601\n") }
    polls = run_polls(setting, [row.call(100_000)], [row.call(100_000)], [row.call(200_000)], origin: origin, hash_tables: hash_tables)
    assert_equal [['replicator.users.update.id', {'id' => 1, 'ts' => '2026-01-01T00:00:00.100000+09:00', 'price' => '1.5',
                   'day' => '2026-01-01', 'items' => [{'price' => '12'}]}]], polls[0]
    assert_equal [], polls[1]
    assert_equal ['replicator.users.update.id'], polls[2].map(&:first)
    assert_equal '2026-01-01T00:00:00.200000+09:00', polls[2].first.last['ts']
  end
end
