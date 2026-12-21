# frozen_string_literal: true

require "pathname"

module Nokogiri
  module XML
    class Document < Nokogiri::XML::Node
      NCNAME_START_CHAR = "A-Za-z_"
      NCNAME_CHAR       = (NCNAME_START_CHAR + "\\-\\.0-9").freeze
      NCNAME_RE         = /^xmlns(?::([#{NCNAME_START_CHAR}][#{NCNAME_CHAR}]*))?$/

      IMPLIED_XPATH_CONTEXTS = ["//"].freeze # :nodoc:

      class << self
        def new(*args, &block)
          version = args.first ? args.first.to_s : "1.0"
          doc = allocate
          doc._init_document(version)
          doc.send(:initialize, *args)
          yield doc if block_given?
          doc
        end

        def parse(
          string_or_io,
          url_ = nil, encoding_ = nil, options_ = XML::ParseOptions::DEFAULT_XML,
          url: url_, encoding: encoding_, options: options_
        )
          # Ultra-fast zero-overhead path for the 99% case: exact String input, exact Integer options, no block
          if !block_given? && string_or_io.class.equal?(String) && options.class.equal?(Integer)
            url ||= string_or_io.path if string_or_io.respond_to?(:path)
            if string_or_io.empty?
              if (options & XML::ParseOptions::RECOVER) == 0
                raise Nokogiri::XML::SyntaxError, "Empty document"
              else
                doc = new
                doc.encoding = encoding if encoding
                return doc
              end
            end
            doc = read_memory(string_or_io, url, encoding, options)
            doc.do_xinclude(XML::ParseOptions.new(options), safe_copy: false) if (options & XML::ParseOptions::XINCLUDE) != 0
            return doc
          end

          options = Nokogiri::XML::ParseOptions.new(options) if Integer === options
          yield options if block_given?

          url ||= string_or_io.respond_to?(:path) ? string_or_io.path : nil

          if empty_doc?(string_or_io)
            if options.strict?
              raise Nokogiri::XML::SyntaxError, "Empty document"
            else
              doc = new
              doc.encoding = encoding if encoding
              return doc
            end
          end

          doc = if string_or_io.respond_to?(:read)
            if string_or_io.is_a?(Pathname)
              string_or_io = string_or_io.expand_path.open
              url ||= string_or_io.path
            end

            read_io(string_or_io, url, encoding, options.to_i)
          else
            read_memory(string_or_io, url, encoding, options.to_i)
          end

          doc.do_xinclude(options, safe_copy: false) if options.xinclude?
          doc
        end

        def read_memory(string, url, encoding, options)
          unless string.is_a?(String)
            raise TypeError, "no implicit conversion of #{string.class} into String" unless string.respond_to?(:to_str)
            string = string.to_str
          end
          Pure::XmlParser.parse(string, url, encoding, options, self)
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
          Pure::XmlParser.parse(content, url, encoding, options, self)
        end

        private

        def empty_doc?(string_or_io)
          string_or_io.nil? ||
            (string_or_io.respond_to?(:empty?) && string_or_io.empty?) ||
            (string_or_io.respond_to?(:eof?) && string_or_io.eof?)
        end
      end

      attr_accessor :errors
      attr_accessor :namespace_inheritance
      attr_reader   :version
      attr_reader   :url

      def _init_document(version = "1.0", node_type = DOCUMENT_NODE)
        _init_node(self, node_type, "document", nil, 0)
        @version               = version
        @encoding              = nil
        @standalone            = nil
        @url                   = nil
        @errors                = []
        @decorators            = nil
        @namespace_inheritance = false
        @internal_subset       = nil
        @external_subset       = nil
        @xml_namespace         = nil
        @entities              = nil
        @node_cache            = []
        @attr_raw_values       = nil
        @source_bytesize       = 0
        @has_ctrl_attr         = (node_type == HTML_DOCUMENT_NODE)
        self
      end

      def initialize(*_args)
        # Shape already initialized by _init_document
      end

      def _version=(v); @version = v; end
      def _standalone; @standalone; end
      def _standalone=(v); @standalone = v; end
      def _url=(v); @url = v; end
      def _encoding; @encoding; end
      def _encoding=(v)
        if v && v.encoding != Encoding::UTF_8
          v = (v.encoding == Encoding::US_ASCII || v.encoding == Encoding::ASCII_8BIT) ? v.dup.force_encoding(Encoding::UTF_8) : v.encode(Encoding::UTF_8)
        end
        @encoding = v
      end
      def _internal_subset=(v); @internal_subset = v; end
      def _external_subset=(v); @external_subset = v; end
      def _source_bytesize; @source_bytesize; end
      def _source_bytesize=(v); @source_bytesize = v; end
      def _has_decorators?; !@decorators.nil?; end
      def _has_attr_raw_values?; !@attr_raw_values.nil? && !@attr_raw_values.empty?; end
      attr_reader :has_ctrl_attr
      alias_method :_has_ctrl_attr?, :has_ctrl_attr
      remove_method :has_ctrl_attr
      def _mark_has_ctrl_attr; @has_ctrl_attr = true; end

      def _pin_node_in_cache(node)
        cache = @node_cache
        cache << node unless cache.any? { |n| n.equal?(node) }
      end

      def _has_wrapped_blank_nodes?
        @node_cache.any? { |n| n.is_a?(Node) && n.blank? }
      end

      def _set_attr_raw_value(elem, name, ns_href, raw)
        map = (@attr_raw_values ||= {}.compare_by_identity)
        list = (map[elem] ||= [])
        list << name << ns_href << raw
      end

      def _get_attr_raw_value(elem, name, ns)
        map = @attr_raw_values
        return nil unless map
        list = map[elem]
        return nil unless list
        href = ns ? ns.href : nil
        i = 0
        len = list.length
        while i < len
          return list[i + 2] if list[i] == name && list[i + 1] == href
          i += 3
        end
        nil
      end

      def _clear_attr_raw_value(elem, name, ns)
        map = @attr_raw_values
        return unless map
        list = map[elem]
        return unless list
        href = ns ? ns.href : nil
        i = 0
        len = list.length
        while i < len
          if list[i] == name && list[i + 1] == href
            list.slice!(i, 3)
            map.delete(elem) if list.empty?
            return
          end
          i += 3
        end
      end

      def _xml_namespace
        @xml_namespace ||= Namespace.new(self, "xml", XML_NS_URI)
      end

      def _entities
        @entities
      end

      def _set_entity(name, decl)
        (@entities ||= {})[name] = decl
      end

      def _on_child_unlinked(child)
        @internal_subset = nil if child.equal?(@internal_subset)
        @external_subset = nil if child.equal?(@external_subset)
      end

      def encoding
        @encoding
      end

      def encoding=(enc)
        raise RuntimeError, "Uninitialized #{self.class} struct (null data pointer)" if @document.nil?
        unless enc.nil? || enc.is_a?(String)
          unless enc.respond_to?(:to_str)
            raise TypeError, "no implicit conversion of #{enc.class} into String"
          end
          enc = enc.to_str
        end
        if enc && enc.encoding != Encoding::UTF_8
          enc = (enc.encoding == Encoding::US_ASCII || enc.encoding == Encoding::ASCII_8BIT) ? enc.dup.force_encoding(Encoding::UTF_8) : enc.encode(Encoding::UTF_8)
        end
        @encoding = enc
      end

      def name
        "document"
      end

      def document
        self
      end

      def root
        c = @first_child
        while c
          return c if c._node_type == ELEMENT_NODE
          c = c._next_sibling
        end
        nil
      end

      def root=(node)
        old_root = root
        if node.nil?
          old_root&.unlink
          return nil
        end

        unless node.is_a?(Node)
          raise ArgumentError, "expected Nokogiri::XML::Node but received #{node.class}"
        end
        unless node._node_type == ELEMENT_NODE
          raise TypeError, "root must be a Nokogiri::XML::Element"
        end

        return node if node.equal?(old_root)

        node.unlink if node._parent
        node._adopt_into_document(self) unless node._document.equal?(self)

        if old_root
          prv = old_root._prev_sibling
          nxt = old_root._next_sibling
          old_root._parent = nil
          old_root._prev_sibling = nil
          old_root._next_sibling = nil

          node._parent = self
          node._prev_sibling = prv
          node._next_sibling = nxt
          if prv
            prv._next_sibling = node
          else
            @first_child = node
          end
          if nxt
            nxt._prev_sibling = node
          else
            @last_child = node
          end
        else
          _append_child_fast(node)
        end
        _reconcile_namespaces_on_attach(node)
        node
      end

      def internal_subset
        @internal_subset
      end

      def external_subset
        @external_subset
      end

      def create_internal_subset(name, external_id, system_id)
        if @internal_subset
          raise RuntimeError, "Document already has an internal subset"
        end
        dtd = DTD._fast_new(self, name.to_s, external_id, system_id)
        decorate(dtd) if @decorators
        @internal_subset = dtd
        # Insert DTD before root element if one exists, otherwise append
        if (r = root)
          r.__send__(:add_previous_sibling_node, dtd)
        else
          _append_child_fast(dtd)
        end
        dtd
      end

      def create_external_subset(name, external_id, system_id)
        if @external_subset
          raise RuntimeError, "Document already has an external subset"
        end
        dtd = DTD._fast_new(self, name.to_s, external_id, system_id)
        decorate(dtd) if @decorators
        @external_subset = dtd
        dtd
      end

      def create_entity(name, type = EntityDecl::INTERNAL_GENERAL, external_id = nil, system_id = nil, content = nil)
        decl = EntityDecl._fast_new(self, name.to_s, type, external_id, system_id, content)
        decorate(decl) if @decorators
        _set_entity(name.to_s, decl)
        if @internal_subset
          @internal_subset._register_entity(decl)
          @internal_subset._append_child_fast(decl)
        end
        decl
      end

      def dup(level = 1)
        Object.instance_method(:dup).bind_call(self).initialize_copy_with_args(self, level)
      end

      def clone(level = 1)
        Object.instance_method(:clone).bind_call(self).initialize_copy_with_args(self, level)
      end

      def create_element(name, *contents_or_attrs, &block)
        elm = Nokogiri::XML::Element.new(name, self, &block)
        contents_or_attrs.each do |arg|
          case arg
          when Hash
            arg.each do |k, v|
              key = k.to_s
              if key =~ NCNAME_RE
                ns_name = Regexp.last_match(1)
                elm.add_namespace_definition(ns_name, v)
              else
                elm[key] = v.to_s
              end
            end
          else
            elm.content = arg
          end
        end
        if (colon = elm._name.byteindex(":"))
          prefix = elm._name.byteslice(0, colon)
          local = elm._name.byteslice(colon + 1, elm._name.bytesize - colon - 1)
          ns = elm._lookup_namespace(prefix) || root&._lookup_namespace(prefix)
          if ns
            elm._name = local
            elm._namespace = ns
          end
        elsif (ns = elm.namespace_definitions.find { |n| n.prefix.nil? || n.prefix == "" })
          elm.namespace = ns
        end
        elm
      end

      def create_text_node(string, &block)
        Nokogiri::XML::Text.new(string.to_s, self, &block)
      end

      def create_cdata(string, &block)
        Nokogiri::XML::CDATA.new(self, string.to_s, &block)
      end

      def create_comment(string, &block)
        Nokogiri::XML::Comment.new(self, string.to_s, &block)
      end

      def collect_namespaces
        hash = {}
        cur = @first_child
        while cur
          if cur._node_type == ELEMENT_NODE
            if (defs = cur._ns_defs)
              i = 0
              len = defs.length
              while i < len
                ns = defs[i]
                if ns.prefix != "xml"
                  key = ns.prefix ? "xmlns:#{ns.prefix}" : "xmlns"
                  hash[key] = ns.href
                end
                i += 1
              end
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
              return hash if cur.nil? || cur.equal?(self)
            end
          end
        end
        hash
      end

      def remove_namespaces!
        cur = @first_child
        while cur
          if cur._node_type == ELEMENT_NODE
            cur._namespace = nil
            cur._ns_defs = nil
            if (attrs = cur._attrs)
              i = 0
              len = attrs.length
              while i < len
                attrs[i + 2] = nil
                if (aobj = attrs[i + 3])
                  aobj._namespace = nil
                end
                i += 4
              end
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
              return self if cur.nil? || cur.equal?(self)
            end
          end
        end
        self
      end

      def decorators(key)
        @decorators ||= {}
        @decorators[key] ||= []
      end

      def validate
        return nil unless @internal_subset

        @internal_subset.validate(self)
      end

      def slop!
        unless decorators(XML::Node).include?(Nokogiri::Decorators::Slop)
          decorators(XML::Node) << Nokogiri::Decorators::Slop
          decorate!
        end
        self
      end

      def decorate!
        traverse { |n| decorate(n) }
        self
      end

      def _decorate_children
        return self unless @decorators

        c = @first_child
        while c
          c.traverse { |n| decorate(n) }
          c = c._next_sibling
        end
        self
      end

      def decorate(node)
        return unless @decorators

        @decorators.each do |klass, list|
          next unless node.is_a?(klass)

          list.each { |mod| node.extend(mod) }
        end
      end

      alias_method :to_xml, :serialize

      def canonicalize(mode = XML::XML_C14N_1_0, inclusive_namespaces = nil, with_comments = false, &block)
        Pure::C14N.canonicalize(self, mode, inclusive_namespaces, with_comments, &block)
      end

      def namespaces
        r = root
        r ? r.namespaces : {}
      end

      def xpath_doctype
        Nokogiri::CSS::XPathVisitor::DoctypeConfig::XML
      end

      def fragment(tags = nil)
        DocumentFragment.new(self, tags, root)
      end

      def add_child(node_or_tags)
        r = root
        if r && r.name != "nokogiri_text_wrapper" &&
            !(node_or_tags.respond_to?(:comment?) && (node_or_tags.comment? || node_or_tags.processing_instruction?))
          raise "A document may not have multiple root nodes."
        end

        node_or_tags = coerce(node_or_tags)
        if node_or_tags.is_a?(XML::NodeSet)
          raise "A document may not have multiple root nodes." if node_or_tags.size > 1

          super(node_or_tags.first)
        else
          super
        end
      end
      alias_method :<<, :add_child

      def deconstruct_keys(_keys)
        { root: root }
      end

      undef_method :swap, :parent, :namespace, :default_namespace=
      undef_method :add_namespace_definition, :attributes
      undef_method :namespace_definitions, :line, :add_namespace
      undef_method :line= if method_defined?(:line=)

      protected

      def initialize_copy_with_args(orig, level)
        unless orig.is_a?(Document)
          raise TypeError, "expected Nokogiri::XML::Document, got #{orig.class}"
        end

        _init_document(orig.version ? orig.version.dup : "1.0", orig._node_type)
        @encoding = orig.encoding ? orig.encoding.dup : nil
        @standalone = orig._standalone ? orig._standalone.dup : nil
        @url = orig.url ? orig.url.dup : nil
        @errors = orig.errors.dup
        @namespace_inheritance = orig.namespace_inheritance
        @source_bytesize = orig._source_bytesize
        @has_ctrl_attr = orig._has_ctrl_attr?
        if (orig_decs = orig.instance_variable_get(:@decorators))
          orig_decs.each do |k, list|
            decorators(k).concat(list)
          end
        end

        if level != 0
          ns_map = {}.compare_by_identity
          has_dec = _has_decorators?
          c = orig._first_child
          while c
            child_copy = if c._node_type == DTD_NODE
              c._copy_node(level, self, :dup, ns_map)
            else
              c._copy_node_fast(level, self, ns_map, has_dec)
            end
            _append_child_fast(child_copy)
            @internal_subset = child_copy if c.equal?(orig.internal_subset)
            c = c._next_sibling
          end
          if orig.external_subset
            @external_subset = orig.external_subset._copy_node(level, self, :dup, ns_map)
          end
        end
        self
      end

      private

      def _encode_serialized_output(out, encoding)
        if encoding == Encoding::UTF_16
          encoded = out.encode(Encoding::UTF_16LE, fallback: ->(ch) { "&##{ch.ord};" })
          return ("\xFF\xFE".b << encoded.b).force_encoding(Encoding::UTF_16)
        end
        super
      end

      def inspect_attributes
        [:name, :children]
      end
    end
  end
end
