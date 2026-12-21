# frozen_string_literal: true

module Nokogiri
  module Gumbo
    DEFAULT_MAX_ATTRIBUTES = 400
    DEFAULT_MAX_ERRORS = 0
    DEFAULT_MAX_TREE_DEPTH = 400
    ALLOWED_OPTIONS = [:max_attributes, :max_errors, :max_tree_depth, :parse_noscript_content_as_text].freeze

    def self.parse(string, url, doc_class,
      max_attributes: DEFAULT_MAX_ATTRIBUTES,
      max_errors: DEFAULT_MAX_ERRORS,
      max_tree_depth: DEFAULT_MAX_TREE_DEPTH,
      parse_noscript_content_as_text: false)
      if string && string.getbyte(0) == 0xEF && string.bytesize >= 3 &&
          string.getbyte(1) == 0xBB && string.getbyte(2) == 0xBF
        string = string.byteslice(3, string.bytesize - 3)
      end
      string = string.scrub("\uFFFD") if string && !string.valid_encoding?
      Nokogiri::Pure::Html5::TreeBuilder._parse_document_fast(
        string,
        url,
        doc_class,
        max_attributes,
        max_errors,
        max_tree_depth,
        parse_noscript_content_as_text,
      )
    end

    def self.fragment(fragment, string, context,
      max_attributes: DEFAULT_MAX_ATTRIBUTES,
      max_errors: DEFAULT_MAX_ERRORS,
      max_tree_depth: DEFAULT_MAX_TREE_DEPTH,
      parse_noscript_content_as_text: false)
      if string && string.getbyte(0) == 0xEF && string.bytesize >= 3 &&
          string.getbyte(1) == 0xBB && string.getbyte(2) == 0xBF
        string = string.byteslice(3, string.bytesize - 3)
      end
      string = string.scrub("\uFFFD") if string && !string.valid_encoding?
      Nokogiri::Pure::Html5::TreeBuilder._parse_fragment_fast(
        fragment,
        string,
        context,
        max_attributes,
        max_errors,
        max_tree_depth,
        parse_noscript_content_as_text,
      )
    end
  end
end
