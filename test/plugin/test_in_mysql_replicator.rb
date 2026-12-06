require 'helper'
require 'fluent/test/driver/input'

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

  # --- value_format ---

  # Runs poll for one poll per table, with the rows of the query given for each poll, and the rows of a nested query
  # given by nested. Returns the events of each poll as [tag, record].
  def run_polls(conf, *tables, nested: ->(sql) { [] })
    instance = create_driver(conf).instance
    con = Object.new
    def con.close; end
    polls = [[]]
    instance.define_singleton_method(:get_connection) { con }
    instance.define_singleton_method(:query) do |sql, _con = nil|
      rows = sql == @query ? tables[polls.size - 1] : nested.call(sql)
      [rows.map(&:dup), con]
    end
    instance.define_singleton_method(:emit_record) {|tag, record| polls.last << [tag, record] }
    # The sleep after each poll moves on to the next table. StopIteration ends the loop of the poll.
    instance.define_singleton_method(:sleep) do |_seconds|
      raise StopIteration if polls.size >= tables.size
      polls << []
    end
    instance.poll
    polls
  end

  VALUE_FORMAT_CONFIG = %[
    tag   replicator.users.${event}.${primary_key}
    query SELECT id, ts, price, day, items FROM users
  ]

  def value_format_row(usec)
    {'id' => 1, 'ts' => Time.new(2026, 1, 1, 0, 0, Rational(usec, 1_000_000), '+09:00'), 'price' => BigDecimal('1.50'),
     'day' => Date.new(2026, 1, 1), 'items' => 'SELECT price FROM items WHERE user_id = ${id}'}
  end

  def test_value_format_defaults_to_to_s
    polls = run_polls(VALUE_FORMAT_CONFIG, [value_format_row(100_000)], [value_format_row(200_000)],
                      nested: ->(sql) { [{'price' => BigDecimal('12')}] })
    assert_equal [['replicator.users.insert.id', {'id' => 1, 'ts' => '2026-01-01 00:00:00 +0900', 'price' => '0.15e1', 'day' => '2026-01-01',
                                   'items' => [{'price' => '0.12e2'}]}]], polls[0]
    # Ruby's to_s drops the microseconds, so a change only in them is not an update, as before.
    assert_equal [], polls[1]
  end

  # value_format iso8601 sends DATETIME and DECIMAL values with their microseconds and without the exponent, in the
  # rows and in the rows of nested queries, and a change only in the microseconds is an update.
  def test_value_format_iso8601
    polls = run_polls(VALUE_FORMAT_CONFIG + "value_format iso8601\n", [value_format_row(100_000)], [value_format_row(200_000)],
                      nested: ->(sql) { [{'price' => BigDecimal('12')}] })
    assert_equal [['replicator.users.insert.id', {'id' => 1, 'ts' => '2026-01-01T00:00:00.100000+09:00', 'price' => '1.5', 'day' => '2026-01-01',
                                   'items' => [{'price' => '12'}]}]], polls[0]
    assert_equal [['replicator.users.update.id', {'id' => 1, 'ts' => '2026-01-01T00:00:00.200000+09:00', 'price' => '1.5', 'day' => '2026-01-01',
                                   'items' => [{'price' => '12'}]}]], polls[1]
  end

  KEY_CONFIG = %[
    tag   replicator.events.${event}.${primary_key}
    query SELECT ts, price, name FROM events
    primary_key ts,price
  ]

  def key_row(sec, price)
    {'ts' => Time.new(2026, 1, 1, 0, 0, Rational(sec * 1_000_000 + 100_000, 1_000_000), '+09:00'), 'price' => BigDecimal(price), 'name' => 'x'}
  end

  # With iso8601, a delete has the key in the form of the insert, so that both reach the same document (the _id in
  # Elasticsearch is the values of the key joined by ",").
  def test_value_format_iso8601_deletes_with_the_key_of_the_insert
    first, second = run_polls(KEY_CONFIG + "value_format iso8601\n", [key_row(0, '1.50'), key_row(1, '2.50')], [key_row(1, '2.50')])
    assert_equal [['replicator.events.delete.ts,price', {'ts' => '2026-01-01T00:00:00.100000+09:00', 'price' => '1.5'}]], second
    assert_equal first[0][1].values_at('ts', 'price'), second[0][1].values_at('ts', 'price')
  end

  # The default sends the key of a delete as mysql2 gives it, as before.
  def test_value_format_to_s_deletes_with_the_key_as_mysql2_gives_it
    _, second = run_polls(KEY_CONFIG, [key_row(0, '1.50'), key_row(1, '2.50')], [key_row(1, '2.50')])
    assert_equal [['replicator.events.delete.ts,price', key_row(0, '1.50').slice('ts', 'price')]], second
  end
end
