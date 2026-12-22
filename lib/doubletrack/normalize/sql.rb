# frozen_string_literal: true

module Doubletrack
  module Normalize
    # Canonical SQL text plus the inline literals it contained (ADR 0018). Boring on
    # purpose: a small tokenizer, not a parser. Identifier quotes are dropped, placeholders
    # unified to `?`, and literals (strings, numbers, NULL, TRUE/FALSE) replaced by `?`
    # and returned in order.
    module Sql
      TOKEN = /
        (?<string>'(?:[^']|'')*')
        | (?<quoted>"(?:[^"]|"")*"|`[^`]*`|\[[^\]]*\])
        | (?<placeholder>\?|\$\d+)
        | (?<word>[A-Za-z_][A-Za-z0-9_$.]*)
        | (?<number>-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)
        | (?<space>\s+)
        | (?<other>.)
      /mx
      # MySQL: backslash escapes in strings, and "..." is a string (docs/design/mysql.md).
      MYSQL_TOKEN = /
        (?<string>[xX]'\h*'|'(?:[^'\\]|''|\\.)*'|"(?:[^"\\]|""|\\.)*")
        | (?<quoted>`(?:[^`]|``)*`)
        | (?<placeholder>\?)
        | (?<word>[A-Za-z_][A-Za-z0-9_$.]*)
        | (?<number>-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)
        | (?<space>\s+)
        | (?<other>.)
      /mx
      MYSQL_ESCAPES = {"0" => "\0", "n" => "\n", "r" => "\r", "t" => "\t", "b" => "\b", "Z" => "\x1A"}.freeze
      INSERTED_ROW = /\A(?:INSERT|REPLACE)\b[^(]*\((?<columns>[^()]*)\) VALUES \((?<values>\?(?:, ?\?)*)\)(?! ?,)/i
      NAMED_LITERAL = /(?:(?<column>[\w.]+) ?= ?)?\?/
      KEYWORD_LITERALS = {"NULL" => nil, "TRUE" => true, "FALSE" => false}.freeze

      module_function

      # @param sql [String]
      # @param mysql [Boolean] read strings the way MySQL does
      # @return [Hash] {"sql" => String, "literals" => Array}
      def call(sql, mysql: false)
        out = +""
        literals = []
        previous = nil
        sql.to_s.scan(mysql ? MYSQL_TOKEN : TOKEN) do
          m = Regexp.last_match
          piece =
            if m[:string]
              literals << (mysql ? mysql_string(m[:string]) : m[:string][1..-2].gsub("''", "'"))
              "?"
            elsif m[:quoted]
              m[:quoted][1..-2]
            elsif m[:placeholder]
              "?"
            elsif m[:word]
              if KEYWORD_LITERALS.key?(m[:word].upcase)
                literals << KEYWORD_LITERALS[m[:word].upcase]
                "?"
              else
                m[:word]
              end
            elsif m[:number]
              # A leading "-" right after a value is subtraction, not a sign.
              if m[:number].start_with?("-") && previous && previous.match?(/[\w?)]\z/)
                out << "-"
                literals << number(m[:number][1..])
              else
                literals << number(m[:number])
              end
              "?"
            elsif m[:space]
              " "
            else
              m[:other]
            end
          next if piece == " " && (out.empty? || out.end_with?(" "))

          out << piece
          previous = out
        end
        {"sql" => out.strip, "literals" => literals}
      end

      def mysql_string(text)
        return text if text.match?(/\Ax/i) # binary: x'6869'

        quote = text[0]
        text[1..-2].gsub(/#{quote}{2}|\\(.)/m) { ($1) ? MYSQL_ESCAPES.fetch($1, $1) : quote }
      end

      # Moves the literals whose column is plain from canonical text under that column's
      # name, for a database whose adapter sends no binds. A literal without a column, or
      # whose column already has one, stays.
      # @param sql [String] canonical text, every literal a `?`
      # @return [Array(Hash, Array)] [column => literal, the other literals in order]
      def name_literals(sql, literals)
        columns = literal_columns(sql)
        return [{}, literals] unless columns.size == literals.size

        named = {}
        rest = columns.zip(literals).filter_map do |column, value|
          next [value] if column.nil? || named.key?(column)

          named[column] = value
          nil
        end
        [named, rest.flatten(1)]
      end

      # @return [Array<String, nil>] the column of each `?`, in order
      def literal_columns(sql)
        inserted = sql.match(INSERTED_ROW)
        row = inserted ? inserted[:columns].split(",").map(&:strip) : []
        row = [] if inserted && row.size != inserted[:values].count("?")
        rest = (inserted && row.any?) ? inserted.post_match : sql
        row + rest.scan(NAMED_LITERAL).map { |(column)| column&.split(".")&.last }
      end

      def number(text)
        text.match?(/[.eE]/) ? Float(text) : Integer(text, 10)
      end
    end
  end
end
