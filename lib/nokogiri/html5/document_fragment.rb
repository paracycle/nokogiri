# frozen_string_literal: true

require_relative "../html4"

module Nokogiri
  module HTML5
    class DocumentFragment < Nokogiri::HTML4::DocumentFragment
      class << self
        def parse(input, encoding_ = nil, positional_options_hash = nil, encoding: encoding_, **options)
          unless positional_options_hash.nil? || positional_options_hash.empty?
            options.merge!(positional_options_hash)
          end

          context = options.delete(:context)
          document = HTML5::Document.new
          document.encoding = "UTF-8"
          input = HTML5.read_and_encode(input, encoding)
          new(document, input, context, options)
        end
      end

      attr_accessor :document, :errors
      attr_reader :quirks_mode

      def _init_fragment(document)
        super(document)
        @quirks_mode = nil
        @errors = []
        self
      end

      def _quirks_mode=(value)
        @quirks_mode = value
      end

      def initialize(doc, input = nil, context_ = nil, positional_options_hash = nil, context: context_, **options)
        unless positional_options_hash.nil? || positional_options_hash.empty?
          options.merge!(positional_options_hash)
        end

        @document = doc
        @errors = []
        return self unless input

        input = Nokogiri::HTML5.read_and_encode(input, nil)
        context = options.delete(:context) if options.key?(:context)
        options[:max_attributes] ||= Nokogiri::Gumbo::DEFAULT_MAX_ATTRIBUTES
        options[:max_errors] ||= options.delete(:max_parse_errors) || Nokogiri::Gumbo::DEFAULT_MAX_ERRORS
        options[:max_tree_depth] ||= Nokogiri::Gumbo::DEFAULT_MAX_TREE_DEPTH
        noscript_content_as_text = options[:parse_noscript_content_as_text] = noscript_parsing_mode(doc, options)

        Nokogiri::Gumbo.fragment(self, input, context, **options)
        doc.parse_noscript_content_as_text = noscript_content_as_text if doc.parse_noscript_content_as_text.nil?
        self
      end

      def serialize(options = {}, &block)
        XML::Node.instance_method(:serialize).bind_call(self, options, &block)
      end

      def xpath(*args)
        paths, handler, ns, binds = extract_params(args)
        xpath_internal(self, paths, handler, ns, binds)
      end

      def extract_params(params)
        handler = params.find do |param|
          ![Hash, String, Symbol].include?(param.class)
        end
        params -= [handler] if handler

        hashes = []
        while Hash === params.last || params.last.nil?
          hashes << params.pop
          break if params.empty?
        end
        ns, binds = hashes.reverse

        ns ||= begin
          ns = {}
          children.each { |child| ns.merge!(child.namespaces) }
          ns
        end

        [params, handler, ns, binds]
      end

      private

      def noscript_parsing_mode(doc, options)
        doc_mode = doc.parse_noscript_content_as_text
        mode = options.fetch(:parse_noscript_content_as_text, doc_mode) ? true : false

        if !doc_mode.nil? && mode != doc_mode
          raise ArgumentError,
            "parse_noscript_content_as_text: #{mode} does not match the document's value #{doc_mode}"
        end

        mode
      end
    end
  end
end
