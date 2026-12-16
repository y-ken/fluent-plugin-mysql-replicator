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

  # A failed flush, such as a timeout of the manager database, is logged, and the buffer is flushed again later.
  def test_hash_table_flusher_survives_a_failed_flush
    inserts = 0
    instance = nil
    instance, manager = instance_with_manager(CONFIG + "bulk_insert_timeout 0\n") do |sql|
      next [] unless sql.start_with?('INSERT')
      inserts += 1
      raise Mysql2::Error, 'Lost connection to MySQL server during query' if inserts == 1
      instance.instance_variable_set(:@running, false)
      []
    end
    instance.instance_variable_set(:@manager_db, manager)
    instance.instance_variable_set(:@mutex, Mutex.new)
    instance.instance_variable_set(:@running, true)
    instance.instance_variable_set(:@hash_table_bulk_insert, ["('setting','1','hash')"])
    instance.instance_variable_set(:@hash_table_bulk_insert_last_time, Time.now - 60)
    assert_nothing_raised { Timeout.timeout(10) { instance.hash_table_flusher } }
    assert_equal(2, inserts)
    assert_empty(instance.instance_variable_get(:@hash_table_bulk_insert))
  end

  # A row that hash_tables cannot hold, such as a primary key out of the range of INT, failed every flush, so the rows
  # of every setting stayed out of hash_tables and were sent as inserts again on every poll. The other rows are
  # written, and that one is dropped.
  def test_row_that_hash_tables_cannot_hold_does_not_block_the_others
    written = []
    instance, manager = instance_with_manager(CONFIG) do |sql|
      next [] unless sql.start_with?('INSERT')
      values = sql.scan(/\('([^']*)','([^']*)','([^']*)'\)/)
      if values.any? {|_, pk, _| pk.to_i > 2147483647 }
        raise Mysql2::Error.new("Out of range value for column 'setting_query_pk' at row 1", nil, 1264, '22003')
      end
      written.concat(values.map {|name, pk, _| [name, pk] })
      []
    end
    instance.instance_variable_set(:@manager_db, manager)
    instance.instance_variable_set(:@hash_table_bulk_insert, ["('users','1','h')", "('big','3000000000','h')", "('users','2','h')"])
    instance.flush_hash_table
    assert_equal([['users', '1'], ['users', '2']], written)
    assert_empty(instance.instance_variable_get(:@hash_table_bulk_insert))
    errors = instance.log.out.logs.grep(/\[error\]/)
    assert_equal(1, errors.grep(/dropped 1 rows that hash_tables cannot hold, with MySQL error 1264 \(SQLSTATE 22003\)/).size)
    assert_empty(errors.grep(/3000000000/))
  end

  # A primary key such as a date or '12abc' in the INT column is "Data truncated" (1265) in strict mode.
  def test_primary_key_truncated_by_hash_tables_does_not_block_the_others
    written = []
    instance, manager = instance_with_manager(CONFIG) do |sql|
      next [] unless sql.start_with?('INSERT')
      values = sql.scan(/\('([^']*)','([^']*)','([^']*)'\)/)
      raise Mysql2::Error.new("Data truncated for column 'setting_query_pk' at row 1", nil, 1265, '01000') if values.any? {|_, pk, _| pk.include?('-') }
      written.concat(values.map {|name, pk, _| [name, pk] })
      []
    end
    instance.instance_variable_set(:@manager_db, manager)
    instance.instance_variable_set(:@hash_table_bulk_insert, ["('users','1','h')", "('days','2026-11-01','h')"])
    instance.flush_hash_table
    assert_equal([['users', '1']], written)
    assert_empty(instance.instance_variable_get(:@hash_table_bulk_insert))
  end

  # A failure of another kind, such as a lost connection while the rows are written one by one, keeps the rows that
  # are not written yet. The rows written before it leave the buffer, so that a later flush does not write their old
  # hashes over the ones that a poll has updated since.
  def test_lost_connection_while_writing_rows_one_by_one_keeps_the_rows_not_written
    inserts = 0
    instance, manager = instance_with_manager(CONFIG) do |sql|
      next [] unless sql.start_with?('INSERT')
      inserts += 1
      next [] if inserts == 2
      raise Mysql2::Error.new("Out of range value", nil, 1264, '22003') if inserts <= 3
      raise Mysql2::Error.new("Lost connection to MySQL server during query", nil, 2013, 'HY000')
    end
    instance.instance_variable_set(:@manager_db, manager)
    instance.instance_variable_set(:@hash_table_bulk_insert, ["('users','1','h')", "('big','3000000000','h')", "('users','2','h')"])
    error = assert_raise(Mysql2::Error) { instance.flush_hash_table }
    assert_equal(2013, error.error_number)
    assert_equal(["('users','2','h')"], instance.instance_variable_get(:@hash_table_bulk_insert))
    assert_equal(1, instance.log.out.logs.grep(/\[error\].*dropped 1 rows that hash_tables cannot hold/).size)
  end

  # An error of the account or the table, such as "INSERT command denied" (1142, 42000), is not a row that hash_tables
  # cannot hold: the buffer stays for the next flush, as for a lost connection.
  def test_insert_denied_keeps_the_buffer
    instance, manager = instance_with_manager(CONFIG) do |sql|
      next [] unless sql.start_with?('INSERT')
      raise Mysql2::Error.new("INSERT command denied to user 'replicator'@'localhost' for table 'hash_tables'", nil, 1142, '42000')
    end
    instance.instance_variable_set(:@manager_db, manager)
    instance.instance_variable_set(:@hash_table_bulk_insert, ["('users','1','h')", "('users','2','h')"])
    assert_raise(Mysql2::Error) { instance.flush_hash_table }
    assert_equal(["('users','1','h')", "('users','2','h')"], instance.instance_variable_get(:@hash_table_bulk_insert))
  end
end
