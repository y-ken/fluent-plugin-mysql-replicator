require 'strscan'
require 'mysql2'

module Fluent
  module Plugin
    # The nested queries of mysql_replicator and mysql_replicator_multi: a column value such as
    # "SELECT ... WHERE parent_id = ${id}" is run for each row, with the placeholders filled from the row.
    module MysqlReplicatorNestedQuery
      # Raised when a nested query fails with an error in its SQL, which running it again does not fix.
      class SqlError < StandardError
        attr_reader :column, :error_number, :sql_state

        def initialize(column, error)
          @column = column
          @error_number = error.error_number
          @sql_state = error.sql_state
          super("the nested query of column '#{column}' failed with MySQL error #{@error_number} (SQLSTATE #{@sql_state})")
        end
      end

      # Replaces each ${column} in a nested query with the value of that column in the row.
      #
      # A placeholder inside a quoted string, such as '${name}' or '%${name}%', is escaped for that string, so that a
      # quote in the value does not end the string: with the escape of the connection that runs the query
      # (mysql_real_escape_string, which follows its character set) where a backslash is an escape, and by doubling
      # the quote around the placeholder with NO_BACKSLASH_ESCAPES, where a backslash is a character. A placeholder
      # outside quotes is put in as it is, so that a column can hold a part of the SQL, such as a condition. Quotes in
      # a comment (/* */, "-- " or #) do not start a string, and the placeholders in a comment are put in as they are.
      #
      # Where a backslash is an escape, a backslash right before a placeholder in a string, as in '\${name}', escapes
      # the "$", and the placeholder is left as it is. Putting in the escaped value there would let the backslash
      # escape the backslash of the value, so that a quote in the value would end the string.
      def expand_nested_query(template, row, con)
        scanner = StringScanner.new(template)
        expanded = +''
        quote = nil
        backslash_escapes = nil
        until scanner.eos?
          if scanner.scan(PLACEHOLDER)
            value = row[scanner[1]].to_s
            if quote == "'" || quote == '"'
              backslash_escapes = backslash_escapes?(con, backslash_escapes)
              expanded << (backslash_escapes ? con.escape(value) : value.gsub(quote, quote * 2))
            else
              expanded << value
            end
          elsif quote.nil? && scanner.scan(COMMENT)
            expanded << scanner.matched.gsub(PLACEHOLDER) { row[$1].to_s }
          elsif (quote == "'" || quote == '"') && scanner.check(/\\./m) &&
                (backslash_escapes = backslash_escapes?(con, backslash_escapes))
            expanded << scanner.scan(/\\./m)
          elsif scanner.scan(/['"`]/)
            if quote.nil?
              quote = scanner.matched
            elsif quote == scanner.matched
              quote = nil
            end
            expanded << scanner.matched
          else
            expanded << scanner.scan(%r{[^$'"`\\/#-]+|.}m)
          end
        end
        expanded
      end

      PLACEHOLDER = /\$\{([^\}]+)\}/
      # A comment of MySQL. "--" starts one when a space or a control character follows, as in MySQL. "/*!" and "/*+"
      # are read as SQL (a versioned comment, which the server runs from its version on, and an optimizer hint), so
      # they are not comments here; the README says not to put a quote or a comment in a versioned comment or a hint.
      COMMENT = %r{/\*(?![!+]).*?(?:\*/|\z)|--(?=[\s\x00-\x1f\x7f]|\z)[^\n]*|\#[^\n]*}m

      # Whether a backslash in a string is an escape in the session of the connection, which it is not with
      # NO_BACKSLASH_ESCAPES. The escape of the connection tells: it puts a backslash before an apostrophe only without
      # it. With it, the escape of libmysqlclient 8.0 fails (mysql2 raises ArgumentError), and that of MariaDB
      # Connector/C doubles the apostrophe, which is not an escape in a double-quoted string, so it is not used then.
      # The answer is kept on the connection for its session, told by the thread id, which changes when mysql2
      # reconnects and the session starts again: mysql2 does not free the buffer of an escape that fails, so asking
      # for every nested query would leak memory.
      def backslash_escapes?(con, known)
        return known unless known.nil?
        session = con.respond_to?(:thread_id) ? con.thread_id : nil
        kept = con.instance_variable_get(:@fluent_mysql_replicator_backslash_escapes)
        return kept[1] if kept && kept[0] == session
        answer = begin
          con.escape("'") == "\\'"
        rescue ArgumentError
          false
        end
        con.instance_variable_set(:@fluent_mysql_replicator_backslash_escapes, [session, answer])
        answer
      end

      # Whether a MySQL error is in the SQL or in the data, so that running the query again fails the same way:
      # SQLSTATE class 42 (such as a syntax error, an unknown column or table, or a denied command), 22 (a data
      # exception) or 21 (such as a subquery that returns more than one row). A lost connection and other errors
      # of the server or the client are not.
      def sql_error?(error)
        error.is_a?(Mysql2::Error) && error.sql_state.to_s.start_with?('42', '22', '21')
      end
    end
  end
end
