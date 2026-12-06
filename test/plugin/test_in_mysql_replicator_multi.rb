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

  # The hash of a new row waits in the buffer (bulk_insert_count, 50 by default) before it is written to hash_tables.
  # The polls before that compare the row with the buffer, so that it is sent once, and a change is sent as an update.
  def test_new_row_is_sent_once_while_its_hash_waits_in_the_buffer
    hash_tables = FakeHashTables.new
    instance, manager = instance_with_manager {|sql| hash_tables.call(sql) }
    instance.instance_variable_set(:@manager_db, manager)
    instance.instance_variable_set(:@hash_table_bulk_insert, [])
    events = []
    instance.define_singleton_method(:emit_record) {|tag, record| events << [tag[/insert|update/], record['id'], record['name']] }
    changed = {'id' => 1, 'name' => 'changed'}
    polls = [users(1), users(1), [changed], [changed]]
    polls.each {|rows| rows.each {|row| instance.send(:detect_insert_update, setting, row.dup) } }
    assert_equal([['insert', 1, 'user1'], ['update', 1, 'changed']], events)
    assert_empty(hash_tables.rows)
    instance.send(:flush_hash_table)
    assert_equal({['users', 1] => Digest::SHA1.hexdigest(changed.flatten.join)}, hash_tables.rows)
    # Once the buffer is written, the row is compared with hash_tables again.
    stored_hash_reads = -> { manager.queries.count {|q| q.start_with?('SELECT SQL_NO_CACHE setting_query_hash') } }
    reads_before = stored_hash_reads.call
    instance.send(:detect_insert_update, setting, changed.dup)
    assert_equal(reads_before + 1, stored_hash_reads.call)
    assert_equal(2, events.size)
  end

  # With enable_loose_delete 1, a row whose hash waits in the buffer can be sent as deleted. When it comes back before
  # the buffer is written, it is sent as an insert again.
  def test_deleted_row_that_comes_back_while_its_hash_waits_in_the_buffer_is_sent_again
    hash_tables = FakeHashTables.new
    instance, manager = instance_with_manager {|sql| hash_tables.call(sql) }
    instance.instance_variable_set(:@manager_db, manager)
    instance.instance_variable_set(:@hash_table_bulk_insert, [])
    events = []
    instance.define_singleton_method(:emit_record) {|tag, record| events << [tag[/insert|update|delete/], record['id']] }
    config = setting('enable_loose_delete' => 1)
    previous_id = nil
    [users(4, 5, 6), users(4, 6), users(4, 5, 6)].each do |rows|
      rows.each do |row|
        instance.send(:detect_insert_update, config, row.dup)
        instance.send(:detect_delete, config, row['id'], previous_id)
        previous_id = row['id']
      end
    end
    assert_equal([['insert', 4], ['insert', 5], ['insert', 6], ['delete', 5], ['insert', 5]], events)
  end
end
