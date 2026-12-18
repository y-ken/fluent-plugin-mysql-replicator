require 'helper'
require 'fluent/test/driver/input'
require 'fake_mysql_client'
require 'timeout'

class MysqlReplicatorInputTest < Test::Unit::TestCase
  def setup
    Fluent::Test.setup
  end

  CONFIG = %[
    host            localhost
    port            3306
    interval        30
    tag             input.mysql
    query           SELECT id, text from search_text
    record_hostname yes
  ]

  def create_driver(conf=CONFIG)
    Fluent::Test::Driver::Input.new(Fluent::Plugin::MysqlReplicatorInput).configure(conf)
  end

  def test_configure
    assert_raise(Fluent::ConfigError) {
      d = create_driver('')
    }
    d = create_driver %[
      host            localhost
      port            3306
      interval        30
      tag             input.mysql
      query           SELECT id, text from search_text
      enable_delete   no
      json_columns    geometry,attrs
    ]
    assert_equal 'localhost', d.instance.host
    assert_equal 3306, d.instance.port
    assert_equal 30, d.instance.interval
    assert_equal 'input.mysql', d.instance.tag
    assert_equal false, d.instance.enable_delete
    assert_equal ['geometry', 'attrs'], d.instance.json_columns
  end

  def test_json_columns_defaults_to_empty
    d = create_driver
    assert_equal [], d.instance.json_columns
  end

  def test_parse_json_columns
    d = create_driver
    row = {
      'id'       => 1,
      'geometry' => '{"type":"Polygon","coordinates":[[136.8,35.1]]}',
      'tags'     => '[1,2,3]',
      'broken'   => 'not json {',
      'plain'    => 'hello',
      'number'   => 5,
    }
    d.instance.parse_json_columns!(row, ['geometry', 'tags', 'broken', 'number', 'missing'])

    assert_equal({'type' => 'Polygon', 'coordinates' => [[136.8, 35.1]]}, row['geometry'])
    assert_equal([1, 2, 3], row['tags'])
    assert_equal('not json {', row['broken'])  # malformed JSON stays as the original string
    assert_equal(5, row['number'])             # non-string values are untouched
    assert_equal('hello', row['plain'])        # columns not listed are untouched
  end

  def test_parse_json_columns_noop_when_empty
    d = create_driver
    row = {'geometry' => '{"a":1}'}
    d.instance.parse_json_columns!(row, [])
    assert_equal('{"a":1}', row['geometry'])
  end

  # --- #42: delete detection must not build an integer Range from primary keys ---

  def deleted_ids(previous_ids, current_ids)
    conf = %[
      tag   input.mysql
      query SELECT id, text from search_test
    ]
    create_driver(conf).instance.detect_deleted_ids(previous_ids, current_ids)
  end

  def test_detect_deleted_ids_first_poll_reports_no_deletes
    assert_equal [], deleted_ids([], [1, 2, 3])
  end

  def test_detect_deleted_ids_first_poll_with_string_keys_does_not_raise
    # Regression for #42: the old `[*1...'c']` raised "bad value for range".
    assert_nothing_raised do
      assert_equal [], deleted_ids([], %w[a b c])
    end
  end

  def test_detect_deleted_ids_first_poll_with_sparse_ids_has_no_phantom_deletes
    # The old code returned `[*1...99] - [1, 50, 99]`, emitting deletes for ids
    # that never existed. The first poll must only establish a baseline.
    assert_equal [], deleted_ids([], [1, 50, 99])
  end

  def test_detect_deleted_ids_diffs_against_previous_snapshot
    assert_equal [2], deleted_ids([1, 2, 3], [1, 3])
  end

  def test_detect_deleted_ids_empty_current_does_not_mass_delete
    assert_equal [], deleted_ids([1, 2, 3], [])
  end

  # --- #4: a nested sub-query fires only for a SELECT template with ${...} ---

  def nested?(value)
    conf = %[
      tag   input.mysql
      query SELECT id, text from search_test
    ]
    create_driver(conf).instance.nested_query_value?(value)
  end

  def test_nested_query_value_true_for_select_with_placeholder
    assert_true nested?("SELECT * FROM child WHERE parent_id = ${id}")
  end

  def test_nested_query_value_false_for_plain_text_starting_with_select
    # Regression for #4: a data value beginning with "SELECT" must not run as SQL.
    assert_false nested?("SELECT YOUR PLAN")
  end

  def test_nested_query_value_false_for_word_select
    assert_false nested?("Selecting the best option")
  end

  def test_nested_query_value_false_for_select_without_placeholder
    assert_false nested?("select count(*) from search_test")
  end

  def test_nested_query_value_false_for_non_string_values
    assert_false nested?(12345)
    assert_false nested?(nil)
  end

  # --- #7: composite primary key support ---

  def composite_driver
    create_driver(%[
      tag         input.mysql
      query       SELECT tenant_id, id, text from t
      primary_key tenant_id,id
    ])
  end

  def test_primary_key_defaults_to_id_array
    assert_equal ['id'], create_driver.instance.primary_key
  end

  def test_primary_key_parses_composite_list
    assert_equal ['tenant_id', 'id'], composite_driver.instance.primary_key
  end

  def test_extract_id_single_key_is_one_element_array
    assert_equal [7], create_driver.instance.extract_id({'id' => 7, 'text' => 'x'})
  end

  def test_extract_id_returns_composite_values
    assert_equal [10, 7], composite_driver.instance.extract_id({'tenant_id' => 10, 'id' => 7, 'text' => 'x'})
  end

  # --- polling, with fake MySQL connections ---

  # Returns the plugin instance, the events it emits as [tag, record], and the fake connections it opens. Each
  # connection answers a query with the block, which receives the SQL.
  def polling_instance(conf, &responder)
    instance = create_driver(conf).instance
    events = []
    clients = []
    instance.define_singleton_method(:get_connection) {|_session = false| FakeMysqlClient.new(&responder).tap {|c| clients << c } }
    instance.define_singleton_method(:emit_record) {|tag, record| events << [tag, record] }
    instance.instance_variable_set(:@table_hash, {})
    instance.instance_variable_set(:@ids, [])
    [instance, events, clients]
  end

  # query() retries a failed SQL forever, so a poll that goes wrong would hang the test.
  def poll_once(instance)
    Timeout.timeout(10) { instance.poll_once }
  end

  SIMPLE_CONFIG = %[
    tag   input.mysql.${event}.${primary_key}
    query SELECT id, name FROM t
  ]

  # Runs one poll per table state, and returns the events of each poll.
  def poll_tables(conf, *tables)
    table = nil
    instance, events, _ = polling_instance(conf) {|_sql| table }
    @polled_instance = instance
    tables.map do |rows|
      table = rows
      events.clear
      poll_once(instance)
      events.dup
    end
  end

  NESTED_CONFIG = %[
    tag   input.mysql.${event}.${primary_key}
    query SELECT id, "SELECT name FROM item WHERE parent_id = ${id}" AS items FROM parent
  ]

  def test_nested_query_gets_the_value_of_its_placeholder
    instance, events, clients = polling_instance(NESTED_CONFIG) do |sql|
      case sql
      when /FROM parent/ then [{'id' => 7, 'items' => 'SELECT name FROM item WHERE parent_id = ${id}'}]
      when /FROM item WHERE parent_id = 7\z/ then [{'name' => 'a'}, {'name' => 'b'}]
      else raise Mysql2::Error, "unexpected query: #{sql}"
      end
    end
    poll_once(instance)
    assert_equal([['input.mysql.insert.id', {'id' => 7, 'items' => [{'name' => 'a'}, {'name' => 'b'}]}]], events)
    assert_equal(['SELECT name FROM item WHERE parent_id = 7'], clients.flat_map(&:queries).grep(/\ASELECT name/))
  end

  # prepared_query sets up the session that the nested queries run in, such as a temporary table.
  def test_nested_queries_run_in_the_session_of_prepared_query_on_every_poll
    conf = %[
      tag            input.mysql.${event}.${primary_key}
      prepared_query CREATE TEMPORARY TABLE tmp_item AS SELECT * FROM item
      query          SELECT id, "SELECT name FROM tmp_item WHERE parent_id = ${id}" AS items FROM parent
    ]
    instance, events, clients = polling_instance(conf) do |sql|
      case sql
      when /FROM parent/ then [{'id' => 1, 'items' => 'SELECT name FROM tmp_item WHERE parent_id = ${id}'},
                               {'id' => 2, 'items' => 'SELECT name FROM tmp_item WHERE parent_id = ${id}'}]
      when /\ASELECT name/ then [{'name' => 'n'}]
      end
    end
    2.times { poll_once(instance) }
    # A new session for each poll, as a session cannot create the same temporary table again.
    sessions = clients.select {|c| c.queries.any? {|q| q.start_with?('CREATE') } }
    assert_equal(2, sessions.size, clients.map(&:queries).inspect)
    sessions.each do |session|
      assert_equal(['CREATE', 'SELECT', 'SELECT'], session.queries.map {|q| q[/\A\w+/] })
      assert_true(session.closed?)
    end
    assert_equal(2, events.size)
  end

  # A SELECT in prepared_query, such as one that sets a user variable, leaves its rows to be read on a connection that
  # streams its results. They were not read, so the connection was out of sync, and each nested query ran on a new
  # connection without the session (and the old one was not closed).
  def test_prepared_query_with_a_select_keeps_its_session
    conf = %[
      tag            input.mysql.${event}.${primary_key}
      prepared_query SELECT @flag := 1
      query          SELECT id, "SELECT name, @flag AS flag FROM item WHERE parent_id = ${id}" AS items FROM parent
    ]
    instance, events, clients = polling_instance(conf) do |sql|
      case sql
      when /FROM parent/ then [{'id' => 1, 'items' => 'SELECT name, @flag AS flag FROM item WHERE parent_id = ${id}'}]
      when /\ASELECT @flag/ then [{'@flag := 1' => 1}]
      when /\ASELECT name/ then [{'name' => 'n', 'flag' => 1}]
      end
    end
    poll_once(instance)
    session = clients.find {|c| c.queries.first.start_with?('SELECT @flag') }
    assert_equal(['SELECT @flag := 1', 'SELECT name, @flag AS flag FROM item WHERE parent_id = 1'], session.queries)
    assert_equal(2, clients.size)
    assert_equal(1, events.size)
  end

  # A CALL of a procedure that returns rows gives more than one result, all of which must be read before the next
  # query on the connection.
  def test_prepared_query_with_a_call_that_returns_rows_keeps_its_session
    conf = %[
      tag            input.mysql.${event}.${primary_key}
      prepared_query CALL p_sel()
      query          SELECT id, "SELECT name FROM item WHERE parent_id = ${id}" AS items FROM parent
    ]
    instance, events, clients = polling_instance(conf) do |sql|
      case sql
      when /FROM parent/ then [{'id' => 1, 'items' => 'SELECT name FROM item WHERE parent_id = ${id}'}]
      when /\ASELECT name/ then [{'name' => 'n'}]
      end
    end
    open_client = instance.method(:get_connection)
    instance.define_singleton_method(:get_connection) do |*args|
      open_client.call(*args).tap do |c|
        # The rows of the procedure, then its status, after the result of CALL itself.
        c.define_singleton_method(:query) do |sql, *options|
          raise Mysql2::Error, "Commands out of sync; you can't run this command now" unless more_results.empty?
          super(sql, *options).tap { more_results.push([{'ok' => 1}], []) if sql.start_with?('CALL') }
        end
        c.define_singleton_method(:ping) { super() && more_results.empty? }
      end
    end
    poll_once(instance)
    session = clients.find {|c| c.queries.first.start_with?('CALL') }
    assert_equal(['CALL p_sel()', 'SELECT name FROM item WHERE parent_id = 1'], session.queries)
    assert_equal(2, clients.size)
    assert_equal(1, events.size)
  end

  # The values of the rows of prepared_query are not cast: one that cannot be, such as an invalid DATE, made
  # prepared_query fail on every poll.
  def test_prepared_query_does_not_convert_its_rows
    conf = %[
      tag            input.mysql.${event}.${primary_key}
      prepared_query SELECT d FROM cfg
      query          SELECT id, name FROM t
    ]
    instance, events, _ = polling_instance(conf) do |sql|
      sql.start_with?('SELECT d') ? [{'d' => '2020-02-30'}] : [{'id' => 1, 'name' => 'a'}]
    end
    open_client = instance.method(:get_connection)
    instance.define_singleton_method(:get_connection) do |*args|
      open_client.call(*args).tap do |c|
        # A client casts the values of a DATE column as its rows are read, unless the query has cast: false.
        c.define_singleton_method(:query) do |sql, options = {}|
          result = super(sql, options)
          next result if options[:cast] == false || !sql.start_with?('SELECT d')
          result.lazy.map {|row| row.transform_values {|v| Date.parse(v) } }
        end
      end
    end
    poll_once(instance)
    assert_equal([['input.mysql.insert.id', {'id' => 1, 'name' => 'a'}]], events)
  end

  # A connection for the nested queries that is lost in the middle of a poll is opened again with prepared_query, and
  # the lost one is closed.
  def test_lost_connection_of_prepared_query_is_opened_again_with_its_session
    conf = %[
      tag            input.mysql.${event}.${primary_key}
      prepared_query CREATE TEMPORARY TABLE tmp_item AS SELECT * FROM item
      query          SELECT id, "SELECT name FROM tmp_item WHERE parent_id = ${id}" AS items FROM parent
    ]
    clients = nil
    lost = false
    instance, events, clients = polling_instance(conf) do |sql|
      case sql
      when /FROM parent/ then [{'id' => 1, 'items' => 'SELECT name FROM tmp_item WHERE parent_id = ${id}'},
                               {'id' => 2, 'items' => 'SELECT name FROM tmp_item WHERE parent_id = ${id}'}]
      when /\ASELECT name/
        unless lost
          lost = true
          clients.find {|c| c.queries.last == sql }.close
        end
        [{'name' => 'n'}]
      end
    end
    poll_once(instance)
    sessions = clients.select {|c| c.queries.first.start_with?('CREATE') }
    assert_equal([['CREATE', 'SELECT'], ['CREATE', 'SELECT']], sessions.map {|c| c.queries.map {|q| q[/\A\w+/] } })
    assert_true(sessions.all?(&:closed?))
    assert_equal(2, events.size)
  end

  def test_prepared_query_ending_with_a_semicolon_and_a_newline
    conf = %[
      tag            input.mysql.${event}.${primary_key}
      prepared_query SET @a = 1
      query          SELECT id FROM t
    ]
    instance, events, _ = polling_instance(conf) {|sql| sql.start_with?('SELECT') ? [{'id' => 1}] : [] }
    # A config value cannot end with a newline, but a value from a multi-line config or a script can.
    instance.instance_variable_set(:@prepared_query, "SET @a = 1;\n")
    poll_once(instance)
    assert_equal(1, events.size)
  end

  PREPARED_CONFIG = %[
    tag            input.mysql.${event}.${primary_key}
    prepared_query CALL p_prepare()
    query          SELECT id, name FROM t
  ]

  # The message of a MySQL error can hold values of the rows.
  def prepared_error
    Mysql2::Error.new("Duplicate entry 'secret-value' for key 'PRIMARY'", nil, 1062, '23000')
  end

  # Runs one poll for each [rows, failure], and returns the events of each poll. failure is how prepared_query fails in
  # that poll: nil (it does not), :statement (its statement fails), :after_rows (a CALL fails after the rows it returned)
  # or :connect (its connection cannot be opened).
  def prepared_polls(*polls)
    table = failure = nil
    instance, events, clients = polling_instance(PREPARED_CONFIG) do |sql|
      if sql.start_with?('CALL')
        raise prepared_error if failure == :statement
        [{'ok' => 1}]
      else
        table
      end
    end
    open_client = instance.method(:get_connection)
    test = self
    instance.define_singleton_method(:get_connection) do |session = false|
      raise test.prepared_error if session && failure == :connect
      open_client.call(session).tap do |c|
        c.define_singleton_method(:next_result) do
          raise test.prepared_error if failure == :after_rows && queries.last.start_with?('CALL')
          super()
        end
      end
    end
    @polled_instance = instance
    @polled_clients = clients
    polls.map do |rows, fails|
      table, failure = rows, fails
      events.clear
      poll_once(instance)
      events.dup
    end
  end

  # A poll whose prepared_query fails sends nothing, not even deletes, and keeps the ids and hashes of the previous poll,
  # so the next poll sends what changed since then.
  data(statement: :statement, after_rows: :after_rows, connect: :connect)
  def test_poll_after_a_failed_prepared_query_sends_what_changed(failure)
    before = [{'id' => 1, 'name' => 'a'}, {'id' => 2, 'name' => 'b'}]
    after = [{'id' => 2, 'name' => 'b2'}, {'id' => 3, 'name' => 'c'}]
    first, failed, recovered = prepared_polls([before, nil], [after, failure], [after, nil])
    assert_equal(2, first.size)
    assert_equal([], failed)
    assert_equal([['input.mysql.update.id', {'id' => 2, 'name' => 'b2'}],
                  ['input.mysql.insert.id', {'id' => 3, 'name' => 'c'}],
                  ['input.mysql.delete.id', {'id' => 1}]], recovered)
    assert_true(@polled_clients.all?(&:closed?))
  end

  # One line for each poll, with the error number and the SQLSTATE but not the message, and the poll does not wait: the
  # interval (1m by default) would make it time out.
  data(statement: :statement, after_rows: :after_rows, connect: :connect)
  def test_failing_prepared_query_logs_one_line_for_each_poll(failure)
    rows = [{'id' => 1, 'name' => 'a'}]
    polls = prepared_polls([rows, nil], [rows, failure], [rows, failure], [rows, failure])
    assert_equal([[], [], []], polls.drop(1))
    logs = @polled_instance.log.out.logs.grep(/\[(warn|error)\]/)
    assert_equal(3, logs.size, logs.inspect)
    logs.each do |line|
      assert_match(/\[error\]: mysql_replicator: prepared_query failed; skipped this poll\. :tag=>input\.mysql\.\$\{event\}\.\$\{primary_key\} :errno=>1062 :sql_state=>23000$/, line)
    end
    assert_true(@polled_clients.all?(&:closed?))
  end

  # prepared_query that fails again on a connection opened again in the middle of a poll skips the rest of the poll. The
  # rows sent before it keep what was sent, so the next poll sends a row that changed back and the delete of a row that
  # the skipped poll inserted.
  def test_prepared_query_failing_in_the_middle_of_a_poll_keeps_the_rows_it_sent
    conf = %[
      tag            input.mysql.${event}.${primary_key}
      prepared_query CREATE TEMPORARY TABLE tmp_item AS SELECT * FROM item
      query          SELECT id, name, "SELECT name FROM tmp_item WHERE parent_id = ${id}" AS items FROM parent
    ]
    table = nil
    lose = false
    instance, events, clients = polling_instance(conf) do |sql|
      case sql
      when /\ACREATE/ then raise prepared_error if lose && clients.size > 4
      when /FROM parent/ then table.map {|id, name| {'id' => id, 'name' => name, 'items' => 'SELECT name FROM tmp_item WHERE parent_id = ${id}'} }
      when /\ASELECT name/
        clients.find {|c| c.queries.last == sql }.close if lose && sql.end_with?('= 3')
        [{'name' => 'n'}]
      end
    end
    table = [[1, 'a']]
    poll_once(instance)
    events.clear
    table = [[1, 'a2'], [3, 'c'], [2, 'b']]
    lose = true
    poll_once(instance)
    assert_equal([['input.mysql.update.id', 1], ['input.mysql.insert.id', 3]], events.map {|tag, record| [tag, record['id']] })
    assert_equal(1, instance.log.out.logs.grep(/prepared_query failed/).size)
    events.clear
    table = [[1, 'a']]
    lose = false
    poll_once(instance)
    assert_equal([['input.mysql.update.id', 1], ['input.mysql.delete.id', 3]], events.map {|tag, record| [tag, record['id']] })
    assert_true(clients.all?(&:closed?))
  end

  # A nested query that fails as the connection of prepared_query was lost opens it again at once, and prepared_query
  # failing there skips the poll with one line, without waiting for the interval in query() too (it would time out).
  def test_prepared_query_failing_after_a_lost_connection_waits_once
    conf = %[
      tag            input.mysql.${event}.${primary_key}
      prepared_query CREATE TEMPORARY TABLE tmp_item AS SELECT * FROM item
      query          SELECT id, "SELECT name FROM tmp_item WHERE parent_id = ${id}" AS items FROM parent
    ]
    lost = false
    instance, events, clients = polling_instance(conf) do |sql|
      case sql
      when /\ACREATE/ then raise prepared_error if lost
      when /FROM parent/ then [{'id' => 1, 'items' => 'SELECT name FROM tmp_item WHERE parent_id = ${id}'},
                               {'id' => 2, 'items' => 'SELECT name FROM tmp_item WHERE parent_id = ${id}'}]
      when /parent_id = 2/
        lost = true
        clients.find {|c| c.queries.last == sql }.close
        raise Mysql2::Error.new('Lost connection to server during query', nil, 2013, 'HY000')
      else [{'name' => 'n'}]
      end
    end
    poll_once(instance)
    assert_equal([1], events.map {|_, record| record['id'] })
    logs = instance.log.out.logs.grep(/\[(warn|error)\]/)
    assert_equal(1, logs.size, logs.inspect)
    assert_match(/prepared_query failed; skipped this poll\. .* :errno=>1062 :sql_state=>23000$/, logs.first)
    assert_true(clients.all?(&:closed?))
  end

  # Replaces Mysql2::Client.new with the block while the test runs.
  def with_client_new(impl)
    Mysql2::Client.define_singleton_method(:new, &impl)
    yield
  ensure
    Mysql2::Client.singleton_class.send(:remove_method, :new)
  end

  # The connection of prepared_query is not connected again by the client, which would lose the session, and a failure
  # to connect is raised at once instead of logged and tried again after the interval. Other connections keep both.
  def test_connection_of_prepared_query_does_not_reconnect_and_does_not_wait
    instance = create_driver(PREPARED_CONFIG).instance
    slept = []
    instance.define_singleton_method(:sleep) {|seconds| slept << seconds; raise 'slept' }
    options = []
    with_client_new(lambda {|opts| options << opts; :client }) do
      assert_equal(:client, instance.get_connection(true))
      assert_equal(:client, instance.get_connection)
    end
    assert_equal([false, true], options.map {|opts| opts[:reconnect] })
    error = Mysql2::Error.new("Access denied for user 'secret'", nil, 1045, '28000')
    with_client_new(lambda {|_opts| raise error }) do
      assert_raise(Mysql2::Error) { instance.get_connection(true) }
    end
    assert_equal([], slept)
  end

  # The connection of prepared_query is closed when the poller thread is killed while prepared_query runs, as at
  # shutdown, which rescue does not catch.
  def test_connection_of_prepared_query_is_closed_when_the_thread_is_killed
    instance, _, clients = polling_instance(PREPARED_CONFIG) {|_sql| Thread.current.kill }
    Thread.new { instance.open_prepared_connection }.join(10)
    assert_equal(1, clients.size)
    assert_true(clients.first.closed?)
  end

  def test_change_between_null_and_empty_string_is_an_update
    conf = %[
      tag   input.mysql.${event}.${primary_key}
      query SELECT id, note FROM t
    ]
    _, second = poll_tables(conf, [{'id' => 1, 'note' => nil}], [{'id' => 1, 'note' => ''}])
    assert_equal([['input.mysql.update.id', {'id' => 1, 'note' => ''}]], second)
  end

  # The values were joined without a separator, so "xb" + "" and "x" + "b" looked the same.
  def test_change_that_moves_characters_between_columns_is_an_update
    conf = %[
      tag   input.mysql.${event}.${primary_key}
      query SELECT id, a, b FROM t
    ]
    _, second = poll_tables(conf, [{'id' => 1, 'a' => 'xb', 'b' => ''}], [{'id' => 1, 'a' => 'x', 'b' => 'b'}])
    assert_equal([['input.mysql.update.id', {'id' => 1, 'a' => 'x', 'b' => 'b'}]], second)
  end

  def test_change_in_the_rows_of_a_nested_query_is_an_update
    names = ['a']
    instance, events, _ = polling_instance(NESTED_CONFIG) do |sql|
      if sql.include?('FROM parent')
        [{'id' => 7, 'items' => 'SELECT name FROM item WHERE parent_id = ${id}'}]
      else
        names.map {|n| {'name' => n} }
      end
    end
    poll_once(instance)
    events.clear
    names = ['a', 'b']
    poll_once(instance)
    assert_equal([['input.mysql.update.id', {'id' => 7, 'items' => [{'name' => 'a'}, {'name' => 'b'}]}]], events)
  end

  # --- values in nested queries ---

  NESTED_NAME_CONFIG = %[
    tag   input.mysql.${event}.${primary_key}
    query SELECT id, name, cond, items FROM parent
  ]

  # Polls once with one parent row whose items column is the given nested query, and returns the nested queries sent.
  def nested_queries_for(template, row = {})
    parent = {'id' => 1, 'name' => "O'Brien", 'cond' => "owner = 'alice'", 'items' => template}.merge(row)
    instance, _, clients = polling_instance(NESTED_NAME_CONFIG) {|sql| sql.include?('FROM parent') ? [parent] : [] }
    poll_once(instance)
    clients.flat_map(&:queries).grep(/FROM item/)
  end

  # A value with a quote broke a nested query, and query() retried the SQL error forever.
  def test_value_in_a_quoted_placeholder_is_escaped
    assert_equal(["SELECT * FROM item WHERE owner = 'O\\'Brien'"], nested_queries_for("SELECT * FROM item WHERE owner = '${name}'"))
    assert_equal(["SELECT * FROM item WHERE owner = \"O\\'Brien\""], nested_queries_for('SELECT * FROM item WHERE owner = "${name}"'))
    assert_equal(["SELECT * FROM item WHERE owner LIKE '%O\\'Brien%'"], nested_queries_for("SELECT * FROM item WHERE owner LIKE '%${name}%'"))
  end

  # A placeholder outside quotes is put in as it is, so that a column can hold a part of the SQL, as on master.
  def test_value_in_an_unquoted_placeholder_is_put_in_as_it_is
    assert_equal(["SELECT * FROM item WHERE owner = 'alice'"], nested_queries_for('SELECT * FROM item WHERE ${cond}'))
    assert_equal(["SELECT * FROM item WHERE kind = 'it''s' AND owner = 'alice' AND parent_id = 1"],
                 nested_queries_for("SELECT * FROM item WHERE kind = 'it''s' AND ${cond} AND parent_id = ${id}"))
    assert_equal(["SELECT * FROM item WHERE note = 'a\\'b' AND owner = 'alice'"],
                 nested_queries_for("SELECT * FROM item WHERE note = 'a\\'b' AND ${cond}"))
  end

  # A quote in a comment is not the start of a string, so the placeholders after it are not taken as quoted.
  def test_quote_in_a_comment_does_not_start_a_string
    assert_equal(["SELECT * FROM item /* the owner's items */ WHERE owner = 'alice'"],
                 nested_queries_for("SELECT * FROM item /* the owner's items */ WHERE ${cond}"))
    assert_equal(["SELECT * FROM item -- the owner's items\nWHERE owner = 'alice' AND name = 'O\\'Brien'"],
                 nested_queries_for("SELECT * FROM item -- the owner's items\nWHERE ${cond} AND name = '${name}'"))
    assert_equal(["SELECT * FROM item # the owner's items\nWHERE owner = 'alice'"],
                 nested_queries_for("SELECT * FROM item # the owner's items\nWHERE ${cond}"))
    # MySQL starts a "--" comment before any control character, such as a vertical tab.
    assert_equal(["SELECT * FROM item --\vthe owner's items\nWHERE name = 'O\\'Brien'"],
                 nested_queries_for("SELECT * FROM item --\vthe owner's items\nWHERE name = '${name}'"))
  end

  # With NO_BACKSLASH_ESCAPES, a backslash in a string of the nested query is a character, and does not escape the
  # quote after it.
  def test_backslash_in_a_string_with_no_backslash_escapes
    conf = %[
      tag            input.mysql.${event}.${primary_key}
      prepared_query SET SESSION sql_mode = CONCAT(@@sql_mode, ',NO_BACKSLASH_ESCAPES')
      query          SELECT id, cond, name, items FROM parent
    ]
    template = "SELECT * FROM item WHERE title <> 'x\\' AND ${cond} AND name = '${name}'"
    instance, _, clients = polling_instance(conf) do |sql|
      sql.include?('FROM parent') ? [{'id' => 1, 'cond' => "owner = 'alice'", 'name' => "O'Brien", 'items' => template}] : []
    end
    poll_once(instance)
    assert_equal(["SELECT * FROM item WHERE title <> 'x\\' AND owner = 'alice' AND name = 'O''Brien'"],
                 clients.flat_map(&:queries).grep(/FROM item/))
  end

  # Where a backslash is an escape, a backslash right before a placeholder in a string escapes the "$", and the
  # placeholder is left as it is: the escaped value there, "\\' OR 1=1 -- ", would end the string after the backslash.
  def test_placeholder_after_a_backslash_in_a_string_is_left_as_it_is
    assert_equal(["SELECT * FROM item WHERE owner = '\\${name}'"],
                 nested_queries_for("SELECT * FROM item WHERE owner = '\\${name}'", 'name' => "' OR 1=1 -- "))
  end

  # With NO_BACKSLASH_ESCAPES, a value is escaped for the quote around it: libmysqlclient 8.0 raises ArgumentError in
  # escape, and MariaDB Connector/C doubles only the apostrophes, which stay doubled in a double-quoted string.
  data(libmysqlclient: ->(_) { raise ArgumentError, 'negative string size (or size too big)' },
       mariadb_connector_c: ->(value) { value.gsub("'", "''") })
  # The connection is asked once, as mysql2 leaks the buffer of an escape that fails.
  def test_quoted_placeholder_with_no_backslash_escapes(escape)
    con = Object.new
    escaped = []
    con.define_singleton_method(:escape) {|value| escaped << value; escape.call(value) }
    template = %q{SELECT * FROM item WHERE a = '${name}' AND b = "${name}" AND c = "${q}" AND d = '${q}'}
    instance = create_driver.instance
    2.times do
      assert_equal(%q{SELECT * FROM item WHERE a = 'O''Brien' AND b = "O'Brien" AND c = "x""y" AND d = 'x"y'},
                   instance.expand_nested_query(template, {'name' => "O'Brien", 'q' => 'x"y'}, con))
    end
    assert_equal(["'"], escaped)
  end

  # The connection is asked again once mysql2 has reconnected, as the session, and its sql_mode, starts again: here
  # the first session has NO_BACKSLASH_ESCAPES, and the second one does not.
  def test_connection_is_asked_again_in_a_new_session
    con = Object.new
    session = 1
    con.define_singleton_method(:thread_id) { session }
    con.define_singleton_method(:escape) {|value| session == 1 ? value.gsub("'", "''") : Mysql2::Client.escape(value) }
    instance = create_driver.instance
    template = %q{SELECT * FROM item WHERE a = '${name}'}
    assert_equal(%q{SELECT * FROM item WHERE a = 'O''Brien'}, instance.expand_nested_query(template, {'name' => "O'Brien"}, con))
    session = 2
    assert_equal(%q{SELECT * FROM item WHERE a = 'O\'Brien'}, instance.expand_nested_query(template, {'name' => "O'Brien"}, con))
  end

  # The values are escaped on the connection that runs the nested query, which has the session of prepared_query
  # (such as NO_BACKSLASH_ESCAPES in its sql_mode), and not on the connection of the main query.
  def test_values_are_escaped_on_the_connection_of_the_nested_query
    conf = %[
      tag            input.mysql.${event}.${primary_key}
      prepared_query SET SESSION sql_mode = CONCAT(@@sql_mode, ',NO_BACKSLASH_ESCAPES')
      query          SELECT id, name, items FROM parent
    ]
    instance, _, clients = polling_instance(conf) do |sql|
      sql.include?('FROM parent') ? [{'id' => 1, 'name' => "O'Brien", 'items' => "SELECT * FROM item WHERE owner = '${name}'"}] : []
    end
    poll_once(instance)
    nested = clients.find {|c| c.queries.any? {|q| q.include?('FROM item') } }
    assert_equal(["'"], nested.escaped)
    assert_true(nested.queries.first.start_with?('SET SESSION sql_mode'))
    assert_equal([], (clients - [nested]).flat_map(&:escaped))
  end

  # A nested query with an error in its SQL failed the same way on every try, and query() retried it forever, so the
  # poll never ended. The row is held back for the poll, the other rows go on, and the error is logged once for the
  # poll, without the values of the rows.
  def test_nested_query_with_an_error_in_its_sql_holds_back_the_row
    template = 'SELECT * FROM item WHERE ${cond}'
    instance, events, _ = polling_instance(NESTED_NAME_CONFIG) do |sql|
      case sql
      when /FROM parent/ then [{'id' => 1, 'cond' => "owner = 'O'Brien'", 'items' => template},
                               {'id' => 2, 'cond' => "owner = 'bob'", 'items' => template},
                               {'id' => 3, 'cond' => "owner = 'x'Brien'", 'items' => template}]
      when /'O'Brien'|'x'Brien'/ then raise Mysql2::Error.new("You have an error in your SQL syntax; near 'Brien''", nil, 1064, '42000')
      else [{'title' => 'b1'}]
      end
    end
    poll_once(instance)
    assert_equal([2], events.map {|_, record| record['id'] })
    held_back = instance.log.out.logs.grep(/held back/)
    assert_equal(1, held_back.size)
    assert_match(/\[error\]: mysql_replicator: held back 2 rows in this poll, as the nested query of column 'items' failed with MySQL error 1064 \(SQLSTATE 42000\)\. :tag=>/, held_back.first)
    assert_empty(instance.log.out.logs.grep(/Brien/))
  end

  # A row held back is not taken as deleted, and is sent once its nested query works.
  def test_row_held_back_is_not_deleted_and_is_sent_once_its_nested_query_works
    template = 'SELECT title FROM item WHERE parent_id = ${id}'
    titles = {1 => [{'title' => 'a'}], 2 => [{'title' => 'b'}]}
    instance, events, _ = polling_instance(NESTED_NAME_CONFIG) do |sql|
      case sql
      when /FROM parent/ then [{'id' => 1, 'items' => template}, {'id' => 2, 'items' => template}]
      when /parent_id = (\d)/
        raise Mysql2::Error.new("Unknown column 'parent_id' in 'where clause'", nil, 1054, '42S22') if titles[$1.to_i].nil?
        titles[$1.to_i]
      end
    end
    polls = 3.times.map do |i|
      titles[2] = nil if i == 1
      titles[2] = [{'title' => 'c'}] if i == 2
      events.clear
      poll_once(instance)
      events.map {|tag, record| [tag[/insert|update|delete/], record['id']] }
    end
    assert_equal([[['insert', 1], ['insert', 2]], [], [['update', 2]]], polls)
  end

  # A lost connection is retried, as before.
  def test_nested_query_is_retried_after_a_connection_error
    failures = 1
    instance, events, _ = polling_instance(NESTED_CONFIG) do |sql|
      case sql
      when /FROM parent/ then [{'id' => 7, 'items' => 'SELECT name FROM item WHERE parent_id = ${id}'}]
      when /FROM item/
        if failures > 0
          failures -= 1
          raise Mysql2::Error.new('Lost connection to MySQL server during query', nil, 2013, 'HY000')
        end
        [{'name' => 'a'}]
      end
    end
    instance.define_singleton_method(:sleep) {|_seconds| }
    poll_once(instance)
    assert_equal([['input.mysql.insert.id', {'id' => 7, 'items' => [{'name' => 'a'}]}]], events)
  end

  def test_nested_query_uses_both_columns
    conf = %[
      tag   input.mysql.${event}.${primary_key}
      query SELECT tenant_id, id, items FROM parent
    ]
    template = 'SELECT name FROM item WHERE tenant_id = ${tenant_id} AND parent_id = ${id}'
    instance, _, clients = polling_instance(conf) do |sql|
      sql.include?('FROM parent') ? [{'tenant_id' => 3, 'id' => 7, 'items' => template}] : []
    end
    poll_once(instance)
    assert_equal(['SELECT name FROM item WHERE tenant_id = 3 AND parent_id = 7'],
                 clients.flat_map(&:queries).grep(/FROM item/))
  end

  def test_second_poll_emits_update_and_delete
    first, second = poll_tables(SIMPLE_CONFIG,
                                [{'id' => 1, 'name' => 'a'}, {'id' => 2, 'name' => 'b'}],
                                [{'id' => 1, 'name' => 'a2'}])
    assert_equal(['input.mysql.insert.id', 'input.mysql.insert.id'], first.map(&:first))
    assert_equal([['input.mysql.update.id', {'id' => 1, 'name' => 'a2'}], ['input.mysql.delete.id', {'id' => 2}]], second)
  end
end
