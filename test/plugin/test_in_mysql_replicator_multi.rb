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

  # The hash was taken from row.flatten.join, which writes nil and "" the same way and has no separator between the
  # columns, so these changes were not updates.
  def test_change_between_null_and_empty_string_is_an_update
    _, second = run_polls(setting, [{'id' => 1, 'name' => nil}], [{'id' => 1, 'name' => ''}])
    assert_equal([['replicator.users.update.id', {'id' => 1, 'name' => ''}]], second)
  end

  def test_change_that_moves_characters_between_columns_is_an_update
    _, second = run_polls(setting, [{'id' => 1, 'a' => 'xb', 'b' => ''}], [{'id' => 1, 'a' => 'x', 'b' => 'b'}])
    assert_equal([['replicator.users.update.id', {'id' => 1, 'a' => 'x', 'b' => 'b'}]], second)
  end

  # hash_tables keeps the hashes of 1.4.x after an upgrade. A row whose stored hash is its old hash did not change, so
  # the new hash is stored without sending it, instead of sending every row as an update once.
  def test_hash_stored_by_an_older_version_is_replaced_without_sending_the_row
    hash_tables = FakeHashTables.new
    hash_tables.rows[['users', 1]] = Digest::SHA1.hexdigest(users(1).first.flatten.join)
    hash_tables.rows[['users', 2]] = Digest::SHA1.hexdigest({'id' => 2, 'name' => 'old'}.flatten.join)
    first, second, third = run_polls(setting, users(1, 2), users(1, 2), [{'id' => 1, 'name' => 'new'}, users(2).first], hash_tables: hash_tables)
    assert_equal([['replicator.users.update.id', {'id' => 2, 'name' => 'user2'}]], first)
    assert_equal([], second)
    assert_equal([['replicator.users.update.id', {'id' => 1, 'name' => 'new'}]], third)
    assert_equal(Digest::SHA1.hexdigest(Marshal.dump({'id' => 1, 'name' => 'new'})), hash_tables.rows[['users', 1]])
  end
end
