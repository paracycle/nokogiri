# frozen_string_literal: true

require "pathname"

module Nokogiri
  module HTML4
    class Document < Nokogiri::XML::Document
      class << self
        def new(*args, &block)
          uri = args[0]
          external_id = args[1]

          doc = allocate
          doc._init_document("1.0", XML::Node::HTML_DOCUMENT_NODE)

          if uri.nil? && external_id.nil?
            dtd = XML::DTD._fast_new(
              doc,
              "html",
              Pure::Html4Parser::DEFAULT_DTD_EXTERNAL_ID,
              Pure::Html4Parser::DEFAULT_DTD_SYSTEM_ID,
            )
            doc._internal_subset = dtd
            doc._append_child_fast(dtd)
          else
            dtd = XML::DTD._fast_new(
              doc,
              "html",
              external_id ? external_id.to_s : nil,
              uri ? uri.to_s : nil,
            )
            doc._internal_subset = dtd
            doc._append_child_fast(dtd)
          end

          doc.send(:initialize, *args)
          doc.decorate(dtd) if doc._has_decorators?
          yield doc if block_given?
          doc
        end

        def parse(
          input,
          url_ = nil, encoding_ = nil, options_ = XML::ParseOptions::DEFAULT_HTML,
          url: url_, encoding: encoding_, options: options_
        )
          if block_given?
            options = Nokogiri::XML::ParseOptions.new(options) if Integer === options
            yield options
          end
          opts_int = Integer === options ? options : options.to_i

          url ||= input.respond_to?(:path) ? input.path : nil

          if input.respond_to?(:encoding)
            unless input.encoding == Encoding::ASCII_8BIT
              encoding ||= input.encoding.name
            end
          end

          if input.respond_to?(:read)
            if input.is_a?(Pathname)
              input = input.expand_path.open
              url ||= input.path
            end

            unless encoding
              input = EncodingReader.new(input)
              begin
                return read_io(input, url, encoding, opts_int)
              rescue EncodingReader::EncodingFound => e
                encoding = e.found_encoding
              end
            end
            return read_io(input, url, encoding, opts_int)
          end

          if input.nil? || input.empty?
            return encoding ? new.tap { |i| i.encoding = encoding } : new
          end

          encoding ||= EncodingReader.detect_encoding(input)

          read_memory(input, url, encoding, opts_int)
        end

        def read_memory(string, url, encoding, options)
          unless string.is_a?(String)
            raise TypeError, "no implicit conversion of #{string.class} into String" unless string.respond_to?(:to_str)
            string = string.to_str
          end
          Pure::Html4Parser.parse(string, url, encoding, options.to_i, self)
        end

        def read_io(io, url, encoding, options)
          raise TypeError, "io must respond to #read" unless io.respond_to?(:read)

          chunks = []
          arity = io.method(:read).arity
          if arity == 0
            data = io.read
            chunks << data if data && !data.empty?
          else
            while true
              chunk = io.read(4096)
              break if chunk.nil? || chunk.empty?
              chunks << chunk
            end
          end
          content = chunks.empty? ? "" : chunks.join
          Pure::Html4Parser.parse(content, url, encoding, options.to_i, self)
        end
      end

      def _init_document(version = "1.0", _node_type = HTML_DOCUMENT_NODE)
        super(version, HTML_DOCUMENT_NODE)
      end

      def xpath_doctype
        Nokogiri::CSS::XPathVisitor::DoctypeConfig::HTML4
      end

      def type
        @node_type
      end

      def meta_encoding
        if (meta = _find_meta_charset)
          meta["charset"]
        elsif (meta = meta_content_type)
          meta["content"][/charset\s*=\s*([\w-]+)/i, 1]
        end
      end

      def meta_encoding=(encoding)
        if (meta = meta_content_type)
          meta["content"] = format("text/html; charset=%s", encoding)
          encoding
        elsif (meta = _find_meta_charset)
          meta["charset"] = encoding
        else
          meta = XML::Node.new("meta", self)
          if (dtd = internal_subset) && dtd.html5_dtd?
            meta["charset"] = encoding
          else
            meta["http-equiv"] = "Content-Type"
            meta["content"] = format("text/html; charset=%s", encoding)
          end

          if (head = _find_first_element("head"))
            head.prepend_child(meta)
          else
            set_metadata_element(meta)
          end
          encoding
        end
      end

      def title
        (t = _find_first_element("title")) && t.inner_text
      end

      def title=(text)
        tnode = XML::Text.new(text, self)
        if (t = _find_first_element("title"))
          t.children = tnode
          return text
        end

        t = XML::Node.new("title", self) << tnode
        if (head = _find_first_element("head"))
          head << t
        elsif (meta = _find_meta_charset || meta_content_type)
          meta.add_next_sibling(t)
        else
          set_metadata_element(t)
        end
      end

      def serialize(*args, &block)
        if args.empty? && !block
          return super(save_with: XML::Node::SaveOptions::DEFAULT_HTML)
        end

        if args.first.is_a?(Hash)
          opts = args.first.dup
          opts[:save_with] ||= XML::Node::SaveOptions::DEFAULT_HTML
          super(opts, &block)
        else
          enc = args[0]
          save_with = args[1] || XML::Node::SaveOptions::DEFAULT_HTML
          super(enc, save_with, &block)
        end
      end

      def to_xml(options = nil)
        if options.nil?
          super(nil)
        else
          opts = options.dup
          opts[:save_with] ||= XML::Node::SaveOptions::DEFAULT_XML
          XML::Node.instance_method(:serialize).bind_call(self, opts)
        end
      end

      def write_to(io, *options, &block)
        if options.first.is_a?(Hash)
          opts = options.first.dup
          opts[:save_with] ||= XML::Node::SaveOptions::DEFAULT_HTML
          super(io, opts, &block)
        elsif options.empty?
          super(io, save_with: XML::Node::SaveOptions::DEFAULT_HTML, &block)
        else
          enc = options[0]
          save_with = options[1] || XML::Node::SaveOptions::DEFAULT_HTML
          super(io, encoding: enc, save_with: save_with, &block)
        end
      end

      def fragment(tags = nil)
        DocumentFragment.new(self, tags, root)
      end

      private

      def meta_content_type
        cur = @first_child
        while cur
          if cur._node_type == ELEMENT_NODE && cur._name == "meta"
            he = cur["http-equiv"]
            if he && /\AContent-Type\z/i.match?(he) && !cur["content"].nil?
              return cur
            end
          end

          if (child = cur._first_child)
            cur = child
          else
            while true
              break if cur.equal?(self)
              if (sib = cur._next_sibling)
                cur = sib
                break
              end
              cur = cur._parent
              return nil if cur.nil? || cur.equal?(self)
            end
          end
        end
        nil
      end

      def _find_meta_charset
        cur = @first_child
        while cur
          if cur._node_type == ELEMENT_NODE && cur._name == "meta" && cur.key?("charset")
            return cur
          end

          if (child = cur._first_child)
            cur = child
          else
            while true
              break if cur.equal?(self)
              if (sib = cur._next_sibling)
                cur = sib
                break
              end
              cur = cur._parent
              return nil if cur.nil? || cur.equal?(self)
            end
          end
        end
        nil
      end

      def _find_first_element(tag_name)
        cur = @first_child
        while cur
          if cur._node_type == ELEMENT_NODE && cur._name == tag_name
            return cur
          end

          if (child = cur._first_child)
            cur = child
          else
            while true
              break if cur.equal?(self)
              if (sib = cur._next_sibling)
                cur = sib
                break
              end
              cur = cur._parent
              return nil if cur.nil? || cur.equal?(self)
            end
          end
        end
        nil
      end

      def set_metadata_element(element)
        if (head = _find_first_element("head"))
          head << element
        elsif (html = _find_first_element("html"))
          head = html.prepend_child(XML::Node.new("head", self))
          head.prepend_child(element)
        elsif (first = children.find { |node| node.is_a?(XML::Element) || node.is_a?(XML::Text) })
          first.add_previous_sibling(element)
        else
          html = add_child(XML::Node.new("html", self))
          head = html.add_child(XML::Node.new("head", self))
          head.prepend_child(element)
        end
      end
    end
  end
end
