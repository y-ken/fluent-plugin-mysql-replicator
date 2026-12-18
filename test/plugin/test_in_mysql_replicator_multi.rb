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

  # A quote in the name of a setting or in a primary key is escaped in the SQL of hash_tables, so that it cannot end the
  # string and add a row for another setting.
  def test_values_in_the_sql_of_hash_tables_are_escaped
    statements = []
    hash_tables = lambda do |sql|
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
    assert_empty(logs('error'))
  end

  # The name of a setting is escaped in the SQL that finds and removes the deleted rows, too.
  def test_name_in_the_sql_of_deletes_is_escaped
    statements = []
    hash_tables = lambda do |sql|
      statements << sql
      sql.include?('setting_query_pk <') ? [{'setting_query_pk' => 2}] : []
    end
    events, = run_polls(setting('name' => "bob's"), users(1, 3), hash_tables: hash_tables)
    name = Regexp.escape(Mysql2::Client.escape("bob's"))
    assert_equal [2], deletes(events)
    assert_match(/WHERE setting_name = '#{name}'\s+AND setting_query_pk > 1 AND setting_query_pk < 3\z/, statements.grep(/setting_query_pk </).first.to_s)
    assert_match(/\ADELETE FROM hash_tables WHERE setting_name = '#{name}' AND setting_query_pk IN\(2\)\z/, statements.grep(/\ADELETE/).first.to_s)
    assert_empty(logs('error'))
  end

  def test_run_polls_replicates_inserts_and_a_deleted_middle_row
    first, second = run_polls(setting, users(1, 2, 3), users(1, 3))
    assert_equal([1, 2, 3], first.map {|_, record| record['id'] })
    assert_equal(['replicator.users.insert.id'] * 3, first.map(&:first))
    assert_equal([2], deletes(second))
  end

  # A LEFT JOIN, for example, can give a row whose primary key is NULL. It is skipped, and the rows around it are
  # still compared with each other, so a row deleted next to it is detected.
  def test_row_with_null_primary_key_is_skipped_and_deletes_around_it_are_detected
    _, second = run_polls(setting, users(1, 2, 3), users(1) + [{'id' => nil, 'name' => 'x'}] + users(3))
    assert_equal([['replicator.users.delete.id', {'id' => 2}]], second)
  end

  # A row without its primary key is skipped before its nested queries, as MySQL rejects a nested query whose
  # placeholder is empty, and the error would leave the poll before the rows after it.
  def test_row_without_the_primary_key_runs_no_nested_query
    nested = 'SELECT item FROM items WHERE user_id = ${id}'
    table = [{'id' => nil, 'items' => nested}, {'id' => 1, 'items' => nested}]
    origin = lambda do |sql|
      raise Mysql2::Error, "You have an error in your SQL syntax near ''" if sql.end_with?('= ')
      [{'item' => "item of #{sql[/\d+\z/]}"}]
    end
    first, = run_polls(setting('query' => 'SELECT id, items FROM users ORDER BY id'), table, origin: origin)
    assert_equal([{'id' => 1, 'items' => [{'item' => 'item of 1'}]}], first.map(&:last))
    assert_equal(1, logs('error').grep(/skipped 1 rows without the primary key/).size)
  end

  # One line for each poll that has such rows, not for each row, as a LEFT JOIN can give many such rows on every poll.
  def test_rows_without_the_primary_key_are_logged_once_for_each_poll
    table = [{'id' => nil, 'name' => 'x'}] + users(1) + [{'id' => nil, 'name' => 'y'}]
    run_polls(setting, table, table, users(1))
    skipped = logs('error').grep(/skipped/)
    assert_equal(2, skipped.size)
    skipped.each {|line| assert_match(/mysql_replicator_multi: skipped 2 rows without the primary key\. :setting_name=>users :primary_key=>id$/, line) }
    assert_equal([1, 1, 1], logs('info').grep(/execution finished/).map {|line| line[/:rows_count=>(\d+)/, 1].to_i })
  end

  # The primary key can come from a JSON expression. Its JSON null becomes nil only when the column is parsed.
  def test_row_whose_primary_key_is_the_json_null_is_skipped
    first, = run_polls(setting('json_columns' => 'id'), users('1', 'null', '3'))
    assert_equal([1, 3], first.map {|_, record| record['id'] })
    assert_equal(1, logs('error').grep(/skipped 1 rows without the primary key/).size)
  end

  # With enable_retry 0, an error in the middle of the rows leaves the poll, and the rows skipped before it are
  # logged all the same.
  def test_rows_without_the_primary_key_are_logged_when_the_read_fails_after_them
    table = Enumerator.new do |rows|
      rows << {'id' => nil, 'name' => 'x'}
      raise Mysql2::Error, 'Lost connection to MySQL server during query'
    end
    run_polls(setting, table)
    assert_equal(1, logs('error').grep(/skipped 1 rows without the primary key/).size)
    assert_equal(1, logs('error').grep(/Lost connection/).size)
  end

  # With enable_retry 1, the last id of a poll that fails in the middle is not compared with the next poll.
  def test_poll_after_a_failed_poll_does_not_delete_the_rows_after_the_failure
    null = [{'id' => nil, 'name' => 'x'}]
    failing = Enumerator.new do |rows|
      (null + users(1)).each {|row| rows << row }
      raise Mysql2::Error, 'Lost connection to MySQL server during query'
    end
    _, _, third = run_polls(setting('enable_retry' => 1), null + users(1, 2, 3), failing, null + users(1, 2, 3))
    assert_equal([], third)
  end

  # A poll that fails before it finishes a row with an id keeps previous_id, so the deletes after the last row of the
  # poll before it are still found.
  def test_poll_that_fails_before_any_row_keeps_previous_id
    failing = Enumerator.new {|_| raise Mysql2::Error, 'Lost connection to MySQL server during query' }
    *, last = run_polls(setting('enable_retry' => 1), users(1, 2, 3), users(1, 2), failing, users(1, 2))
    assert_equal([3], deletes(last))
  end
end
