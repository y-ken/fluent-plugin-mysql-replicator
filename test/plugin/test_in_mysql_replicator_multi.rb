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

  # hash_tables keeps the primary key in an INT column, so a key that does not read back the same from it (such as
  # "0012", "abc", "1.5" or a DECIMAL) could not be matched by its delete. Such rows are not sent and nothing is written
  # to hash_tables for them; they are logged once for each poll, with one of the keys. The rows around them are
  # replicated as before.
  def test_rows_whose_primary_key_is_not_an_integer_are_logged_and_not_sent
    hash_tables = FakeHashTables.new
    bad = [{'id' => '0012', 'name' => 'x'}, {'id' => 'abc', 'name' => 'y'}, {'id' => '1.5', 'name' => 'z'}, {'id' => BigDecimal('12'), 'name' => 'w'}]
    first, second = run_polls(setting, users(-1, 1) + bad + users(3), users(-1, 1) + bad + users(4), hash_tables: hash_tables)
    assert_equal([[-1, 'insert'], [1, 'insert'], [3, 'insert']], first.map {|tag, record| [record['id'], tag[/insert|update|delete/]] })
    assert_equal([[4, 'insert'], [3, 'delete']], second.map {|tag, record| [record['id'], tag[/insert|update|delete/]] })
    assert_equal([['users', -1], ['users', 1], ['users', 4]], hash_tables.rows.keys)
    skipped = logs('error').grep(/not an integer/)
    assert_equal(2, skipped.size)
    assert_match(/mysql_replicator_multi: skipped 4 rows whose primary key is not an integer \(setting_query_pk of hash_tables is INT\), such as "0012"\. :setting_name=>users :primary_key=>id$/, skipped.first)
  end
end
