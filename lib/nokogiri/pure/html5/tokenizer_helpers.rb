# frozen_string_literal: true

require_relative "constants"
require_relative "entities"

module Nokogiri
  module Pure
    module Html5
      # Shared state IDs and byte predicates for the HTML5 tokenizer. State IDs are
      # immediate integers so the dispatch loop remains monomorphic under ZJIT.
      module TokenizerHelpers
        STATE_DATA = 0
        STATE_RCDATA = 1
        STATE_RAWTEXT = 2
        STATE_SCRIPT_DATA = 3
        STATE_PLAINTEXT = 4
        STATE_CDATA_SECTION = 5

        state_names = %w[
          TAG_OPEN END_TAG_OPEN TAG_NAME RCDATA_LESS_THAN_SIGN RCDATA_END_TAG_OPEN
          RCDATA_END_TAG_NAME RAWTEXT_LESS_THAN_SIGN RAWTEXT_END_TAG_OPEN RAWTEXT_END_TAG_NAME
          SCRIPT_DATA_LESS_THAN_SIGN SCRIPT_DATA_END_TAG_OPEN SCRIPT_DATA_END_TAG_NAME
          SCRIPT_DATA_ESCAPE_START SCRIPT_DATA_ESCAPE_START_DASH SCRIPT_DATA_ESCAPED
          SCRIPT_DATA_ESCAPED_DASH SCRIPT_DATA_ESCAPED_DASH_DASH SCRIPT_DATA_ESCAPED_LESS_THAN_SIGN
          SCRIPT_DATA_ESCAPED_END_TAG_OPEN SCRIPT_DATA_ESCAPED_END_TAG_NAME
          SCRIPT_DATA_DOUBLE_ESCAPE_START SCRIPT_DATA_DOUBLE_ESCAPED SCRIPT_DATA_DOUBLE_ESCAPED_DASH
          SCRIPT_DATA_DOUBLE_ESCAPED_DASH_DASH SCRIPT_DATA_DOUBLE_ESCAPED_LESS_THAN_SIGN
          SCRIPT_DATA_DOUBLE_ESCAPE_END BEFORE_ATTRIBUTE_NAME ATTRIBUTE_NAME AFTER_ATTRIBUTE_NAME
          BEFORE_ATTRIBUTE_VALUE ATTRIBUTE_VALUE_DOUBLE_QUOTED ATTRIBUTE_VALUE_SINGLE_QUOTED
          ATTRIBUTE_VALUE_UNQUOTED AFTER_ATTRIBUTE_VALUE_QUOTED SELF_CLOSING_START_TAG BOGUS_COMMENT
          MARKUP_DECLARATION_OPEN COMMENT_START COMMENT_START_DASH COMMENT COMMENT_LESS_THAN_SIGN
          COMMENT_LESS_THAN_SIGN_BANG COMMENT_LESS_THAN_SIGN_BANG_DASH
          COMMENT_LESS_THAN_SIGN_BANG_DASH_DASH COMMENT_END_DASH COMMENT_END COMMENT_END_BANG
          DOCTYPE BEFORE_DOCTYPE_NAME DOCTYPE_NAME AFTER_DOCTYPE_NAME AFTER_DOCTYPE_PUBLIC_KEYWORD
          BEFORE_DOCTYPE_PUBLIC_IDENTIFIER DOCTYPE_PUBLIC_IDENTIFIER_DOUBLE_QUOTED
          DOCTYPE_PUBLIC_IDENTIFIER_SINGLE_QUOTED AFTER_DOCTYPE_PUBLIC_IDENTIFIER
          BETWEEN_DOCTYPE_PUBLIC_AND_SYSTEM_IDENTIFIERS AFTER_DOCTYPE_SYSTEM_KEYWORD
          BEFORE_DOCTYPE_SYSTEM_IDENTIFIER DOCTYPE_SYSTEM_IDENTIFIER_DOUBLE_QUOTED
          DOCTYPE_SYSTEM_IDENTIFIER_SINGLE_QUOTED AFTER_DOCTYPE_SYSTEM_IDENTIFIER BOGUS_DOCTYPE
          CDATA_SECTION_BRACKET CDATA_SECTION_END CHARACTER_REFERENCE
          NAMED_CHARACTER_REFERENCE AMBIGUOUS_AMPERSAND NUMERIC_CHARACTER_REFERENCE
          HEXADECIMAL_CHARACTER_REFERENCE_START DECIMAL_CHARACTER_REFERENCE_START
          HEXADECIMAL_CHARACTER_REFERENCE DECIMAL_CHARACTER_REFERENCE NUMERIC_CHARACTER_REFERENCE_END
        ].freeze
        state_index = 6
        state_names.each do |state_name|
          const_set("STATE_#{state_name}".to_sym, state_index)
          state_index += 1
        end

        # Set for control bytes which interrupt a clean data-state text run.
        DATA_SPECIAL_BYTE = begin
          table = Array.new(256, false)
          table[0] = true
          table[13] = true
          table[38] = true
          table.freeze
        end

        ASCII_WS_BYTE = begin
          table = Array.new(256, false)
          table[9] = true
          table[10] = true
          table[12] = true
          table[32] = true
          table.freeze
        end

        ERROR_MESSAGES = {
          "unexpected-null-character" => "Unexpected null character.",
          "duplicate-attribute" => "Duplicate attribute.",
          "end-tag-with-attributes" => "End tag with attributes.",
          "end-tag-with-trailing-solidus" => "End tag with trailing solidus.",
          "missing-semicolon-after-character-reference" => "Missing semicolon after character reference.",
          "null-character-reference" => "Null character reference.",
          "control-character-reference" => "Control character reference.",
          "character-reference-outside-unicode-range" => "Character reference outside the Unicode range.",
          "surrogate-character-reference" => "Surrogate character reference.",
          "noncharacter-character-reference" => "Noncharacter character reference.",
          "absence-of-digits-in-numeric-character-reference" => "Absence of digits in numeric character reference.",
          "nested-comment" => "Nested comment.",
          "abrupt-closing-of-empty-comment" => "Abrupt closing of empty comment.",
          "eof-in-comment" => "End of file in comment.",
          "incorrectly-closed-comment" => "Incorrectly closed comment.",
          "incorrectly-opened-comment" => "Incorrectly opened comment.",
          "invalid-first-character-of-tag-name" => "Invalid first character of tag name.",
          "missing-end-tag-name" => "Missing end tag name.",
          "missing-attribute-value" => "Missing attribute value.",
          "unexpected-character-in-unquoted-attribute-value" => "Unexpected character in unquoted attribute value.",
          "unexpected-solidus-in-tag" => "Unexpected solidus in tag.",
          "eof-in-tag" => "End of file in tag.",
          "eof-before-tag-name" => "End of file before tag name.",
          "eof-in-doctype" => "End of file in doctype.",
          "eof-in-cdata" => "End of file in CDATA section.",
          "missing-doctype-name" => "Missing doctype name.",
          "missing-doctype-public-identifier" => "Missing doctype public identifier.",
          "missing-doctype-system-identifier" => "Missing doctype system identifier.",
          "missing-quote-before-doctype-public-identifier" => "Missing quote before doctype public identifier.",
          "missing-quote-before-doctype-system-identifier" => "Missing quote before doctype system identifier.",
          "missing-whitespace-after-doctype-public-keyword" => "Missing whitespace after doctype public keyword.",
          "missing-whitespace-after-doctype-system-keyword" => "Missing whitespace after doctype system keyword.",
          "missing-whitespace-between-attributes" => "Missing whitespace between attributes.",
          "missing-whitespace-between-doctype-public-and-system-identifiers" => "Missing whitespace between doctype public and system identifiers.",
          "unexpected-character-after-doctype-system-identifier" => "Unexpected character after doctype system identifier.",
          "invalid-character-sequence-after-doctype-name" => "Invalid character sequence after doctype name.",
          "missing-whitespace-before-doctype-name" => "Missing whitespace before doctype name.",
          "eof-in-script-html-comment-like-text" => "End of input in text that resembles an HTML comment inside script element content.",
          "cdata-in-html-content" => "CDATA section in HTML content.",
          "unknown-named-character-reference" => "Unknown named character reference.",
          "unexpected-question-mark-instead-of-tag-name" => "Unexpected '?' where start tag name is expected.",
          "unexpected-character-in-attribute-name" => "Unexpected character in attribute name.",
        }.freeze

        private

        def tokenizer_error(code, line = @line, col = @col)
          if @recording_errors
            @tree_builder.record_error(code, ERROR_MESSAGES[code], line, col)
          end
          nil
        end

        def tokenizer_ascii_alpha?(byte)
          (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
        end

        def tokenizer_ascii_alnum?(byte)
          tokenizer_ascii_alpha?(byte) || (byte >= 48 && byte <= 57)
        end

        def tokenizer_ascii_ws?(byte)
          byte == 9 || byte == 10 || byte == 12 || byte == 13 || byte == 32
        end

        def tokenizer_ascii_lower(byte)
          byte >= 65 && byte <= 90 ? byte | 32 : byte
        end
      end
    end
  end
end
