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
    hash_tables = HashTablesWithKeyType.new('int', 'int(11)')
    bad = [{'id' => '0012', 'name' => 'x'}, {'id' => 'abc', 'name' => 'y'}, {'id' => '1.5', 'name' => 'z'}, {'id' => BigDecimal('12'), 'name' => 'w'}]
    first, second = run_polls(setting, users(-1, 1) + bad + users(3), users(-1, 1) + bad + users(4), hash_tables: hash_tables)
    assert_equal([[-1, 'insert'], [1, 'insert'], [3, 'insert']], first.map {|tag, record| [record['id'], tag[/insert|update|delete/]] })
    assert_equal([[4, 'insert'], [3, 'delete']], second.map {|tag, record| [record['id'], tag[/insert|update|delete/]] })
    assert_equal([['users', -1], ['users', 1], ['users', 4]], hash_tables.rows.keys)
    skipped = logs('error').grep(/does not read back the same/)
    assert_equal(2, skipped.size)
    assert_match(/mysql_replicator_multi: skipped 4 rows whose primary key does not read back the same from setting_query_pk of hash_tables \(not an integer, or out of the range of its type\), such as "0012"\. :setting_name=>users :primary_key=>id$/, skipped.first)
  end

  # With enable_retry 0, an error in the middle of the rows leaves the poll, and the rows skipped before it are
  # logged all the same.
  def test_rows_whose_primary_key_is_not_an_integer_are_logged_when_the_read_fails_after_them
    table = Enumerator.new do |rows|
      rows << {'id' => 'abc', 'name' => 'x'}
      raise Mysql2::Error, 'Lost connection to MySQL server during query'
    end
    run_polls(setting, table)
    assert_equal(1, logs('error').grep(/skipped 1 rows whose primary key does not read back the same/).size)
    assert_equal(1, logs('error').grep(/Lost connection/).size)
  end

  # hash_tables whose setting_query_pk has the type that information_schema.COLUMNS gives (none for nil).
  class HashTablesWithKeyType < FakeHashTables
    def initialize(data_type, column_type)
      super()
      @column = data_type && {'data_type' => data_type, 'column_type' => column_type}
    end

    def call(sql)
      return [@column].compact if sql.include?('information_schema.COLUMNS')
      super
    end
  end

  # The range of the keys is that of the type of setting_query_pk, so a key that the column cannot hold is skipped as
  # "0012" is, and a column widened to BIGINT takes the keys beyond INT.
  data('int', ['int', 'int(11)', [-2147483648, 2147483647], [-2147483649, 2147483648]])
  data('bigint', ['bigint', 'bigint', [-9223372036854775808, 2147483648, 9223372036854775807], [9223372036854775808]])
  data('bigint unsigned', ['bigint', 'bigint unsigned', [0, 18446744073709551615], [-1, 18446744073709551616]])
  def test_keys_out_of_the_range_of_setting_query_pk_are_logged_and_not_sent(data)
    data_type, column_type, sent, skipped = data
    first, = run_polls(setting, users(*(sent + skipped).sort), hash_tables: HashTablesWithKeyType.new(data_type, column_type))
    assert_equal(sent, first.map {|_, record| record['id'] })
    assert_equal(1, logs('error').grep(/skipped #{skipped.size} rows whose primary key does not read back the same/).size)
    assert_empty(logs('warn').grep(/not checked against the range/))
  end

  # When the type cannot be read, the keys are not checked against a range, with one warning for all the polls.
  def test_keys_are_not_checked_against_a_range_when_the_type_of_setting_query_pk_cannot_be_read
    first, second = run_polls(setting, users(2147483648), users(2147483648, 2147483649), hash_tables: HashTablesWithKeyType.new(nil, nil))
    assert_equal([2147483648], first.map {|_, record| record['id'] })
    assert_equal([2147483649], second.map {|_, record| record['id'] })
    assert_equal(1, logs('warn').grep(/not checked against the range of setting_query_pk of hash_tables/).size)
  end

  # Each setting has a poller, and a type that cannot be read is not read again for each of them.
  def test_the_type_of_setting_query_pk_is_read_once_when_it_cannot_be_read
    instance, manager = instance_with_manager {|sql| [] }
    instance.instance_variable_set(:@manager_db, manager)
    2.times { assert_nil(instance.setting_query_pk_range) }
    assert_equal(1, manager.queries.size)
    assert_equal(1, instance.log.out.logs.grep(/not checked against the range/).size)
  end
end
