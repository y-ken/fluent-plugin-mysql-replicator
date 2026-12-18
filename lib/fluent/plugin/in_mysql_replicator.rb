require 'mysql2'
require 'digest/sha1'
require 'json'
require 'fluent/plugin/input'

module Fluent::Plugin
  class MysqlReplicatorInput < Fluent::Plugin::Input
    Fluent::Plugin.register_input('mysql_replicator', self)

    helpers :thread

    config_param :host, :string, :default => 'localhost'
    config_param :port, :integer, :default => 3306
    config_param :username, :string, :default => 'root'
    config_param :password, :string, :default => nil, :secret => true
    config_param :database, :string, :default => nil
    config_param :encoding, :string, :default => 'utf8'
    config_param :query, :string
    config_param :prepared_query, :string, :default => nil
    # A single column name, or a comma-separated list for a composite key
    # (e.g. "tenant_id,id"). The id used for change detection and the
    # Elasticsearch document _id is the combination of these columns.
    config_param :primary_key, :array, :default => ['id']
    config_param :interval, :string, :default => '1m'
    config_param :enable_delete, :bool, :default => true
    # Comma-separated column names whose MySQL JSON values should be parsed into
    # nested objects before emitting. Intended for Elasticsearch; do not set it
    # when the destination cannot store JSON objects (e.g. Solr).
    config_param :json_columns, :array, :default => []
    config_param :tag, :string, :default => nil

    def configure(conf)
      super
      @interval = Fluent::Config.time_value(@interval)

      if @tag.nil?
        raise Fluent::ConfigError, "mysql_replicator: missing 'tag' parameter. Please add following line into config like 'tag replicator.mydatabase.mytable.${event}.${primary_key}'"
      end

      log.info "adding mysql_replicator worker. :tag=>#{tag} :query=>#{@query} :prepared_query=>#{@prepared_query} :interval=>#{@interval}sec :enable_delete=>#{enable_delete} :json_columns=>#{@json_columns}"
    end

    def start
      super
      thread_create(:in_mysql_replicator_runner, &method(:run))
    end

    def shutdown
     super
    end

    def run
      begin
        poll
      rescue StandardError => e
        log.error "mysql_replicator: failed to execute query."
        log.error "error: #{e.message}"
        log.error e.backtrace.join("\n")
      end
    end

    def poll
      @table_hash = Hash.new
      @ids = Array.new
      @con = get_connection()
      @prepared_con = get_connection()
      loop do
        poll_once
        sleep @interval
      end
    end

    # Runs the query once, and emits the inserted, updated and deleted rows since the previous run.
    def poll_once
      rows_count = 0
      skipped_count = 0
      start_time = Time.now
      previous_ids = @ids
      current_ids = Array.new
      if !@prepared_query.nil?
        @prepared_query.split(/;/).each do |query|
          @prepared_con.query(query)
        end
      end
      rows, @con = query(@query, @con)
      result_empty = true
      rows.each do |row|
        result_empty = false
        hash_input = row.flatten
        # The id keeps the values from the database. Converted or parsed values could make two ids one, as Time#to_s
        # drops the fraction of a second, and the JSON "abc" and a malformed abc both give abc.
        id = extract_id(row)
        row.each {|k, v| row[k] = v.to_s if v.is_a?(Time) || v.is_a?(Date) || v.is_a?(BigDecimal)}
        parse_json_columns!(row, @json_columns)
        # A row without its primary key cannot be tracked, so it is skipped. Stopping here instead would leave the
        # rows after it out of current_ids, and they would be sent as deleted. It is checked after the JSON columns are
        # parsed, as a JSON null becomes nil only then.
        if extract_id(row).any?(&:nil?)
          skipped_count += 1
          next
        end
        current_hash = Digest::SHA1.hexdigest(hash_input.join)
        current_ids << id
        row.select {|k, v| nested_query_value?(v) }.each do |k, v|
          row[k] = [] unless row[k].is_a?(Array)
          nest_rows, @prepared_con = query(expand_placeholders(v, row), @prepared_con)
          nest_rows.each do |nest_row|
            nest_row.each {|k, v| nest_row[k] = v.to_s if v.is_a?(Time) || v.is_a?(Date) || v.is_a?(BigDecimal)}
            row[k] << nest_row
          end
          @prepared_con.close
        end
        if !@table_hash.include?(id)
          tag = format_tag(@tag, {:event => :insert})
          emit_record(tag, row)
        elsif @table_hash[id] != current_hash
          tag = format_tag(@tag, {:event => :update})
          emit_record(tag, row)
        end
        @table_hash[id] = current_hash
        rows_count += 1
      end
      @con.close
      # An empty result does not delete every row (see detect_deleted_ids). Keep the previous ids as the baseline, so
      # that the rows that do not come back are deleted when the query returns rows again. This depends on the result,
      # not on the ids: a result with rows replaces the baseline, even if none of its rows gave an id.
      @ids = current_ids unless result_empty
      if @enable_delete
        # A result whose rows were all skipped is not an empty result, which deletes nothing: none of the rows of the
        # previous poll is in it, so they are all deleted.
        deleted_ids = current_ids.empty? && skipped_count > 0 ? previous_ids : detect_deleted_ids(previous_ids, current_ids)
        if deleted_ids.count > 0
          hash_delete_by_list(@table_hash, deleted_ids)
          deleted_ids.each do |id|
            tag = format_tag(@tag, {:event => :delete})
            # The comparison uses the raw ids. The record converts a Date, Time or BigDecimal as the rows above do, so
            # that such a value is sent as the insert sent it, and the record can be packed with MessagePack.
            id = id.map {|v| v.is_a?(Time) || v.is_a?(Date) || v.is_a?(BigDecimal) ? v.to_s : v }
            emit_record(tag, Hash[@primary_key.zip(id)])
          end
        end
      end
      elapsed_time = sprintf("%0.02f", Time.now - start_time)
      log.info "mysql_replicator: finished execution :tag=>#{tag} :rows_count=>#{rows_count} :elapsed_time=>#{elapsed_time} sec"
    rescue StandardError => e
      # Such as a full buffer of the output, or a connection lost while the rows are read. The rest of the poll is
      # skipped, without deletes, as the rows that it did not read cannot be told from deleted ones, and the next poll
      # runs after the interval. The rows that this poll sent keep their hashes, and their ids join the ids of the
      # previous poll, so that the next poll sends a row that changes again, and a delete for a row that is gone.
      @ids = previous_ids | Array(current_ids).select {|id| @table_hash.include?(id) }
      begin
        @con.close if @con
      rescue StandardError
      end
      log.error "mysql_replicator: skipped the rest of this poll, as it failed. The next poll runs after the interval. :tag=>#{@tag} error_class=#{e.class} error=#{e.message}"
      log.error_backtrace e.backtrace
    ensure
      # In ensure, so that a poll that fails also logs the rows that it skipped before the failure.
      if skipped_count > 0
        log.error "mysql_replicator: skipped #{skipped_count} rows without the primary key. :tag=>#{tag} :primary_key=>#{@primary_key.join(',')}"
      end
    end

    # Replaces each ${column} in a nested query with the value of that column in the row.
    def expand_placeholders(query, row)
      query.gsub(/\$\{([^\}]+)\}/) { row[$1].to_s }
    end

    def hash_delete_by_list (hash, deleted_keys)
      deleted_keys.each{|k| hash.delete(k)}
    end

    # A row's id is the array of its primary-key column values, supporting
    # composite keys. It is a single-element array for a single-column key.
    def extract_id(row)
      @primary_key.map {|col| row[col] }
    end

    # Returns the primary keys that disappeared since the previous poll.
    #
    # The first poll only establishes a baseline: there is no previous snapshot
    # to diff against, so nothing is reported as deleted yet. This also avoids
    # the old `[*1...current_ids.max]` range, which raised "bad value for range"
    # for non-integer primary keys and allocated a huge array (and emitted
    # phantom deletes) for large / sparse integer ids. (#42)
    #
    # An empty result is not taken as "every row was deleted", and nothing is reported.
    def detect_deleted_ids(previous_ids, current_ids)
      return [] if previous_ids.empty?
      return [] if current_ids.empty?
      previous_ids - current_ids
    end

    # Parse the given columns' JSON string values into nested objects in place.
    # Non-string values, missing columns, and malformed JSON are left untouched
    # so enabling this never corrupts non-JSON data.
    def parse_json_columns!(row, columns)
      return if columns.empty?
      columns.each do |col|
        v = row[col]
        next unless v.is_a?(String)
        begin
          row[col] = JSON.parse(v)
        rescue JSON::ParserError
          # leave the original string as-is on malformed JSON
        end
      end
    end

    def format_tag(tag, param)
      pattern = {'${event}' => param[:event].to_s, '${primary_key}' => @primary_key.join(',')}
      tag.gsub(/(\${[a-z_]+})/) do
        log.warn "mysql_replicator: missing placeholder. :tag=>#{tag} :placeholder=>#{$1}" unless pattern.include?($1)
        pattern[$1]
      end
    end

    # A column value triggers a nested sub-query only when it is a query
    # template containing a `${placeholder}` (e.g. "SELECT ... WHERE x = ${id}").
    # Requiring the placeholder prevents ordinary text values that merely begin
    # with the word "SELECT" from being executed as SQL. (#4; mirrors the fix
    # already applied to mysql_replicator_multi in #6.)
    def nested_query_value?(value)
      value.to_s.strip.match?(/^SELECT[^\$]+\$\{[^\}]+\}/i)
    end

    def emit_record(tag, record)
      router.emit(tag, Fluent::Engine.now, record)
    end

    def query(query, con = nil)
      begin
        con = con.nil? ? get_connection : con
        con = con.ping ? con : get_connection
        return con.query(query), con
      rescue Exception => e
        log.warn "mysql_replicator: #{e}"
        sleep @interval
        retry
      end
    end

    def get_connection
      begin
        return Mysql2::Client.new({
          :host => @host,
          :port => @port,
          :username => @username,
          :password => @password,
          :database => @database,
          :encoding => @encoding,
          :reconnect => true,
          :stream => true,
          :cache_rows => false
        })
      rescue Exception => e
        log.warn "mysql_replicator: #{e}"
        sleep @interval
        retry
      end
    end
  end
end
