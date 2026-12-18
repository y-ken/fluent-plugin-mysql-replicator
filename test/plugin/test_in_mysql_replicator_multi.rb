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

  # The message of a MySQL error can hold values of the rows.
  def prepared_error
    Mysql2::Error.new("Duplicate entry 'secret-value' for key 'PRIMARY'", nil, 1062, '23000')
  end

  # Runs poll(config) for one poll per failure of prepared_query: nil (it does not fail), :statement (its statement
  # fails) or :after_rows (a CALL fails after the rows it returned). Returns the events of each poll, the connections it
  # opened as [client, reconnect], and the seconds it slept.
  def run_prepared_polls(*failures)
    instance = create_driver.instance
    config = {
      'name' => 'users', 'query' => 'SELECT id, name FROM users', 'prepared_query' => 'CALL p_prepare()',
      'primary_key' => 'id', 'interval' => 60, 'retry_interval' => 30, 'json_columns' => nil,
      'enable_delete' => 1, 'enable_loose_insert' => 1, 'enable_loose_delete' => 0, 'enable_retry' => 0,
    }
    instance.instance_variable_set(:@mutex, Mutex.new)
    instance.instance_variable_set(:@running, true)
    polls = [[]]
    connections = []
    slept = []
    test = self
    instance.define_singleton_method(:emit_record) {|tag, record| polls.last << [tag, record] }
    instance.define_singleton_method(:update_hashtable) {|_opts| }
    instance.define_singleton_method(:get_origin_connection) do |_config, reconnect = true|
      failure = failures[polls.size - 1]
      client = FakeMysqlClient.new do |sql|
        raise test.prepared_error if sql.start_with?('CALL') && failure == :statement
        sql.start_with?('CALL') ? [{'ok' => 1}] : [{'id' => 1, 'name' => 'a'}, {'id' => 2, 'name' => 'b'}]
      end
      client.define_singleton_method(:next_result) do
        raise test.prepared_error if failure == :after_rows && queries.last.start_with?('CALL')
        super()
      end
      connections << [client, reconnect]
      client
    end
    instance.define_singleton_method(:sleep) do |seconds|
      slept << seconds
      polls.size >= failures.size ? @running = false : polls << []
    end
    @polled_instance = instance
    Timeout.timeout(10) { instance.poll(config) }
    [polls, connections, slept]
  end

  # A failed prepared_query skips the poll, whether enable_retry is set or not: nothing is sent, one line is logged with
  # the error number and the SQLSTATE but not the message, and the next poll runs it again on a new connection after
  # the interval, without waiting for retry_interval too.
  def test_failed_prepared_query_skips_the_poll_and_is_run_again
    polls, connections, slept = run_prepared_polls(:statement, :after_rows, nil)
    assert_equal([[], [], [1, 2]], polls.map {|events| events.map {|_, record| record['id'] } })
    assert_equal([60, 60, 60], slept)
    logs = @polled_instance.log.out.logs.grep(/\[(warn|error)\]/)
    assert_equal(2, logs.size, logs.inspect)
    logs.each do |line|
      assert_match(/\[error\]: mysql_replicator_multi: prepared_query failed; skipped this poll\. :setting_name=>users :errno=>1062 :sql_state=>23000$/, line)
    end
    # The connection of prepared_query is not connected again by the client, which would lose the session.
    assert_equal([false, false, false, true], connections.map {|_, reconnect| reconnect })
    assert_true(connections.all? {|client, _| client.closed? })
  end

  # The connection of prepared_query lost in the middle of a poll, which does not connect again: the rest of the poll is
  # skipped with one line, whether enable_retry is set or not. The next poll does not compare its first row with the
  # last row seen, which would make the rows after it look deleted, nor again with the poll before, which the first row
  # of the skipped poll did.
  def test_lost_connection_of_prepared_query_skips_the_rest_of_the_poll
    instance = create_driver.instance
    config = {
      'name' => 'users', 'query' => 'SELECT id, items FROM users', 'prepared_query' => 'SET @a = 1',
      'primary_key' => 'id', 'interval' => 60, 'retry_interval' => 30, 'json_columns' => nil,
      'enable_delete' => 1, 'enable_loose_insert' => 1, 'enable_loose_delete' => 0, 'enable_retry' => 0,
    }
    instance.instance_variable_set(:@mutex, Mutex.new)
    instance.instance_variable_set(:@running, true)
    polls = [[]]
    compared = []
    clients = []
    instance.define_singleton_method(:emit_record) {|tag, record| polls.last << record['id'] }
    instance.define_singleton_method(:update_hashtable) {|_opts| }
    instance.define_singleton_method(:detect_delete) {|_config, current_id, previous_id| compared << [current_id, previous_id] }
    instance.define_singleton_method(:get_origin_connection) do |_config, _reconnect = true|
      poll = polls.size
      client = FakeMysqlClient.new do |sql|
        case sql
        when /FROM users/ then (1..3).map {|id| {'id' => id, 'items' => 'SELECT name FROM item WHERE id = ${id}'} }
        when /WHERE id = 2/
          if poll == 2
            clients.find {|c| c.queries.last == sql }.close
            raise Mysql2::Error.new('Lost connection to server during query', nil, 2013, 'HY000')
          end
          [{'name' => 'n'}]
        when /FROM item/ then [{'name' => 'n'}]
        end
      end
      clients << client
      client
    end
    instance.define_singleton_method(:sleep) do |seconds|
      polls.size >= 3 ? @running = false : polls << []
    end
    @polled_instance = instance
    Timeout.timeout(10) { instance.poll(config) }
    assert_equal([[1, 2, 3], [1], [1, 2, 3]], polls)
    assert_equal([[1, nil], [2, 1], [3, 2], [1, 3], [1, nil], [2, 1], [3, 2]], compared)
    logs = @polled_instance.log.out.logs.grep(/\[(warn|error)\]/)
    assert_equal(1, logs.size, logs.inspect)
    assert_match(/\[error\]: mysql_replicator_multi: lost the connection of prepared_query; skipped the rest of this poll\. :setting_name=>users :errno=>2013 :sql_state=>HY000$/, logs.first)
  end

  # Runs poll(config) with prepared_query for the given number of polls. The server closes the connection of
  # prepared_query while it is idle, after the query for which close_after.call(poll, sql) is true. In a poll for which
  # fail_reopened.call(poll) is true, opening it again fails as given by failure: :prepared_query (prepared_query fails
  # on the new connection) or :connect (the new connection cannot be opened). Returns the ids sent by each poll, the
  # [current_id, previous_id] compared, the connections of prepared_query as [client, poll], and the seconds slept.
  def run_polls_closing_idle_session(polls_count, close_after:, fail_reopened: ->(_poll) { false },
                                     failure: :prepared_query, enable_retry: 1)
    instance = create_driver.instance
    config = {
      'name' => 'users', 'query' => 'SELECT id, items FROM users', 'prepared_query' => 'SET @a = 1',
      'primary_key' => 'id', 'interval' => 60, 'retry_interval' => 30, 'json_columns' => nil,
      'enable_delete' => 1, 'enable_loose_insert' => 1, 'enable_loose_delete' => 0, 'enable_retry' => enable_retry,
    }
    instance.instance_variable_set(:@mutex, Mutex.new)
    instance.instance_variable_set(:@running, true)
    polls = [[]]
    compared = []
    sessions = []
    slept = []
    test = self
    instance.define_singleton_method(:emit_record) {|tag, record| polls.last << record['id'] }
    instance.define_singleton_method(:update_hashtable) {|_opts| }
    instance.define_singleton_method(:detect_delete) {|_config, current_id, previous_id| compared << [current_id, previous_id] }
    instance.define_singleton_method(:get_origin_connection) do |config, reconnect = true|
      poll = polls.size
      reopened = !reconnect && sessions.any? {|_, p| p == poll }
      if reopened && fail_reopened.call(poll) && failure == :connect
        # The method of the plugin, on a client that cannot connect.
        Mysql2::Client.define_singleton_method(:new) {|_opts| raise Mysql2::Error.new("Can't connect to MySQL server", nil, 2003, 'HY000') }
        begin
          return super(config, reconnect)
        ensure
          Mysql2::Client.singleton_class.send(:remove_method, :new)
        end
      end
      client = FakeMysqlClient.new do |sql|
        raise test.prepared_error if sql == 'SET @a = 1' && reopened && fail_reopened.call(poll)
        rows = case sql
               when /FROM users/ then (1..3).map {|id| {'id' => id, 'items' => 'SELECT name FROM item WHERE id = ${id}'} }
               when /FROM item/ then [{'name' => 'n'}]
               end
        sessions.reverse.find {|_, p| p == poll }.first.close if close_after.call(poll, sql)
        rows
      end
      sessions << [client, poll] unless reconnect
      client
    end
    instance.define_singleton_method(:sleep) do |seconds|
      slept << seconds
      polls.size >= polls_count ? @running = false : polls << []
    end
    @polled_instance = instance
    Timeout.timeout(10) { instance.poll(config) }
    [polls, compared, sessions, slept]
  end

  # The server closes the connection of prepared_query while it is idle, such as when query takes longer than
  # wait_timeout to return its first row. It is opened again before the nested queries, with prepared_query run on it,
  # so all the rows are sent in every poll.
  def test_connection_of_prepared_query_closed_while_idle_is_opened_again
    polls, _, sessions, slept = run_polls_closing_idle_session(2, close_after: ->(_poll, sql) { sql =~ /FROM users/ })
    assert_equal([[1, 2, 3], [1, 2, 3]], polls)
    assert_equal([60, 60], slept)
    assert_equal([], @polled_instance.log.out.logs.grep(/\[(warn|error)\]/))
    nested = (1..3).map {|id| "SELECT name FROM item WHERE id = #{id}" }
    assert_equal([['SET @a = 1'], ['SET @a = 1', *nested]] * 2, sessions.map {|client, _| client.queries })
    assert_true(sessions.all? {|client, _| client.closed? })
  end

  # A connection of prepared_query that cannot be opened again, or on which prepared_query fails, is handled as a lost
  # connection of prepared_query, whether enable_retry is set or not: the rest of the poll is skipped with one line
  # without the message of MySQL, and the next poll does not compare its first row with the last row seen.
  data('prepared_query fails' => [:prepared_query, 1, '1062 :sql_state=>23000', 3],
       'connection fails without retry' => [:connect, 0, '2003 :sql_state=>HY000', 2],
       'connection fails with retry' => [:connect, 1, '2003 :sql_state=>HY000', 2])
  def test_failure_to_open_the_connection_of_prepared_query_again_skips_the_rest_of_the_poll(data)
    failure, enable_retry, error, sessions_count = data
    polls, compared, sessions, slept = run_polls_closing_idle_session(
      2, close_after: ->(poll, sql) { poll == 1 && sql =~ /WHERE id = 1/ }, fail_reopened: ->(poll) { poll == 1 },
      failure: failure, enable_retry: enable_retry)
    assert_equal([[1], [1, 2, 3]], polls)
    assert_equal([[1, nil], [1, nil], [2, 1], [3, 2]], compared)
    assert_equal([60, 60], slept)
    logs = @polled_instance.log.out.logs.grep(/\[(warn|error)\]/)
    assert_equal(1, logs.size, logs.inspect)
    assert_match(/\[error\]: mysql_replicator_multi: lost the connection of prepared_query; skipped the rest of this poll\. :setting_name=>users :errno=>#{error}$/, logs.first)
    assert_equal(sessions_count, sessions.size)
    assert_true(sessions.all? {|client, _| client.closed? })
  end

  # The result of a query on a client that streams its results, which fails in the middle of its rows. The rest of the
  # rows are left unread, so the client is busy, until a second each reads them out, which calls the block. As the rest
  # of the rows hold the same error, they can be read out only with cast: false.
  class FailingResult
    include Enumerable

    def initialize(rows, error, &on_read_out)
      @rows = rows
      @error = error
      @on_read_out = on_read_out
      @failed = false
    end

    def each(options = {}, &block)
      if @failed
        raise @error unless options[:cast] == false
        return @on_read_out.call
      end
      @failed = true
      @rows.each(&block)
      raise @error
    end
  end

  # A nested query that fails in the middle of its rows on a live connection is not taken as a lost session, as the
  # rows left unread would make ping false: the error is handled as without prepared_query, and enable_retry is followed.
  data(no_retry: 0, retry: 1)
  def test_nested_query_failing_on_a_live_connection_follows_enable_retry(enable_retry)
    instance = create_driver.instance
    config = {
      'name' => 'users', 'query' => 'SELECT id, items FROM users', 'prepared_query' => 'SET @a = 1',
      'primary_key' => 'id', 'interval' => 60, 'retry_interval' => 30, 'json_columns' => nil,
      'enable_delete' => 1, 'enable_loose_insert' => 1, 'enable_loose_delete' => 0, 'enable_retry' => enable_retry,
    }
    instance.instance_variable_set(:@mutex, Mutex.new)
    instance.instance_variable_set(:@running, true)
    emitted = []
    slept = []
    clients = []
    instance.define_singleton_method(:emit_record) {|tag, record| emitted << record['id'] }
    instance.define_singleton_method(:update_hashtable) {|_opts| }
    instance.define_singleton_method(:get_origin_connection) do |_config, _reconnect = true|
      busy = false
      client = FakeMysqlClient.new do |sql|
        case sql
        when /FROM users/ then [{'id' => 1, 'items' => 'SELECT d FROM item WHERE id = ${id}'}]
        when /FROM item/
          busy = true
          FailingResult.new([{'d' => '2001-01-01'}], Mysql2::Error.new("Invalid date in field 'd': 2001-00-01")) { busy = false }
        end
      end
      client.define_singleton_method(:ping) { super() && !busy }
      clients << client
      client
    end
    instance.define_singleton_method(:sleep) do |seconds|
      slept << seconds
      @running = false if seconds == 60
    end
    Timeout.timeout(10) { instance.poll(config) }
    assert_equal([], emitted)
    logs = instance.log.out.logs.grep(/\[(warn|error)\]/)
    assert_false(logs.any? {|line| line.include?('lost the connection') }, logs.inspect)
    if enable_retry == 1
      assert_match(/\[error\]: mysql_replicator_multi: failed due to an error caused by the database\. :setting_name=>users$/, logs.first)
      assert_equal([30, 60], slept)
    else
      assert_match(/\[error\]: mysql_replicator_multi: failed to execute query\./, logs.first)
      assert_equal([], slept)
    end
    assert_match(/\[error\]: error: Invalid date in field 'd': 2001-00-01$/, logs[1])
    assert_true(clients.all?(&:closed?))
  end

  # The connection of prepared_query lost while the rows of a nested query are read: reading out the rest of the rows
  # fails too, and ping stays false, so it is taken as a lost session, and the rest of the poll is skipped with one line.
  def test_connection_lost_while_the_rows_of_a_nested_query_are_read_skips_the_rest_of_the_poll
    instance = create_driver.instance
    config = {
      'name' => 'users', 'query' => 'SELECT id, items FROM users', 'prepared_query' => 'SET @a = 1',
      'primary_key' => 'id', 'interval' => 60, 'retry_interval' => 30, 'json_columns' => nil,
      'enable_delete' => 1, 'enable_loose_insert' => 1, 'enable_loose_delete' => 0, 'enable_retry' => 0,
    }
    instance.instance_variable_set(:@mutex, Mutex.new)
    instance.instance_variable_set(:@running, true)
    emitted = []
    slept = []
    clients = []
    lost = Mysql2::Error.new('Lost connection to server during query', nil, 2013, 'HY000')
    instance.define_singleton_method(:emit_record) {|tag, record| emitted << record['id'] }
    instance.define_singleton_method(:update_hashtable) {|_opts| }
    instance.define_singleton_method(:get_origin_connection) do |_config, _reconnect = true|
      client = FakeMysqlClient.new do |sql|
        case sql
        when /FROM users/ then [1, 2].map {|id| {'id' => id, 'items' => 'SELECT name FROM item WHERE id = ${id}'} }
        when /FROM item/ then FailingResult.new([{'name' => 'n'}], lost) { clients.first.close; raise lost }
        end
      end
      clients << client
      client
    end
    instance.define_singleton_method(:sleep) do |seconds|
      slept << seconds
      @running = false
    end
    Timeout.timeout(10) { instance.poll(config) }
    assert_equal([], emitted)
    assert_equal([60], slept)
    logs = instance.log.out.logs.grep(/\[(warn|error)\]/)
    assert_equal(1, logs.size, logs.inspect)
    assert_match(/\[error\]: mysql_replicator_multi: lost the connection of prepared_query; skipped the rest of this poll\. :setting_name=>users :errno=>2013 :sql_state=>HY000$/, logs.first)
    assert_true(clients.all?(&:closed?))
  end

  # The values of the rows of prepared_query are not cast: one that cannot be, such as an invalid DATE, made
  # prepared_query fail on every poll.
  def test_prepared_query_does_not_convert_its_rows
    instance = create_driver.instance
    client = FakeMysqlClient.new {|_sql| [{'d' => '2020-02-30'}] }
    # A client casts the values of a DATE column as its rows are read, unless the query has cast: false.
    client.define_singleton_method(:query) do |sql, options = {}|
      result = super(sql, options)
      options[:cast] == false ? result : result.lazy.map {|row| row.transform_values {|v| Date.parse(v) } }
    end
    instance.run_prepared_query(client, 'SELECT d FROM cfg')
    assert_true(client.ping)
  end

  # The connection of prepared_query is opened with reconnect off.
  def test_get_origin_connection_passes_reconnect
    instance = create_driver.instance
    options = []
    Mysql2::Client.define_singleton_method(:new) {|opts| options << opts; :client }
    begin
      instance.get_origin_connection({'host' => 'h'}, false)
      instance.get_origin_connection({'host' => 'h'})
    ensure
      Mysql2::Client.singleton_class.send(:remove_method, :new)
    end
    assert_equal([false, true], options.map {|opts| opts[:reconnect] })
  end

  def nested_queries_for(template)
    queries = []
    row = {'id' => 1, 'name' => "O'Brien", 'cond' => "owner = 'alice'", 'items' => template}
    run_polls(setting, [row], origin: ->(sql) { queries << sql; [] })
    queries.grep(/FROM item/)
  end

  # A value with a quote broke a nested query, which ended the poller (or failed every poll with enable_retry).
  def test_value_in_a_quoted_placeholder_is_escaped
    assert_equal(["SELECT * FROM item WHERE owner = 'O\\'Brien'"], nested_queries_for("SELECT * FROM item WHERE owner = '${name}'"))
  end

  # A placeholder outside quotes is put in as it is, so that a column can hold a part of the SQL, as on master.
  def test_value_in_an_unquoted_placeholder_is_put_in_as_it_is
    assert_equal(["SELECT * FROM item WHERE owner = 'alice' AND parent_id = 1"], nested_queries_for('SELECT * FROM item WHERE ${cond} AND parent_id = ${id}'))
  end

  # A nested query with an error in its SQL ended the poller, or failed every poll at the same row with enable_retry.
  # The row is held back for the poll: it is neither sent nor taken as deleted, and the other rows go on.
  def test_nested_query_with_an_error_in_its_sql_holds_back_the_row
    template = 'SELECT title FROM item WHERE ${cond}'
    rows = ->(bad) { (1..3).map {|id| {'id' => id, 'cond' => id == bad ? "owner = 'O'Brien'" : "owner = 'u#{id}'", 'items' => template} } }
    origin = lambda do |sql|
      raise Mysql2::Error.new("You have an error in your SQL syntax; near 'Brien''", nil, 1064, '42000') if sql.include?("'O'Brien'")
      [{'title' => 't'}]
    end
    first, second = run_polls(setting, rows.call(nil), rows.call(2), origin: origin)
    assert_equal(['insert'] * 3, first.map {|tag, _| tag.split('.')[2] })
    assert_equal([], second)
    held_back = logs('error').grep(/held back/)
    assert_equal(1, held_back.size)
    assert_match(/mysql_replicator_multi: held back 1 rows in this poll, as the nested query of column 'items' failed with MySQL error 1064 \(SQLSTATE 42000\)\. :setting_name=>users$/, held_back.first)
    assert_empty(@polled_instance.log.out.logs.grep(/Brien/))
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
