require 'fluent/plugin/input'

module Fluent::Plugin
  class MysqlReplicatorMultiInput < Fluent::Plugin::Input
    Fluent::Plugin.register_input('mysql_replicator_multi', self)

    helpers :thread

    def initialize
      require 'mysql2'
      require 'digest/sha1'
      require 'json'
      super
    end

    config_param :manager_host, :string, :default => 'localhost'
    config_param :manager_port, :integer, :default => 3306
    config_param :manager_username, :string, :default => nil
    config_param :manager_password, :string, :default => '', :secret => true
    config_param :manager_database, :string, :default => 'replicator_manager'
    config_param :tag, :string, :default => nil

    config_param :bulk_insert_count, :integer, :default => 50
    config_param :bulk_insert_timeout, :integer, :default => 10

    def configure(conf)
      super
      if @tag.nil?
        raise Fluent::ConfigError, "mysql_replicator_multi: missing 'tag' parameter. Please add following line into config like 'tag replicator.${name}.${event}.${primary_key}'"
      end
    end

    def start
      super
      begin
        @threads = []
        @mutex = Mutex.new
        @manager_db = get_manager_connection
        @manager_db.query("SET SESSION wait_timeout=1800;")
        setting_query_pk_range
        @running = true
        @threads << thread_create(:in_mysql_replicator_flusher) {
          @hash_table_bulk_insert = []
          @hash_table_bulk_insert_last_time = Time.now
          hash_table_flusher
        }
        get_settings.each_with_index do |config, idx|
          @threads << thread_create(:"in_mysql_replicator_pollers_#{idx}") {
            poll(config)
          }
        end
        log.error "mysql_replicator_multi: stop working due to empty configuration" if @threads.empty?
      rescue StandardError => e
        log.error "error: #{e.message}"
        log.error e.backtrace.join("\n")
      end
    end

    def stop
      @running = false
      super
    end

    def shutdown
      @threads.each(&:join)
      super
    end

    def get_settings
      manager_db = get_manager_connection
      settings = []
      query = "SELECT * FROM settings WHERE is_active = 1;"
      manager_db.query(query).each do |row|
        settings << row
      end
      return settings
    end

    def poll(config)
      begin
        masked_config = Hash[config.map {|k,v| (k == 'password') ? [k, v.to_s.gsub(/./, '*')] : [k,v]}]
        @mutex.synchronize {
          log.info "mysql_replicator_multi: polling start. :config=>#{masked_config}"
        }
        primary_key = config['primary_key']
        json_columns = (config['json_columns'] || '').split(',').map(&:strip).reject(&:empty?)
        key_range = @mutex.synchronize { setting_query_pk_range }
        previous_id = current_id = nil
        while @running
          rows_count = 0
          non_integer_count = 0
          non_integer_key = nil
          start_time = Time.now
          db = nil
          nest_db = nil
          begin
            unless config['prepared_query'].nil?
              nest_db = get_origin_connection(config)
              config['prepared_query'].strip.split(/;/).each do |query|
                nest_db.query(query)
              end
            end
            db = get_origin_connection(config)
            db.query(config['query']).each do |row|
              # A key that does not read back the same from setting_query_pk of hash_tables, such as "0012", "abc" or
              # an integer out of the range of its type, would be sent with an id that its delete cannot match, so the
              # row is not sent. The rows are logged once for each poll, with one of the keys. A NULL key is not
              # checked here.
              id = row[primary_key]
              unless id.nil? || integer_key?(id, key_range)
                non_integer_count += 1
                non_integer_key ||= id
                next
              end
              row.each {|k, v| row[k] = v.to_s if v.is_a?(Time) || v.is_a?(Date) || v.is_a?(BigDecimal)}
              parse_json_columns!(row, json_columns)
              row.select {|k, v| v.to_s.strip.match(/^SELECT[^\$]+\$\{[^\}]+\}/i) }.each do |k, v|
                row[k] = [] unless row[k].is_a?(Array)
                nest_db.query(v.gsub(/\$\{([^\}]+)\}/) {|matched| row[$1].to_s}).each do |nest_row|
                  nest_row.each {|k, v| nest_row[k] = v.to_s if v.is_a?(Time) || v.is_a?(Date) || v.is_a?(BigDecimal)}
                  row[k] << nest_row
                end
              end
              current_id = row[primary_key]
              @mutex.synchronize {
                if row[primary_key].nil?
                  log.error "mysql_replicator_multi: missing primary_key. :setting_name=>#{config['name']} :primary_key=>#{primary_key}"
                  break
                end
                detect_insert_update(config, row)
                detect_delete(config, current_id, previous_id)
              }
              previous_id = current_id
              rows_count += 1
            end
          rescue Mysql2::Error => e
            raise e unless config['enable_retry'] == 1

            @mutex.synchronize {
              log.error "mysql_replicator_multi: failed due to an error caused by the database. :setting_name=>#{config['name']}"
              log.error "error: #{e.message}"
              log.error e.backtrace.join("\n")
            }
            sleep config['retry_interval']
          ensure
            db.close if db
            nest_db.close if nest_db && !config['prepared_query'].nil?
            # Logged here, so that the count is not lost when an error leaves the poll.
            if non_integer_count > 0
              @mutex.synchronize {
                log.error "mysql_replicator_multi: skipped #{non_integer_count} rows whose primary key does not read back the same from setting_query_pk of hash_tables (not an integer, or out of the range of its type), such as #{non_integer_key.inspect}. :setting_name=>#{config['name']} :primary_key=>#{primary_key}"
              }
            end
          end
          elapsed_time = sprintf("%0.02f", Time.now - start_time)
          @mutex.synchronize {
            log.info "mysql_replicator_multi: execution finished. :setting_name=>#{config['name']} :rows_count=>#{rows_count} :elapsed_time=>#{elapsed_time} sec"
          }
          sleep config['interval']
        end
      rescue StandardError => e
        @mutex.synchronize {
          log.error "mysql_replicator_multi: failed to execute query. :config=>#{masked_config}"
          log.error "error: #{e.message}"
          log.error e.backtrace.join("\n")
        }
      end
    end

    # True for a key that reads back the same from setting_query_pk of hash_tables: an integer, or the text of one, in
    # the range of the column (not checked when the range is nil). "0012", "abc", "1.5", a DECIMAL and a date are not.
    def integer_key?(id, range)
      text = id.to_s
      number = text.to_i
      text == number.to_s && (range.nil? || range.cover?(number))
    end

    INTEGER_TYPE_BITS = {'tinyint' => 8, 'smallint' => 16, 'mediumint' => 24, 'int' => 32, 'bigint' => 64}

    # The range of setting_query_pk of hash_tables (INT in setup_mysql_replicator_multi.sql), read from its type once,
    # when the plugin connects. nil, with a warning, when the type cannot be read: the keys are then not checked
    # against a range.
    def setting_query_pk_range
      return @setting_query_pk_range if defined?(@setting_query_pk_range)
      @setting_query_pk_range = begin
        column = @manager_db.query("SELECT DATA_TYPE AS data_type, COLUMN_TYPE AS column_type FROM information_schema.COLUMNS WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = 'hash_tables' AND COLUMN_NAME = 'setting_query_pk'").first
        bits = column && INTEGER_TYPE_BITS[column['data_type'].to_s.downcase]
        raise "not an integer type: #{column && column['column_type'].inspect}" unless bits
        if column['column_type'].to_s.downcase.include?('unsigned')
          0..(2**bits - 1)
        else
          -2**(bits - 1)..(2**(bits - 1) - 1)
        end
      rescue StandardError => e
        log.warn "mysql_replicator_multi: the primary keys are not checked against the range of setting_query_pk of hash_tables, as its integer type is not known. :error=>#{e.message}"
        nil
      end
    end

    def detect_insert_update(config, row)
      primary_key = config['primary_key']
      current_id = row[primary_key]
      stored_hash = config['enable_loose_insert'] == 1 ? "" : get_stored_hash(config['name'], current_id)
      current_hash = Digest::SHA1.hexdigest(row.flatten.join)

      event = nil
      if stored_hash.empty?
        event = :insert
      elsif stored_hash != current_hash
        event = :update
      end
      unless event.nil?
        tag = format_tag(@tag, {:name => config['name'], :event => event, :primary_key => config['primary_key']})
        emit_record(tag, row)
        update_hashtable({:event => event, :id => current_id, :setting_name => config['name'], :hash => current_hash})
      end
    end

    def get_stored_hash(setting_name, id)
      query = "SELECT SQL_NO_CACHE setting_query_hash FROM hash_tables WHERE setting_query_pk = #{id.to_i} AND setting_name = '#{setting_name}'"
      row = @manager_db.query(query).first
      return row.nil? ? "" : row['setting_query_hash']
    end

    def detect_delete(config, current_id, previous_id)
      return if config['enable_delete'] != 1 || previous_id.nil?
      deleted_ids = collect_gap_ids(config, current_id, previous_id)
      unless deleted_ids.empty?
        event = :delete
        deleted_ids.each do |id|
          tag = format_tag(@tag, {:name => config['name'], :event => event, :primary_key => config['primary_key']})
          emit_record(tag, {config['primary_key'] => id})
        end
        update_hashtable({:event =>  event, :ids => deleted_ids, :setting_name => config['name']})
      end
    end

    def collect_gap_ids(config, current_id, previous_id)
      setting_name = config['name']
      if (current_id - previous_id) > 1 && config['enable_loose_delete'] == 0
        query = "SELECT SQL_NO_CACHE setting_query_pk FROM hash_tables
          WHERE setting_name = '#{setting_name}'
          AND setting_query_pk > #{previous_id.to_i} AND setting_query_pk < #{current_id.to_i}"
      elsif (current_id - previous_id) > 1 && config['enable_loose_delete'] == 1
        return [*previous_id...current_id] - [current_id,previous_id]
      elsif previous_id > current_id
        query = "SELECT SQL_NO_CACHE setting_query_pk FROM hash_tables
          WHERE setting_name = '#{setting_name}'
          AND setting_query_pk > #{previous_id.to_i}"
      elsif previous_id == current_id
        query = "SELECT SQL_NO_CACHE setting_query_pk FROM hash_tables
          WHERE setting_name = '#{setting_name}'
          AND (setting_query_pk > #{current_id.to_i} OR setting_query_pk < #{current_id.to_i})"
      end
      ids = Array.new
      unless query.nil?
        @manager_db.query(query).each do |row|
          ids << row['setting_query_pk']
        end
      end
      return ids
    end

    def update_hashtable(opts)
      case opts[:event]
      when :insert
        add_hash_table_buffer(opts[:setting_name], opts[:id], opts[:hash])
      when :update
        query = "UPDATE hash_tables SET setting_query_hash = '#{opts[:hash]}' WHERE setting_name = '#{opts[:setting_name]}' AND setting_query_pk = '#{opts[:id]}'"
      when :delete
        query = "DELETE FROM hash_tables WHERE setting_name = '#{opts[:setting_name]}' AND setting_query_pk IN(#{opts[:ids].join(',')})"
      end
      @manager_db.query(query) unless query.nil?
    end

    def format_tag(tag, param)
      pattern = {'${name}' => param[:name], '${event}' => param[:event].to_s, '${primary_key}' => param[:primary_key]}
      tag.gsub(/(\${[a-z_]+})/) do
        log.warn "mysql_replicator_multi: unknown placeholder found. :tag=>#{tag} :placeholder=>#{$1}" unless pattern.include?($1)
        pattern[$1]
      end
    end

    def add_hash_table_buffer(setting_name, id, hash)
      @hash_table_bulk_insert << "('#{setting_name}','#{id}','#{hash}')"
      flush_hash_table if @hash_table_bulk_insert.size >= @bulk_insert_count
    end

    def hash_table_flusher
      begin
        while @running
          if @hash_table_bulk_insert.empty? || @bulk_insert_timeout > (Time.now - @hash_table_bulk_insert_last_time)
            sleep @bulk_insert_timeout
            next
          end
          @mutex.synchronize {
            flush_hash_table
          }
        end
        @mutex.synchronize {
          flush_hash_table
        }
      rescue StandardError => e
        @mutex.synchronize {
          log.error "mysql_replicator_multi: failed to flush buffered query. :config=>#{masked_config}"
          log.error "error: #{e.message}"
          log.error e.backtrace.join("\n")
        }
      end
    end

    def flush_hash_table
      return if @hash_table_bulk_insert.empty?
      query = "INSERT INTO hash_tables (setting_name,setting_query_pk,setting_query_hash)
        VALUES #{@hash_table_bulk_insert.join(',')}
        ON DUPLICATE KEY UPDATE setting_query_hash = VALUES(setting_query_hash)"
      @manager_db.query(query)
      @hash_table_bulk_insert.clear
      @hash_table_bulk_insert_last_time = Time.now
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

    def emit_record(tag, record)
      router.emit(tag, Fluent::Engine.now, record)
    end

    def get_manager_connection
      begin
        return Mysql2::Client.new(
          :host => @manager_host,
          :port => @manager_port,
          :username => @manager_username,
          :password => @manager_password,
          :database => @manager_database,
          :encoding => 'utf8',
          :reconnect => true,
          :stream => false,
          :cache_rows => false
        )
      rescue Mysql2::Error => e
        raise "mysql_replicator_multi: #{e}"
      end
    end

    def get_origin_connection(config)
      begin
        return Mysql2::Client.new(
          :host => config['host'],
          :port => config['port'],
          :username => config['username'],
          :password => config['password'],
          :database => config['database'],
          :encoding => 'utf8',
          :reconnect => true,
          :stream => true,
          :cache_rows => false
        )
      rescue Mysql2::Error => e
        if config['enable_retry'] == 1
          raise e
        else
          raise "mysql_replicator_multi: #{e}"
        end
      end
    end
  end
end
