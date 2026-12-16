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

  # Starts the plugin with real threads, a fake manager database with the given settings, and fake source databases.
  # Returns the instance, the manager connections it opened, and a queue that gets each poll's query.
  def start_with_settings(settings)
    instance = create_driver(CONFIG).instance
    hash_tables = FakeHashTables.new
    managers = []
    instance.define_singleton_method(:get_manager_connection) do
      FakeMysqlClient.new do |sql|
        case sql
        when /FROM settings/ then settings
        when /\ASET SESSION/ then []
        else hash_tables.call(sql)
        end
      end.tap {|c| managers << c }
    end
    polled = Queue.new
    # The blocks below run on the instance, so the rows are made here.
    rows = users(1)
    instance.define_singleton_method(:get_origin_connection) do |config, _reconnect = true|
      FakeMysqlClient.new {|sql| polled << sql if sql == config['query']; rows }
    end
    instance.define_singleton_method(:emit_record) {|_tag, _record| }
    # The threads wait a moment instead of the interval, so that they end soon after stop.
    instance.define_singleton_method(:sleep) {|_seconds| Kernel.sleep(0.01) }
    instance.start
    [instance, managers, polled]
  end

  def test_get_settings_closes_its_connection
    instance, managers, polled = start_with_settings([setting])
    begin
      Timeout.timeout(10) { polled.pop }
      settings_connection = managers.find {|c| c.queries.any? {|q| q.include?('FROM settings') } }
      assert_true(settings_connection.closed?)
      assert_false(instance.instance_variable_get(:@manager_db).closed?)
    ensure
      instance.stop
      instance.shutdown
    end
    assert_empty(instance.log.out.logs.grep(/\[error\]/))
  end
end
