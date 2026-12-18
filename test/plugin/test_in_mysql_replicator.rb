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
    instance.define_singleton_method(:get_connection) { FakeMysqlClient.new(&responder).tap {|c| clients << c } }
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

  # A connection lost while the rows are read fails the poll in the middle. The rest of the poll is skipped without
  # deletes, and the next poll goes on from the rows that it sent.
  def test_poll_that_fails_in_the_middle_is_skipped_and_the_next_one_goes_on
    failing = Enumerator.new do |y|
      y << {'id' => 1, 'name' => 'a2'}
      y << {'id' => 3, 'name' => 'c'}
      raise Mysql2::Error, 'Lost connection to server during query'
    end
    tables = [
      [{'id' => 1, 'name' => 'a'}, {'id' => 2, 'name' => 'b'}],
      failing,
      [{'id' => 1, 'name' => 'a2'}],
    ]
    polls = poll_tables(SIMPLE_CONFIG, *tables).map {|events| events.map {|tag, record| [tag[/insert|update|delete/], record['id']] } }
    assert_equal([[['insert', 1], ['insert', 2]], [['update', 1], ['insert', 3]], [['delete', 2], ['delete', 3]]], polls)
    assert_equal(1, @polled_instance.log.out.logs.grep(/\[error\]: mysql_replicator: skipped the rest of this poll, as it failed\..*error_class=Mysql2::Error/).size)
  end

  def test_poll_that_fails_after_skipping_a_row_logs_the_skipped_rows_once
    failing = Enumerator.new do |y|
      y << {'id' => nil, 'name' => 'x'}
      raise Mysql2::Error, 'Lost connection to server during query'
    end
    poll_tables(SIMPLE_CONFIG, failing)
    assert_equal(1, @polled_instance.log.out.logs.grep(/\[error\]: mysql_replicator: skipped 1 rows without the primary key\./).size)
  end

  # When the buffer of the output is full, the emit fails and the poll stops there. The row that could not be emitted
  # is sent by the next poll, and the rows after it are not taken as deleted.
  def test_poll_goes_on_after_the_buffer_of_the_output_is_full
    table = nil
    instance, events, _ = polling_instance(SIMPLE_CONFIG) {|_sql| table }
    full = false
    emit = instance.method(:emit_record)
    instance.define_singleton_method(:emit_record) do |tag, record|
      raise Fluent::Plugin::Buffer::BufferOverflowError, 'buffer space has too many data' if full && record['id'] == 3
      emit.call(tag, record)
    end
    rows = [{'id' => 1, 'name' => 'a2'}, {'id' => 3, 'name' => 'c'}, {'id' => 2, 'name' => 'b'}]
    polls = [[[{'id' => 1, 'name' => 'a'}, {'id' => 2, 'name' => 'b'}], false], [rows, true], [rows, false]].map do |state, overflow|
      table, full = state, overflow
      events.clear
      poll_once(instance)
      events.map {|tag, record| [tag[/insert|update|delete/], record['id']] }
    end
    assert_equal([[['insert', 1], ['insert', 2]], [['update', 1]], [['insert', 3]]], polls)
    assert_equal(1, instance.log.out.logs.grep(/\[error\]: mysql_replicator: skipped the rest of this poll.*BufferOverflowError/).size)
  end

  # An empty result does not delete every row, but it must not drop the baseline either: when rows come back, the
  # ones that did not are deleted.
  def test_rows_missing_after_an_empty_result_are_deleted
    rows = [{'id' => 1, 'name' => 'a'}, {'id' => 2, 'name' => 'b'}, {'id' => 3, 'name' => 'c'}]
    [1, 2].each do |gap|
      _, *empty, back, same, all = poll_tables(SIMPLE_CONFIG, rows, *[[]] * gap, [rows[0]], [rows[0]], rows)
      assert_equal([[]] * gap, empty)
      assert_equal([['input.mysql.delete.id', {'id' => 2}], ['input.mysql.delete.id', {'id' => 3}]], back)
      assert_equal([], same)
      assert_equal([['input.mysql.insert.id', rows[1]], ['input.mysql.insert.id', rows[2]]], all)
    end
  end

  # A LEFT JOIN, for example, can give a row whose primary key is NULL. The rows after it are still in the table.
  def test_row_with_null_primary_key_does_not_make_the_rows_after_it_deleted
    rows = [{'id' => 1, 'name' => 'a'}, {'id' => 2, 'name' => 'b'}, {'id' => 3, 'name' => 'c'}]
    _, second = poll_tables(SIMPLE_CONFIG, rows, [rows[0], {'id' => nil, 'name' => 'x'}, rows[1], rows[2]])
    assert_equal([], second)
  end

  def test_rows_after_a_null_primary_key_are_emitted
    rows = [{'id' => nil, 'name' => 'x'}, {'id' => 1, 'name' => 'a'}]
    first, = poll_tables(SIMPLE_CONFIG, rows)
    assert_equal([['input.mysql.insert.id', {'id' => 1, 'name' => 'a'}]], first)
  end

  # A result whose rows all lack the primary key is not an empty result, which deletes nothing. The rows of the
  # previous poll are deleted, for example when a LEFT JOIN finds none of them any more, and only once.
  def test_rows_of_the_previous_poll_are_deleted_when_every_row_lacks_the_primary_key
    no_key = [{'id' => nil, 'name' => 'a'}]
    _, second, third = poll_tables(SIMPLE_CONFIG, [{'id' => 1, 'name' => 'a'}], no_key, no_key)
    assert_equal([['input.mysql.delete.id', {'id' => 1}]], second)
    assert_equal([], third)
  end

  # One line for each poll, not for each row, as a LEFT JOIN can give many such rows on every poll.
  def test_rows_without_the_primary_key_are_logged_once_for_each_poll
    rows = [{'id' => nil, 'name' => 'x'}, {'id' => 1, 'name' => 'a'}, {'id' => nil, 'name' => 'y'}]
    poll_tables(SIMPLE_CONFIG, rows, rows)
    skipped = @polled_instance.log.out.logs.grep(/skipped/)
    assert_equal(2, skipped.size)
    assert_match(/\[error\]: mysql_replicator: skipped 2 rows without the primary key\. :tag=>input\.mysql\.\$\{event\}\.\$\{primary_key\} :primary_key=>id$/, skipped.first)
  end

  # The primary key can come from a JSON expression. Its JSON null becomes nil only when the column is parsed.
  def test_row_whose_primary_key_is_the_json_null_is_skipped
    conf = %[
      tag          input.mysql.${event}.${primary_key}
      query        SELECT JSON_EXTRACT(doc, '$.id') AS id, name FROM docs
      json_columns id
    ]
    first, = poll_tables(conf, [{'id' => '1', 'name' => 'a'}, {'id' => 'null', 'name' => 'x'}, {'id' => '3', 'name' => 'c'}])
    assert_equal([1, 3], first.map {|_, record| record['id'] })
    assert_equal(1, @polled_instance.log.out.logs.grep(/skipped 1 rows without the primary key/).size)
  end

  def test_skipped_rows_with_binary_data_do_not_stop_the_poll
    skipped = [
      {'id' => nil, 'name' => 'x', 'token' => nil},
      {'id' => nil, 'name' => '猫', 'token' => "\xFF".b}
    ]
    _, second, third = poll_tables(SIMPLE_CONFIG, [{'id' => 11}], skipped, [{'id' => 12}])
    assert_equal([['input.mysql.delete.id', {'id' => 11}]], second)
    assert_equal([['input.mysql.insert.id', {'id' => 12}]], third)
  end

  # A DATE, DATETIME, TIME or DECIMAL column comes as a Date, Time or BigDecimal, which MessagePack cannot pack. These
  # values in the key of a delete are converted as in the row of the insert.
  def test_delete_with_a_date_time_or_decimal_key_has_the_key_of_the_insert
    conf = %[
      tag         input.mysql.${event}.${primary_key}
      query       SELECT price, day, at, name FROM t
      primary_key price,day,at
    ]
    rows = [1, 2].map do |n|
      {'price' => BigDecimal("#{n}.50"), 'day' => Date.new(2026, 1, n), 'at' => Time.utc(2026, 1, n, 9), 'name' => "r#{n}"}
    end
    inserted, _, deleted = poll_tables(conf, rows, [], [rows[0]])
    key_of_insert = inserted.last.last.slice('price', 'day', 'at')
    assert_equal([['input.mysql.delete.price,day,at', key_of_insert]], deleted)
    assert_nothing_raised { deleted.last.last.to_msgpack }
  end

  # The id keeps the values from the database. Time#to_s drops the fraction of a second, so two rows whose keys differ
  # only in it would become one row.
  def test_time_primary_keys_that_differ_in_a_fraction_of_a_second_stay_two_rows
    conf = %[
      tag         input.mysql.${event}.${primary_key}
      query       SELECT created_at, name FROM t
      primary_key created_at
    ]
    t = Time.utc(2026, 1, 1)
    rows = [{'created_at' => t + 0.25, 'name' => 'a'}, {'created_at' => t + 0.5, 'name' => 'b'}]
    first, second = poll_tables(conf, rows, rows)
    assert_equal(['input.mysql.insert.created_at'] * 2, first.map(&:first))
    assert_equal([], second)
  end

  def test_empty_result_deletes_nothing
    _, second = poll_tables(SIMPLE_CONFIG, [{'id' => 1, 'name' => 'a'}], [])
    assert_equal([], second)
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
