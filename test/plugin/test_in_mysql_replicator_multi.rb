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

  # previous_id was carried over from the last row of the previous poll, so the first row of a poll was compared with
  # it, and the rows before the first row were never looked at.
  def test_deleted_first_row_is_detected
    _, second, third = run_polls(setting, users(1, 2, 3), users(2, 3), users(2, 3))
    assert_equal([1], deletes(second))
    assert_equal([], third)
  end

  def test_deleted_first_row_is_detected_with_loose_delete
    _, second = run_polls(setting('enable_loose_delete' => 1), users(1, 2, 3), users(2, 3))
    assert_equal([1], deletes(second))
  end

  # The rows after the last row were looked at only at the first row of the next poll.
  def test_deleted_last_row_is_detected_in_the_same_poll
    _, second = run_polls(setting, users(1, 2, 3), users(1, 2))
    assert_equal([3], deletes(second))
  end

  # With enable_retry, a poll that fails after some rows must not make the next poll take the rows after them as
  # deleted.
  def test_poll_that_fails_in_the_middle_does_not_delete_the_rest
    failing = -> { Enumerator.new {|y| users(1, 2, 3).each {|row| y << row }; raise Mysql2::Error, 'Lost connection to MySQL server during query' } }
    _, second, third = run_polls(setting('enable_retry' => 1), users(1, 2, 3, 4, 5), failing, users(1, 2, 3, 4, 5))
    assert_equal([], second)
    assert_equal([], third)
  end

  # A JOIN can give the same primary key twice in a row. The first row of the pair was compared with the second as
  # "the same id", which took every other row of hash_tables as deleted.
  def test_duplicate_primary_keys_do_not_delete_the_other_rows
    _, second = run_polls(setting, users(1, 2, 3), users(1, 2, 2, 3))
    assert_equal([], second)
  end

  # Deletes were found from the gaps between consecutive rows, which needed the rows in ascending order of the
  # primary key. With rows in another order, rows that are still there were sent as deleted, and inserted again later
  # in the same poll. Deletes are now the ids of hash_tables that the poll did not return.
  def test_rows_out_of_order_are_not_deleted_and_a_deleted_row_is
    unordered = setting('query' => 'SELECT id, name FROM users')
    _, second, third, fourth = run_polls(unordered, users(1, 2, 3, 4, 5), users(1, 5, 3, 4, 2), users(4, 1, 5, 3), users(4, 1, 5, 3))
    assert_equal([], second)
    assert_equal([['replicator.users.delete.id', {'id' => 2}]], third)
    assert_equal([], fourth)
    assert_empty(logs('warn'))
  end

  # With enable_retry, a poll that fails after some rows sends no deletes, even when its rows came in ascending order:
  # the query needs no ORDER BY, so a row that it did not return yet (2 here) cannot be told from a deleted one. The
  # next poll that reads every row sends the deletes.
  def test_poll_that_fails_in_the_middle_sends_no_deletes
    hash_tables = FakeHashTables.new
    failing = -> { Enumerator.new {|y| users(1, 3).each {|row| y << row }; raise Mysql2::Error, 'Lost connection to MySQL server during query' } }
    _, second, third = run_polls(setting('enable_retry' => 1), users(1, 2, 3, 4, 5), failing, users(1, 3, 2, 5), hash_tables: hash_tables)
    assert_equal([], deletes(second))
    assert_equal([4], deletes(third))
    assert_equal([1, 2, 3, 5], hash_tables.rows.keys.map(&:last).sort)
  end

  # One query on hash_tables for each poll finds the deletes, however sparse the ids are. The gaps between
  # consecutive ids each sent a query before.
  def test_deletes_are_found_with_one_query_for_each_poll
    hash_tables = FakeHashTables.new
    queries = []
    hash_tables.define_singleton_method(:call) do |sql|
      queries << sql if sql.include?('SELECT SQL_NO_CACHE setting_query_pk')
      super(sql)
    end
    _, second = run_polls(setting, users(1, 10, 20, 30, 40), users(1, 10, 30, 40), hash_tables: hash_tables)
    assert_equal([20], deletes(second))
    assert_equal(2, queries.size)
  end

  # enable_loose_delete sent the ids in each gap between consecutive rows as deleted, without looking at hash_tables,
  # including ids that never existed, on every poll. One query on hash_tables now finds the deletes, so it has no
  # effect.
  def test_loose_delete_sends_no_ids_that_are_not_in_hash_tables
    _, second = run_polls(setting('enable_loose_delete' => 1), users(1, 5), users(1, 5))
    assert_equal([], second)
  end

  # The ids of a poll are kept as ranges of consecutive ids, in any order, with duplicates.
  def test_seen_ids
    seen = Fluent::Plugin::MysqlReplicatorMultiInput::SeenIds.new
    [5, 6, 7, 7, 10, 2, 3, 4, 20, 1, 6, 15].each {|id| seen << id }
    seen.finish
    assert_equal([1, 2, 3, 4, 5, 6, 7, 10, 15, 20], (0..21).select {|id| seen.include?(id) })
    ascending = Fluent::Plugin::MysqlReplicatorMultiInput::SeenIds.new
    (1..1000).each {|id| ascending << id }
    ascending << 2000
    assert_equal([[1, 2000], [1000, 2000], []], %i[@starts @ends @others].map {|name| ascending.instance_variable_get(name) })
  end

  # A failure of the manager database while the deletes are found or written must not stop the poller.
  def test_failure_to_write_the_deletes_does_not_stop_polling
    hash_tables = FakeHashTables.new
    failing = false
    hash_tables.define_singleton_method(:call) do |sql|
      raise Mysql2::Error, 'Lost connection to MySQL server during query' if failing && sql.start_with?('DELETE')
      super(sql)
    end
    second = -> { failing = true; users(1, 3) }
    third = -> { failing = false; users(1, 3) }
    polls = run_polls(setting, users(1, 2, 3), second, third, hash_tables: hash_tables)
    assert_equal([[2], [2]], polls[1..2].map {|events| deletes(events) })
    assert_false(hash_tables.rows.has_key?(['users', 2]))
    assert_equal(1, logs('error').grep(/failed to detect or remove the deleted rows/).size)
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

  # A poll that fails after its last row does not look for the rows after it. The next poll that finishes still finds
  # them.
  def test_deletes_after_the_last_row_are_found_after_a_failed_poll
    failing = Enumerator.new do |rows|
      users(1, 2).each {|row| rows << row }
      raise Mysql2::Error, 'Lost connection to MySQL server during query'
    end
    _, second, third = run_polls(setting('enable_retry' => 1), users(1, 2, 3), failing, users(1, 2))
    assert_equal([], deletes(second))
    assert_equal([3], deletes(third))
  end

  # Without enable_delete, the ids of a poll are not kept, as nothing reads them.
  def test_ids_are_not_kept_without_enable_delete
    seen_class = Fluent::Plugin::MysqlReplicatorMultiInput::SeenIds
    created = []
    original_new = seen_class.method(:new)
    seen_class.define_singleton_method(:new) {|*args| original_new.call(*args).tap {|seen| created << seen } }
    begin
      first, = run_polls(setting('enable_delete' => 0), users(3, 2, 1))
    ensure
      seen_class.singleton_class.send(:remove_method, :new)
    end
    assert_equal([3, 2, 1], first.map {|_, record| record['id'] })
    assert_equal([], logs('error'))
    assert_not_empty(created)
    assert_true(created.all?(&:empty?))
  end
end
