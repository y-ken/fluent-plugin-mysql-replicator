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

  # The values in the SQL of hash_tables are escaped with backslashes, so the manager session drops
  # NO_BACKSLASH_ESCAPES. With it, Mysql2::Client#escape raises (as seen with mysql2 0.5.7 built against
  # libmysqlclient 8.0). An init_command is sent again on each reconnect.
  def test_manager_session_drops_no_backslash_escapes
    options = nil
    Mysql2::Client.define_singleton_method(:new) {|opts| options = opts }
    create_driver.instance.send(:get_manager_connection)
    assert_equal "SET SESSION sql_mode = REPLACE(@@SESSION.sql_mode, 'NO_BACKSLASH_ESCAPES', SPACE(0))", options[:init_command]
  ensure
    Mysql2::Client.singleton_class.send(:remove_method, :new)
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

  # A quote in the name of a setting or in a primary key is escaped in the SQL of hash_tables, so that it cannot end the
  # string and add a row for another setting.
  def test_values_in_the_sql_of_hash_tables_are_escaped
    statements = []
    hash_tables = Object.new
    hash_tables.define_singleton_method(:call) do |sql|
      statements << sql
      sql.include?('SELECT') && statements.any? {|q| q.start_with?('INSERT') } ? [{'setting_query_hash' => 'old'}] : []
    end
    id = "1','x'),('other','7"
    run_polls(setting('name' => "bob's", 'enable_delete' => 0), [{'id' => id, 'name' => 'a'}], [{'id' => id, 'name' => 'b'}], hash_tables: hash_tables)
    name, pk = Mysql2::Client.escape("bob's"), Mysql2::Client.escape(id)
    insert, update = statements.grep(/\A(INSERT|UPDATE)/)
    assert_match(/VALUES \('#{Regexp.escape(name)}','#{Regexp.escape(pk)}','\h+'\)/, insert)
    assert_match(/WHERE setting_name = '#{Regexp.escape(name)}' AND setting_query_pk = '#{Regexp.escape(pk)}'\z/, update)
    assert_true(statements.grep(/SELECT/).all? {|sql| sql.include?("setting_name = '#{name}'") }, statements.inspect)
    # Escaped on the manager connection, which knows the character set of its session.
    assert_include(@polled_instance.instance_variable_get(:@manager_db).escaped, id)
  end

  # The name of a setting is escaped in the SQL that finds and removes the deleted rows, too.
  def test_name_in_the_sql_of_deletes_is_escaped
    statements = []
    hash_tables = Object.new
    hash_tables.define_singleton_method(:call) do |sql|
      statements << sql
      sql.include?('setting_query_pk <') ? [{'setting_query_pk' => 2}] : []
    end
    events, = run_polls(setting('name' => "bob's"), users(1, 3), hash_tables: hash_tables)
    name = Regexp.escape(Mysql2::Client.escape("bob's"))
    assert_equal [2], deletes(events)
    assert_match(/WHERE setting_name = '#{name}'\s+AND setting_query_pk > 1 AND setting_query_pk < 3\z/, statements.grep(/setting_query_pk </).first.to_s)
    assert_match(/\ADELETE FROM hash_tables WHERE setting_name = '#{name}' AND setting_query_pk IN\(2\)\z/, statements.grep(/\ADELETE/).first.to_s)
  end
end
