# frozen_string_literal: true

require "stringio"

module Nokogiri
  module XML
    class Node
      include Nokogiri::XML::PP::Node
      include Nokogiri::XML::Searchable
      include Nokogiri::ClassResolver
      include Enumerable

      ELEMENT_NODE       = 1
      ATTRIBUTE_NODE     = 2
      TEXT_NODE          = 3
      CDATA_SECTION_NODE = 4
      ENTITY_REF_NODE    = 5
      ENTITY_NODE        = 6
      PI_NODE            = 7
      COMMENT_NODE       = 8
      DOCUMENT_NODE      = 9
      DOCUMENT_TYPE_NODE = 10
      DOCUMENT_FRAG_NODE = 11
      NOTATION_NODE      = 12
      HTML_DOCUMENT_NODE = 13
      DTD_NODE           = 14
      ELEMENT_DECL       = 15
      ATTRIBUTE_DECL     = 16
      ENTITY_DECL        = 17
      NAMESPACE_DECL     = 18
      XINCLUDE_START     = 19
      XINCLUDE_END       = 20
      DOCB_DOCUMENT_NODE = 21

      XML_NS_URI = "http://www.w3.org/XML/1998/namespace"

      IMPLIED_XPATH_CONTEXTS = [".//"].freeze # :nodoc:
      DECONSTRUCT_KEYS = [:name, :attributes, :children, :namespace, :content, :elements, :inner_html].freeze # :nodoc:
      DECONSTRUCT_METHODS = { attributes: :attribute_nodes }.freeze # :nodoc:

      # Shape-stable initialization of ALL 13 core instance variables in one fixed order.
      # Every Node subclass MUST call _init_node first so ZJIT maintains monomorphic shapes.
      def _init_node(doc, node_type, name, content, line)
        @document     = doc
        @node_type    = node_type
        @name         = name
        @parent       = nil
        @first_child  = nil
        @last_child   = nil
        @prev_sibling = nil
        @next_sibling = nil
        @content      = content
        @attrs        = nil
        @namespace    = nil
        @ns_defs      = nil
        @line         = line
        self
      end

      # Fast internal accessors using VM_METHOD_TYPE_IVAR / VM_METHOD_TYPE_ATTRSET so ZJIT
      # compiles every read/write directly to an inline LoadField/StoreField with zero call frames.
      %i[document node_type name parent first_child last_child prev_sibling next_sibling content attrs namespace ns_defs line].each do |iv|
        attr_reader iv
        attr_writer iv
        alias_method :"_#{iv}", iv
        alias_method :"_#{iv}=", :"#{iv}="
        remove_method iv, :"#{iv}="
      end

      class << self
        def new(name, doc_or_node, *rest, &block)
          if doc_or_node.is_a?(Node) && !doc_or_node.is_a?(Document)
            warn("Passing a Node as the second parameter to Node.new is deprecated. Please pass a Document instead, or prefer an alternative constructor like Node#add_child. This will become an error in Nokogiri v1.17.0.", uplevel: 1, category: :deprecated)
          end
          doc = _extract_document(doc_or_node)
          node = equal?(Node) ? Element.allocate : allocate
          node._init_node(doc, Node::ELEMENT_NODE, name.to_s, nil, 0)
          node.send(:initialize, name, doc, *rest)
          doc.decorate(node) if doc._has_decorators?
          yield node if block_given?
          node
        end

        def _extract_document(doc_or_node)
          if doc_or_node.is_a?(Document)
            doc_or_node
          elsif doc_or_node.is_a?(Node)
            doc_or_node.document
          else
            raise ArgumentError, "Expected a Nokogiri::XML::Document or Nokogiri::XML::Node, got #{doc_or_node.class}"
          end
        end
      end

      def initialize(_name, _document, *_rest)
        # Hook for user subclasses
      end

      # Ultra-fast parser child append: monomorphic, zero allocations, zero coercion
      def _append_child_fast(child)
        child._parent = self
        last = @last_child
        if last
          last._next_sibling = child
          child._prev_sibling = last
          @last_child = child
        else
          @first_child = child
          @last_child = child
        end
        child
      end

      def data_ptr?
        true
      end

      def pointer_id
        object_id
      end

      alias_method :document, :_document
      alias_method :node_type, :_node_type
      alias_method :type, :_node_type
      alias_method :node_name, :_name
      alias_method :name, :_name

      def node_name=(string)
        @name = string.to_s
      end
      alias_method :name=, :node_name=

      alias_method :line, :_line

      def line=(num)
        unless num.is_a?(Integer)
          raise TypeError, "no implicit conversion of #{num.class} into Integer"
        end
        @line = num
      end

      alias_method :parent, :_parent

      def parent=(parent_node)
        parent_node.add_child(self)
      end

      alias_method :child, :_first_child
      alias_method :first_child, :_first_child
      alias_method :last_child, :_last_child
      alias_method :next_sibling, :_next_sibling
      alias_method :next, :_next_sibling
      alias_method :previous_sibling, :_prev_sibling
      alias_method :previous, :_prev_sibling

      def first_element_child
        c = @first_child
        while c
          return c if c._node_type == ELEMENT_NODE
          c = c._next_sibling
        end
        nil
      end

      def last_element_child
        c = @last_child
        while c
          return c if c._node_type == ELEMENT_NODE
          c = c._prev_sibling
        end
        nil
      end

      def next_element
        c = @next_sibling
        while c
          return c if c._node_type == ELEMENT_NODE
          c = c._next_sibling
        end
        nil
      end

      def previous_element
        c = @prev_sibling
        while c
          return c if c._node_type == ELEMENT_NODE
          c = c._prev_sibling
        end
        nil
      end

      def children
        arr = []
        c = @first_child
        doc = @document
        while c
          arr << c
          doc._pin_node_in_cache(c) if c._node_type == TEXT_NODE && doc && c.blank?
          c = c._next_sibling
        end
        NodeSet._from_array(doc, arr)
      end

      def element_children
        arr = []
        c = @first_child
        while c
          arr << c if c._node_type == ELEMENT_NODE
          c = c._next_sibling
        end
        NodeSet._from_array(@document, arr)
      end
      alias_method :elements, :element_children

      def ancestors(selector = nil)
        return NodeSet.new(@document) unless respond_to?(:parent)

        p = @parent
        return NodeSet.new(@document) unless p

        parents = []
        while p
          parents << p
          break unless p.respond_to?(:parent)
          p = p._parent
        end

        return NodeSet._from_array(@document, parents) unless selector

        root_ancestor = parents.last
        search_results = root_ancestor.search(selector)
        NodeSet._from_array(@document, parents.find_all { |anc| search_results.include?(anc) })
      end

      # Zero-allocation iterative post-order traversal matching upstream semantics
      def traverse
        return to_enum(:traverse) unless block_given?

        child = @first_child
        unless child
          yield self
          return self
        end

        cur = child
        while true
          kc = cur.class
          if XML::Text.equal?(kc)
            nxt = cur._next_sibling
            par = cur._parent
            yield cur
            if nxt
              cur = nxt
              next
            end
          elsif XML::Element.equal?(kc)
            c = cur._first_child
            if c
              cur = c
              next
            end
            nxt = cur._next_sibling
            par = cur._parent
            yield cur
            if nxt
              cur = nxt
              next
            end
          else
            c = cur._first_child
            if c
              cur = c
              next
            end
            nxt = cur._next_sibling
            par = cur._parent
            yield cur
            if nxt
              cur = nxt
              next
            end
          end

          # Walk up ancestors yielding each completed parent
          cur = par
          while cur
            if cur.equal?(self)
              yield self
              return self
            end
            kc = cur.class
            if XML::Element.equal?(kc)
              nxt = cur._next_sibling
              par = cur._parent
            else
              nxt = cur._next_sibling
              par = cur._parent
            end
            yield cur
            if nxt
              cur = nxt
              break
            end
            cur = par
          end
          return self unless cur
        end
      end

      def accept(visitor)
        visitor.visit(self)
      end

      # Node type predicates (monomorphic integer == checks)
      def element?
        @node_type == ELEMENT_NODE
      end
      alias_method :elem?, :element?

      def text?
        @node_type == TEXT_NODE
      end

      def cdata?
        @node_type == CDATA_SECTION_NODE
      end

      def comment?
        @node_type == COMMENT_NODE
      end

      def processing_instruction?
        @node_type == PI_NODE
      end

      def xml?
        @node_type == DOCUMENT_NODE
      end

      def html?
        @node_type == HTML_DOCUMENT_NODE
      end

      def document?
        @node_type == DOCUMENT_NODE || @node_type == HTML_DOCUMENT_NODE || is_a?(XML::Document)
      end

      def fragment?
        @node_type == DOCUMENT_FRAG_NODE
      end

      def read_only?
        t = @node_type
        t == NOTATION_NODE || t == ENTITY_NODE || t == ENTITY_DECL
      end

      def blank?
        t = @node_type
        if t == TEXT_NODE || t == CDATA_SECTION_NODE
          s = @content
          return true if s.nil? || s.empty?
          i = 0
          len = s.bytesize
          while i < len
            b = s.getbyte(i)
            return false unless b == 32 || b == 9 || b == 10 || b == 13
            i += 1
          end
          true
        else
          false
        end
      end

      def description
        return nil if @document.xml?
        HTML4::ElementDescription[name]
      end

      def decorate!
        @document.decorate(self) if @document
      end

      # Content extraction: 0-alloc fast path for leaf nodes and single-text-child elements
      def content
        t = @node_type
        if t == TEXT_NODE || t == CDATA_SECTION_NODE || t == COMMENT_NODE || t == PI_NODE || t == ATTRIBUTE_NODE
          c = @content
          c ? (c.frozen? ? +c : c) : +""
        elsif t == ENTITY_REF_NODE
          c = @content
          c ? (c.frozen? ? +c : c) : +""
        else
          fc = @first_child
          return +"" unless fc

          if fc.equal?(@last_child)
            ft = fc._node_type
            if ft == TEXT_NODE || ft == CDATA_SECTION_NODE
              c = fc._content
              return c ? (c.frozen? ? +c : c) : +""
            end
          end

          _extract_subtree_content
        end
      end
      alias_method :inner_text, :content
      alias_method :text, :content
      alias_method :to_str, :content

      def content=(string)
        str = string.to_s
        t = @node_type
        if t == TEXT_NODE || t == CDATA_SECTION_NODE
          @content = str
        elsif t == COMMENT_NODE || t == PI_NODE
          @content = Pure::Serializer.escape_text(str)
        elsif t == ATTRIBUTE_NODE
          @content = str
          _sync_attr_to_parent
        elsif t == DTD_NODE || t == ENTITY_DECL || t == ELEMENT_DECL || t == ATTRIBUTE_DECL || t == ENTITY_REF_NODE
          _unlink_all_children if t == DTD_NODE
        else
          _unlink_all_children
          unless str.empty?
            txt = Text._fast_new(@document, str, 0)
            @document.decorate(txt) if @document._has_decorators?
            _append_child_fast(txt)
          end
        end
        str
      end

      def native_content=(string)
        str = string.to_s
        t = @node_type
        if t == TEXT_NODE || t == CDATA_SECTION_NODE || t == COMMENT_NODE || t == PI_NODE
          @content = str
        elsif t == ATTRIBUTE_NODE
          @content = _decode_entities_basic(str)
          _sync_attr_to_parent
        else
          # Remove existing children and replace with decoded text/entity children
          _unlink_all_children
          unless str.empty?
            decoded = _decode_entities_basic(str)
            txt = Text._fast_new(@document, decoded, 0)
            @document.decorate(txt) if @document._has_decorators?
            _append_child_fast(txt)
          end
        end
        str
      end

      def encode_special_chars(string)
        str = string.to_s
        Pure::Serializer.encode_special_chars(str)
      end

      # Language attribute (xml:lang)
      def lang
        cur = self
        while cur && cur._node_type == ELEMENT_NODE
          val = cur._get_attr_with_ns_raw("lang", XML_NS_URI)
          return val unless val.nil?
          cur = cur._parent
        end
        nil
      end

      def lang=(value)
        if value.nil?
          attr = attribute_with_ns("lang", XML_NS_URI)
          attr&.unlink
          return nil
        end
        xml_ns = @document._xml_namespace
        _set_attr_with_ns_raw("lang", value.to_s, xml_ns)
        value
      end

      # --- Duplication / Cloning ---

      def dup(level = 1, new_parent_doc = document)
        Object.instance_method(:dup).bind_call(self).initialize_copy_with_args(self, level, new_parent_doc)
      end

      def clone(level = 1, new_parent_doc = document)
        Object.instance_method(:clone).bind_call(self).initialize_copy_with_args(self, level, new_parent_doc)
      end

      # --- Tree Manipulation ---

      def unlink
        if @node_type == ATTRIBUTE_NODE
          p = @parent
          if p
            p._remove_attr_node(self)
            @parent = nil
          end
          return self
        end

        p = @parent
        if p
          prev_s = @prev_sibling
          next_s = @next_sibling
          if prev_s
            prev_s._next_sibling = next_s
          else
            p._first_child = next_s
          end
          if next_s
            next_s._prev_sibling = prev_s
          else
            p._last_child = prev_s
          end
          @parent = nil
          @prev_sibling = nil
          @next_sibling = nil
          p._on_child_unlinked(self) if p._node_type == DOCUMENT_NODE || p._node_type == HTML_DOCUMENT_NODE
        end
        self
      end
      alias_method :remove, :unlink

      def add_child(node_or_tags)
        node_or_tags = coerce(node_or_tags)
        if node_or_tags.is_a?(XML::NodeSet)
          node_or_tags.each { |n| add_child_node_and_reparent_attrs(n) }
        else
          add_child_node_and_reparent_attrs(node_or_tags)
        end
        node_or_tags
      end

      def <<(node_or_tags)
        add_child(node_or_tags)
        self
      end

      def prepend_child(node_or_tags)
        if (first = @first_child)
          if document? && !(node_or_tags.respond_to?(:comment?) && (node_or_tags.comment? || node_or_tags.processing_instruction?))
            raise "Document already has a root node"
          end

          first.__send__(:add_sibling, :previous, node_or_tags)
        else
          add_child(node_or_tags)
        end
      end

      def add_previous_sibling(node_or_tags)
        if @parent&.document? && !(node_or_tags.respond_to?(:comment?) && (node_or_tags.comment? || node_or_tags.processing_instruction?))
          raise ArgumentError, "A document may not have multiple root nodes."
        end

        add_sibling(:previous, node_or_tags)
      end
      alias_method :previous=, :add_previous_sibling

      def add_next_sibling(node_or_tags)
        if @parent&.document? && !(node_or_tags.respond_to?(:comment?) && (node_or_tags.comment? || node_or_tags.processing_instruction?))
          raise ArgumentError, "A document may not have multiple root nodes."
        end

        add_sibling(:next, node_or_tags)
      end
      alias_method :next=, :add_next_sibling

      def before(node_or_tags)
        add_previous_sibling(node_or_tags)
        self
      end

      def after(node_or_tags)
        add_next_sibling(node_or_tags)
        self
      end

      def children=(node_or_tags)
        node_or_tags = coerce(node_or_tags)
        children.unlink
        if node_or_tags.is_a?(XML::NodeSet)
          node_or_tags.each { |n| add_child_node_and_reparent_attrs(n) }
        else
          add_child_node_and_reparent_attrs(node_or_tags)
        end
      end

      def inner_html=(node_or_tags)
        self.children = node_or_tags
      end

      def replace(node_or_tags)
        raise("Cannot replace a node with no parent") unless @parent

        if text?
          replacee = Nokogiri::XML::Node.new("dummy", @document)
          add_previous_sibling_node(replacee)
          unlink
          return replacee.replace(node_or_tags)
        end

        node_or_tags = @parent.coerce(node_or_tags)

        if node_or_tags.is_a?(XML::NodeSet)
          node_or_tags.each { |n| add_previous_sibling(n) }
          unlink
        else
          replace_node(node_or_tags)
        end
        node_or_tags
      end

      def swap(node_or_tags)
        replace(node_or_tags)
        self
      end

      def wrap(node_or_tags)
        case node_or_tags
        when String
          context_node = @parent || @document
          new_parent = context_node.coerce(node_or_tags).first
          if new_parent.nil?
            raise "Failed to parse '#{node_or_tags}' in the context of a '#{context_node.name}' element"
          end
        when Node
          new_parent = node_or_tags.dup
        else
          raise ArgumentError, "Requires a String or Node argument, and cannot accept a #{node_or_tags.class}"
        end

        if @parent
          add_next_sibling(new_parent)
        else
          new_parent.unlink
        end
        new_parent.add_child(self)
        self
      end

      # --- Attributes (compact flat array: [name, value, ns, attr_obj, ...] stride 4) ---

      def [](name)
        get(name.to_s)
      end
      alias_method :get_attribute, :[]
      alias_method :attr, :[]

      def []=(name, value)
        set(name.to_s, value.to_s)
      end
      alias_method :set_attribute, :[]=

      def attribute(name)
        attrs = @attrs
        return nil unless attrs

        key = name.to_s
        len = attrs.length
        # First prefer exact non-namespaced match if present, otherwise first matching local name
        fallback_idx = -1
        i = 0
        while i < len
          if attrs[i] == key
            if attrs[i + 2].nil?
              return _materialize_attr(attrs, i)
            elsif fallback_idx < 0
              fallback_idx = i
            end
          end
          i += 4
        end
        fallback_idx >= 0 ? _materialize_attr(attrs, fallback_idx) : nil
      end

      def attribute_with_ns(name, namespace)
        attrs = @attrs
        return nil unless attrs

        key = name.to_s
        len = attrs.length
        i = 0
        while i < len
          if attrs[i] == key
            ns = attrs[i + 2]
            if namespace.nil?
              return _materialize_attr(attrs, i) if ns.nil?
            elsif ns && ns.href == namespace
              return _materialize_attr(attrs, i)
            end
          end
          i += 4
        end
        nil
      end

      def attribute_nodes
        attrs = @attrs
        return [] unless attrs

        len = attrs.length
        res = []
        i = 0
        while i < len
          res << _materialize_attr(attrs, i)
          i += 4
        end
        res
      end

      def attributes
        attrs = @attrs
        return {} unless attrs

        hash = {}
        len = attrs.length
        i = 0
        while i < len
          hash[attrs[i]] = _materialize_attr(attrs, i)
          i += 4
        end
        hash
      end

      def key?(name)
        attrs = @attrs
        return false unless attrs

        key = name.to_s
        len = attrs.length
        i = 0
        while i < len
          return true if attrs[i] == key
          i += 4
        end
        false
      end
      alias_method :has_attribute?, :key?

      def namespaced_key?(name, namespace)
        !attribute_with_ns(name, namespace).nil?
      end

      def keys
        attrs = @attrs
        return [] unless attrs

        res = []
        len = attrs.length
        i = 0
        while i < len
          res << attrs[i]
          i += 4
        end
        res
      end

      def values
        attrs = @attrs
        return [] unless attrs

        res = []
        len = attrs.length
        i = 0
        while i < len
          res << (attrs[i + 1] || "")
          i += 4
        end
        res
      end

      def value?(value)
        attrs = @attrs
        return false unless attrs

        len = attrs.length
        i = 1
        while i < len
          return true if (attrs[i] || "") == value
          i += 4
        end
        false
      end

      def each
        return to_enum(:each) unless block_given?

        attrs = @attrs
        return self unless attrs

        # Iterate over snapshot of names/values so deletion during iteration is safe
        i = 0
        len = attrs.length
        pairs = []
        while i < len
          pairs << [attrs[i], attrs[i + 1] || ""]
          i += 4
        end
        pairs.each { |pair| yield pair }
        self
      end

      def remove_attribute(name)
        attrs = @attrs
        return nil unless attrs

        key = name.to_s
        len = attrs.length
        # Match same logic as attributes[name] (last match or unnamespaced)
        found = -1
        i = 0
        while i < len
          if attrs[i] == key
            found = i
          end
          i += 4
        end
        return nil if found < 0

        attr_obj = _materialize_attr(attrs, found)
        attrs.slice!(found, 4)
        @attrs = nil if attrs.empty?
        attr_obj._parent = nil
        attr_obj
      end
      alias_method :delete, :remove_attribute

      # --- Keyword / CSS Class Attribute Helpers ---

      def classes
        kwattr_values("class")
      end

      def add_class(names)
        kwattr_add("class", names)
      end

      def append_class(names)
        kwattr_append("class", names)
      end

      def remove_class(names = nil)
        kwattr_remove("class", names)
      end

      def kwattr_values(attribute_name)
        keywordify(get_attribute(attribute_name) || [])
      end

      def kwattr_add(attribute_name, keywords)
        keywords = keywordify(keywords)
        current_kws = kwattr_values(attribute_name)
        new_kws = (current_kws + (keywords - current_kws)).join(" ")
        set_attribute(attribute_name, new_kws)
        self
      end

      def kwattr_append(attribute_name, keywords)
        keywords = keywordify(keywords)
        current_kws = kwattr_values(attribute_name)
        new_kws = (current_kws + keywords).join(" ")
        set_attribute(attribute_name, new_kws)
        self
      end

      def kwattr_remove(attribute_name, keywords)
        if keywords.nil?
          remove_attribute(attribute_name)
          return self
        end

        keywords = keywordify(keywords)
        current_kws = kwattr_values(attribute_name)
        new_kws = current_kws - keywords
        if new_kws.empty?
          remove_attribute(attribute_name)
        else
          set_attribute(attribute_name, new_kws.join(" "))
        end
        self
      end

      # --- Namespaces ---

      def namespace
        ns = @namespace
        @document._pin_node_in_cache(ns) if ns && @document
        ns
      end

      def namespace=(ns)
        if ns.nil?
          @namespace = nil
          _sync_attr_to_parent if @node_type == ATTRIBUTE_NODE
          return nil
        end

        unless Nokogiri::XML::Namespace === ns
          raise TypeError, "#{ns.class} can't be coerced into Nokogiri::XML::Namespace"
        end
        if ns.document != @document
          raise ArgumentError, "namespace must be declared on the same document"
        end

        if @node_type == ELEMENT_NODE
          # If prefix is not in scope on this node, add a namespace definition for it
          in_scope = _lookup_namespace(ns.prefix)
          if in_scope.nil? || in_scope.href != ns.href
            ns = add_namespace_definition(ns.prefix, ns.href)
          end
        end

        @namespace = ns
        _sync_attr_to_parent if @node_type == ATTRIBUTE_NODE
        ns
      end

      def default_namespace=(url)
        add_namespace_definition(nil, url)
      end

      def add_namespace_definition(prefix, href)
        prefix = nil if prefix == ""
        prefix = prefix.to_s unless prefix.nil?
        href = href.to_s unless href.nil?

        element = (@node_type == ELEMENT_NODE) ? self : @parent

        # Match libxml2 rb_xml_node_add_namespace_definition (xml_node.c):
        # 1. Search in-scope namespace first via xmlSearchNs (self + element ancestors)
        existing = element && element._node_type == ELEMENT_NODE ? element._lookup_namespace(prefix) : nil
        if existing
          if prefix.nil? || !element.equal?(self)
            @namespace = existing
            _sync_attr_to_parent if @node_type == ATTRIBUTE_NODE
          end
          return existing
        end

        return nil unless element && element._node_type == ELEMENT_NODE

        # 2. Not in scope: define new namespace on `element`
        ns = Namespace.new(@document, prefix, href)
        defs = element._ns_defs
        if defs
          defs << ns
        else
          element._ns_defs = [ns]
        end

        if prefix.nil? || !element.equal?(self)
          @namespace = ns
          _sync_attr_to_parent if @node_type == ATTRIBUTE_NODE
        end
        ns
      end
      alias_method :add_namespace, :add_namespace_definition

      def namespace_definitions
        @ns_defs ? @ns_defs.dup : []
      end

      def namespace_scopes
        return [] unless @node_type == ELEMENT_NODE

        scopes = []
        seen = {}
        cur = self
        while cur && cur._node_type == ELEMENT_NODE
          defs = cur._ns_defs
          if defs
            i = 0
            len = defs.length
            while i < len
              ns = defs[i]
              key = ns.prefix # nil for default ns
              unless seen.key?(key)
                seen[key] = true
                scopes << ns
              end
              i += 1
            end
          end
          cur = cur._parent
        end
        scopes
      end

      def namespaces
        namespace_scopes.each_with_object({}) do |ns, hash|
          prefix = ns.prefix
          key = prefix ? "xmlns:#{prefix}" : "xmlns"
          hash[key] = ns.href
        end
      end

      # --- Fragment / In-context Parsing ---

      def fragment(tags)
        @document.related_class("DocumentFragment").new(@document, tags, self)
      end

      def parse(string_or_io, options = nil, &block)
        if !element? && !document? && (!@parent || @parent.fragment?)
          return @document.parse(string_or_io, options, &block)
        end

        options ||= (@document.html? ? ParseOptions::DEFAULT_HTML : ParseOptions::DEFAULT_XML)
        options = Nokogiri::XML::ParseOptions.new(options) if Integer === options
        yield options if block_given?

        contents = string_or_io.respond_to?(:read) ? string_or_io.read : string_or_io.to_s
        return Nokogiri::XML::NodeSet.new(@document) if contents.empty?

        in_context(contents, options.to_i)
      end

      def do_xinclude(options = XML::ParseOptions::DEFAULT_XML, safe_copy: true)
        options = XML::ParseOptions.new(options) if Integer === options
        yield options if block_given?

        Pure::XInclude.process(self, options.to_i, safe_copy: safe_copy)
        self
      end

      def matches?(selector)
        top = @parent
        return false unless top

        while (p = top._parent)
          top = p
        end

        if @node_type == ELEMENT_NODE && selector.is_a?(String) &&
            !Searchable::LOOKS_LIKE_XPATH.match?(selector) &&
            (top._node_type == DOCUMENT_NODE || top._node_type == HTML_DOCUMENT_NODE)
          res = Pure::CssMatcher.matches_node?(self, selector, top)
          return res unless res.equal?(Pure::CssMatcher::FALLBACK)
        end

        top.search(selector).include?(self)
      end

      # --- Identity, Comparison & Paths ---

      def ==(other)
        return false unless other
        return false unless other.respond_to?(:pointer_id)

        pointer_id == other.pointer_id
      end

      def <=>(other)
        return nil unless other.is_a?(Nokogiri::XML::Node)
        return nil unless @document == other._document
        return 0 if equal?(other)

        compare(other)
      end

      def path
        t = @node_type
        return "/" if t == DOCUMENT_NODE || t == HTML_DOCUMENT_NODE

        if t == ATTRIBUTE_NODE
          p_path = @parent ? @parent.path : ""
          qname = (@namespace && @namespace.prefix) ? "#{@namespace.prefix}:#{@name}" : @name
          return "#{p_path}/@#{qname}"
        end

        parts = []
        cur = self
        while cur
          ct = cur._node_type
          break if ct == DOCUMENT_NODE || ct == HTML_DOCUMENT_NODE || ct == DOCUMENT_FRAG_NODE

          seg = _path_segment(cur)
          parts << seg
          cur = cur._parent
        end
        return "" if parts.empty?

        parts.reverse!
        "/#{parts.join("/")}"
      end

      def css_path
        path.split("/").filter_map do |part|
          part.empty? ? nil : part.gsub(/\[(\d+)\]/, ':nth-of-type(\1)')
        end.join(" > ")
      end

      # --- Serialization ---

      def to_s
        @document.xml? ? to_xml : to_html
      end

      def inner_html(*args)
        children.map { |x| x.to_html(*args) }.join
      end

      def serialize(*args, &block)
        if args.empty? && !block
          enc_name = @document.encoding
          enc = if enc_name && !enc_name.equal?("UTF-8") && !enc_name.casecmp?("UTF-8")
            Encoding.find(enc_name)
          end
          out = Pure::Serializer.serialize_to_string(self, enc_name, "  ", SaveOptions::FORMAT)
          if enc && out.encoding != enc
            out = _encode_serialized_output(out, enc)
          end
          return out
        end

        options = if args.first.is_a?(Hash)
          args.shift
        else
          {
            encoding: args[0],
            save_with: args[1],
          }
        end

        enc_name = options[:encoding] || @document.encoding
        encoding = if enc_name
          if enc_name.is_a?(Encoding)
            enc_name
          elsif enc_name.equal?("UTF-8") || enc_name.casecmp?("UTF-8")
            Encoding::UTF_8
          else
            Encoding.find(enc_name)
          end
        end
        save_options = options[:save_with] || SaveOptions::FORMAT
        indent_times = options[:indent] || 2
        indent_text = options[:indent_text] || " "
        indentation = indent_times == 0 ? "" : (indent_times == 2 && indent_text == " " ? "  " : indent_text * indent_times)

        opts_int = if block
          config = SaveOptions.new(save_options.to_i)
          yield config
          config.options
        else
          save_options.to_i
        end

        enc_str = enc_name.is_a?(Encoding) ? enc_name.name : enc_name
        out = Pure::Serializer.serialize_to_string(self, enc_str, indentation, opts_int)
        if encoding && out.encoding != encoding
          out = _encode_serialized_output(out, encoding)
        end
        out
      end

      def to_xml(options = nil)
        if options.nil?
          enc_name = @document.encoding
          enc = if enc_name && !enc_name.equal?("UTF-8") && !enc_name.casecmp?("UTF-8")
            Encoding.find(enc_name)
          end
          out = Pure::Serializer.serialize_to_string(self, enc_name, "  ", SaveOptions::DEFAULT_XML)
          if enc && out.encoding != enc
            out = _encode_serialized_output(out, enc)
          end
          return out
        end

        opts = options.dup
        opts[:save_with] ||= SaveOptions::DEFAULT_XML
        serialize(opts)
      end

      def to_html(options = {})
        to_format(SaveOptions::DEFAULT_HTML, options.dup)
      end

      def to_xhtml(options = {})
        to_format(SaveOptions::DEFAULT_XHTML, options.dup)
      end

      def write_to(io, *options)
        options = options.first.is_a?(Hash) ? options.shift : {}
        encoding = options[:encoding] || options[0] || @document.encoding
        save_options = options[:save_with] || options[1] || SaveOptions::FORMAT
        indent_times = options[:indent] || 2
        indent_text = options[:indent_text] || " "
        indentation = indent_times.zero? ? "" : (indent_text * indent_times)

        config = SaveOptions.new(save_options.to_i)
        yield config if block_given?

        encoding = encoding.is_a?(Encoding) ? encoding.name : encoding
        native_write_to(io, encoding, indentation, config.options)
      end

      def write_xml_to(io, options = {})
        opts = options.dup
        opts[:save_with] ||= SaveOptions::DEFAULT_XML
        write_to(io, opts)
      end

      def write_html_to(io, options = {})
        write_format_to(SaveOptions::DEFAULT_HTML, io, options.dup)
      end

      def write_xhtml_to(io, options = {})
        write_format_to(SaveOptions::DEFAULT_XHTML, io, options.dup)
      end

      def canonicalize(mode = XML::XML_C14N_1_0, inclusive_namespaces = nil, with_comments = false)
        c14n_root = self
        document.canonicalize(mode, inclusive_namespaces, with_comments) do |node, parent|
          tn = node.is_a?(XML::Node) ? node : parent
          tn == c14n_root || tn.ancestors.include?(c14n_root)
        end
      end

      # --- Pattern Matching ---

      def deconstruct_keys(keys)
        requested_keys = DECONSTRUCT_KEYS & keys
        values = {}
        requested_keys.each do |key|
          method = DECONSTRUCT_METHODS[key] || key
          values[key] = send(method)
        end
        values
      end

      # --- DTD Subset Helpers (delegated to Document in libxml2) ---

      def internal_subset
        @document.internal_subset
      end

      def external_subset
        @document.external_subset
      end

      def create_internal_subset(name, external_id, system_id)
        @document.create_internal_subset(name, external_id, system_id)
      end

      def create_external_subset(name, external_id, system_id)
        @document.create_external_subset(name, external_id, system_id)
      end

      # --- Internal Attribute / Namespace Helpers (called by parser & Attr) ---

      def _add_attr_fast(name, value, ns)
        attrs = @attrs
        if attrs
          attrs << name << value << ns << nil
        else
          @attrs = [name, value, ns, nil]
        end
      end

      def _materialize_attr_fast(attrs, idx)
        obj = attrs[idx + 3]
        return obj if obj

        obj = Attr._from_element(self, attrs[idx], attrs[idx + 1], attrs[idx + 2])
        attrs[idx + 3] = obj
        obj
      end

      def _get_attr_with_ns_raw(name, href)
        attrs = @attrs
        return nil unless attrs

        len = attrs.length
        i = 0
        while i < len
          if attrs[i] == name
            ns = attrs[i + 2]
            if href.nil?
              return attrs[i + 1] if ns.nil?
            elsif ns && ns.href == href
              return attrs[i + 1]
            end
          end
          i += 4
        end
        nil
      end

      def _set_attr_with_ns_raw(name, value, ns)
        doc = @document
        if doc && !doc._has_ctrl_attr? && value && (!value.frozen? || value.byteindex("\n") || value.byteindex("\t") || value.byteindex("\r"))
          doc._mark_has_ctrl_attr
        end
        attrs = @attrs
        if attrs
          len = attrs.length
          i = 0
          while i < len
            ai = attrs[i]
            if ai.equal?(name) || ai == name
              existing_ns = attrs[i + 2]
              match = ns.nil? ? existing_ns.nil? : (existing_ns && (existing_ns.equal?(ns) || existing_ns.href == ns.href))
              if match
                doc._clear_attr_raw_value(self, name, ns) if doc && doc._has_attr_raw_values?
                attrs[i + 1] = value
                attrs[i + 2] = ns
                if (aobj = attrs[i + 3])
                  aobj._unlink_all_children
                  aobj._content = value
                  aobj._namespace = ns
                end
                return value
              end
            end
            i += 4
          end
          attrs << name << value << ns << nil
        else
          @attrs = [name, value, ns, nil]
        end
        value
      end

      def _unlink_all_children
        c = @first_child
        while c
          nxt = c._next_sibling
          c._parent = nil
          c._prev_sibling = nil
          c._next_sibling = nil
          c = nxt
        end
        @first_child = nil
        @last_child = nil
      end

      def _sync_attr_from_obj(attr_obj)
        attrs = @attrs
        return unless attrs

        len = attrs.length
        i = 0
        while i < len
          if attrs[i + 3].equal?(attr_obj)
            attrs[i] = attr_obj._name
            attrs[i + 1] = attr_obj._content
            attrs[i + 2] = attr_obj._namespace
            return
          end
          i += 4
        end
      end

      def _remove_attr_node(attr_obj)
        attrs = @attrs
        return unless attrs

        len = attrs.length
        i = 0
        while i < len
          if attrs[i + 3].equal?(attr_obj)
            attrs.slice!(i, 4)
            @attrs = nil if attrs.empty?
            return
          end
          i += 4
        end
      end

      def _lookup_namespace(prefix)
        return @document._xml_namespace if prefix == "xml"

        cur = self
        while cur && cur._node_type == ELEMENT_NODE
          defs = cur._ns_defs
          if defs
            i = 0
            len = defs.length
            while i < len
              ns = defs[i]
              return ns if ns.prefix == prefix
              i += 1
            end
          end
          cur = cur._parent
        end
        nil
      end

      def _define_local_namespace(prefix, href)
        defs = @ns_defs
        if defs
          i = 0
          len = defs.length
          while i < len
            d = defs[i]
            if d.prefix == prefix
              return d if d.href == href
              ns = Namespace.new(@document, prefix, href)
              defs[i] = ns
              return ns
            end
            i += 1
          end
          ns = Namespace.new(@document, prefix, href)
          defs << ns
          ns
        else
          ns = Namespace.new(@document, prefix, href)
          @ns_defs = [ns]
          ns
        end
      end

      def _adopt_into_document(target_doc, ns_map = nil, top = self)
        return if @document.equal?(target_doc)

        target_doc._mark_has_ctrl_attr if target_doc && @document && @document._has_ctrl_attr?
        @document = target_doc
        has_dec = target_doc && target_doc._has_decorators?
        target_doc.decorate(self) if has_dec
        ns_map ||= {}.compare_by_identity

        # Clone namespace definitions into target_doc
        if @ns_defs
          new_defs = []
          @ns_defs.each do |ns|
            copied = ns_map[ns] ||= Namespace.new(target_doc, ns.prefix, ns.href)
            new_defs << copied
          end
          @ns_defs = new_defs
        end

        if @namespace
          mapped = ns_map[@namespace]
          if mapped
            @namespace = mapped
          else
            cns = Namespace.new(target_doc, @namespace.prefix, @namespace.href)
            ns_map[@namespace] = cns
            @namespace = cns
            if @node_type == ELEMENT_NODE
              if !equal?(top) && top._node_type == ELEMENT_NODE &&
                  !(top._ns_defs && top._ns_defs.any? { |d| d.prefix == cns.prefix })
                top._ns_defs = (top._ns_defs || []) << cns
              else
                (@ns_defs ||= []) << cns
              end
            end
          end
        end

        if @node_type == ENTITY_REF_NODE
          ents = target_doc ? target_doc._entities : nil
          decl = ents ? ents[@name] : nil
          @content = decl ? (decl.content || "") : ""
        end

        if @attrs
          i = 0
          len = @attrs.length
          while i < len
            if (ans = @attrs[i + 2])
              mapped = ns_map[ans]
              if mapped
                @attrs[i + 2] = mapped
              elsif ans.prefix == "xml" && ans.href == XML_NS_URI
                @attrs[i + 2] = target_doc._xml_namespace
              else
                cns = Namespace.new(target_doc, ans.prefix, ans.href)
                ns_map[ans] = cns
                @attrs[i + 2] = cns
                if @node_type == ELEMENT_NODE
                  if cns.prefix && !equal?(top) && top._node_type == ELEMENT_NODE &&
                      !(top._ns_defs && top._ns_defs.any? { |d| d.prefix == cns.prefix })
                    top._ns_defs = (top._ns_defs || []) << cns
                  else
                    (@ns_defs ||= []) << cns
                  end
                end
              end
            end
            if (aobj = @attrs[i + 3])
              aobj._document = target_doc
              aobj._namespace = @attrs[i + 2]
              target_doc.decorate(aobj) if has_dec
            end
            i += 4
          end
        end

        c = @first_child
        while c
          c._adopt_into_document(target_doc, ns_map, top)
          c = c._next_sibling
        end
      end

      def _copy_node_fast(level, target_doc, ns_map, has_dec, depth = 0)
        kc = self.class
        if XML::Text.equal?(kc)
          cstr = @content
          copy = XML::Text.allocate._init_node(
            target_doc,
            TEXT_NODE,
            @name,
            (cstr && !cstr.frozen?) ? cstr.dup : cstr,
            @line,
          )
          target_doc.decorate(copy) if has_dec
          return copy
        end

        if XML::Element.equal?(kc)
          copy = XML::Element.allocate
        elsif XML::Comment.equal?(kc)
          copy = XML::Comment.allocate
        elsif XML::CDATA.equal?(kc)
          copy = XML::CDATA.allocate
        elsif XML::ProcessingInstruction.equal?(kc)
          copy = XML::ProcessingInstruction.allocate
        elsif XML::EntityReference.equal?(kc)
          copy = XML::EntityReference.allocate
        else
          return Object.instance_method(:dup).bind_call(self).initialize_copy_with_args(self, level, target_doc, ns_map)
        end

        nstr = @name
        cstr = @content
        copy._init_node(
          target_doc,
          @node_type,
          (nstr && !nstr.frozen?) ? nstr.dup : nstr,
          (cstr && !cstr.frozen?) ? cstr.dup : cstr,
          @line,
        )

        if level != 0
          if (orig_defs = @ns_defs)
            dlen = orig_defs.length
            new_defs = Array.new(dlen)
            di = 0
            while di < dlen
              ns = orig_defs[di]
              cns = Namespace.new(target_doc, ns.prefix, ns.href)
              ns_map[ns] = cns
              new_defs[di] = cns
              di += 1
            end
            copy._ns_defs = new_defs
          end

          if (orig_ns = @namespace)
            mapped = ns_map[orig_ns]
            if mapped
              copy._namespace = mapped
            else
              cns = Namespace.new(target_doc, orig_ns.prefix, orig_ns.href)
              ns_map[orig_ns] = cns
              copy._namespace = cns
              if copy._node_type == ELEMENT_NODE
                cdefs = copy._ns_defs
                if cdefs
                  cdefs << cns
                else
                  copy._ns_defs = [cns]
                end
              end
            end
          end

          if (src = @attrs)
            len = src.length
            dst = Array.new(len)
            same_doc = target_doc.equal?(@document)
            i = 0
            while i < len
              dst[i] = src[i]
              sv = src[i + 1]
              dst[i + 1] = (sv && !sv.frozen?) ? sv.dup : sv
              ans = src[i + 2]
              if ans
                dst[i + 2] = ns_map[ans] || (same_doc ? ans : Namespace.new(target_doc, ans.prefix, ans.href))
              end
              i += 4
            end
            copy._attrs = dst
          end

          if level != 2
            c = @first_child
            if c
              if depth >= 128
                _copy_children_iterative(c, copy, target_doc, ns_map, has_dec)
              else
                next_depth = depth + 1
                while c
                  copy._append_child_fast(c._copy_node_fast(level, target_doc, ns_map, has_dec, next_depth))
                  c = c._next_sibling
                end
              end
            end
          end
        end

        target_doc.decorate(copy) if has_dec
        copy
      end

      def _copy_children_iterative(first_child, root_copy, target_doc, ns_map, has_dec)
        # Explicit stack of [next_orig_sibling, parent_copy, node_to_decorate_on_pop]
        stack = []
        cur = first_child
        parent_copy = root_copy

        while true
          if cur
            # Shallow copy (level 2 copies attrs & namespaces without recursing into children)
            child_copy = cur._copy_node_fast(2, target_doc, ns_map, false, 0)
            parent_copy._append_child_fast(child_copy)
            fc = cur._first_child
            if fc
              stack.push([cur._next_sibling, parent_copy, child_copy])
              cur = fc
              parent_copy = child_copy
            else
              target_doc.decorate(child_copy) if has_dec
              cur = cur._next_sibling
            end
          else
            break if stack.empty?
            nxt, prev_parent, finished_copy = stack.pop
            target_doc.decorate(finished_copy) if has_dec
            cur = nxt
            parent_copy = prev_parent
          end
        end
      end

      protected

      def initialize_copy_with_args(orig, level, new_parent_doc = nil, ns_map = nil)
        unless orig.is_a?(Node)
          raise TypeError, "expected Nokogiri::XML::Node, got #{orig.class}"
        end

        deep = level != 0 && level != 2
        target_doc = new_parent_doc || orig._document
        ns_map ||= {}.compare_by_identity
        same_doc = target_doc.equal?(orig._document)
        target_doc._mark_has_ctrl_attr if target_doc && !same_doc && orig._document && orig._document._has_ctrl_attr?

        nstr = orig._name
        cstr = orig._content
        _init_node(
          target_doc,
          orig._node_type,
          (nstr && !nstr.frozen?) ? nstr.dup : nstr,
          (cstr && !cstr.frozen?) ? cstr.dup : cstr,
          orig._line,
        )

        if level != 0
          if (orig_defs = orig._ns_defs)
            new_defs = []
            orig_defs.each do |ns|
              cns = Namespace.new(target_doc, ns.prefix, ns.href)
              ns_map[ns] = cns
              new_defs << cns
            end
            @ns_defs = new_defs
          end

          if (orig_ns = orig._namespace)
            mapped = ns_map[orig_ns]
            if mapped
              @namespace = mapped
            else
              cns = Namespace.new(target_doc, orig_ns.prefix, orig_ns.href)
              ns_map[orig_ns] = cns
              @namespace = cns
              if @node_type == ELEMENT_NODE
                (@ns_defs ||= []) << cns
              end
            end
          end

          if (src = orig._attrs)
            len = src.length
            dst = Array.new(len)
            i = 0
            while i < len
              dst[i] = src[i]
              sv = src[i + 1]
              dst[i + 1] = (sv && !sv.frozen?) ? sv.dup : sv
              ans = src[i + 2]
              if ans
                mapped = ns_map[ans]
                if mapped
                  dst[i + 2] = mapped
                elsif ans.prefix == "xml" && ans.href == XML_NS_URI
                  dst[i + 2] = target_doc ? target_doc._xml_namespace : ans
                else
                  cns = Namespace.new(target_doc, ans.prefix, ans.href)
                  ns_map[ans] = cns
                  dst[i + 2] = cns
                  if @node_type == ELEMENT_NODE
                    (@ns_defs ||= []) << cns
                  end
                end
              end
              dst[i + 3] = nil
              i += 4
            end
            @attrs = dst
          end
        end

        has_dec = target_doc && target_doc._has_decorators?
        if deep
          c = orig._first_child
          while c
            _append_child_fast(c._copy_node_fast(level, target_doc, ns_map, has_dec))
            c = c._next_sibling
          end
        end

        target_doc.decorate(self) if has_dec
        self
      end

      def coerce(data)
        case data
        when XML::NodeSet
          return data
        when XML::DocumentFragment
          return data.children
        when String
          return fragment(data).children
        when Document, XML::Attr
          # unacceptable
        when XML::Node
          return data
        end

        raise ArgumentError, <<~EOERR
          Requires a Node, NodeSet or String argument, and cannot accept a #{data.class}.
          (You probably want to select a node from the Document with at() or search(), or create a new Node via Node.new().)
        EOERR
      end

      private

      def _materialize_attr(attrs, idx)
        obj = attrs[idx + 3]
        return obj if obj

        obj = Attr._from_element(self, attrs[idx], attrs[idx + 1], attrs[idx + 2])
        attrs[idx + 3] = obj
        obj
      end

      def _sync_attr_to_parent
        @parent._sync_attr_from_obj(self) if @parent
      end

      def get(name)
        attrs = @attrs
        return nil unless attrs

        colon = name.byteindex(":")
        len = attrs.length
        if colon
          prefix = name.byteslice(0, colon)
          local = name.byteslice(colon + 1, name.bytesize - colon - 1)
          # First look for a namespaced attribute matching (prefix, local)
          i = 0
          while i < len
            if attrs[i] == local
              ns = attrs[i + 2]
              return attrs[i + 1] || "" if ns && ns.prefix == prefix
            end
            i += 4
          end
          # Fallback: literal attribute name containing colon without namespace
          i = 0
          while i < len
            return attrs[i + 1] || "" if attrs[i] == name && attrs[i + 2].nil?
            i += 4
          end
          nil
        else
          i = 0
          while i < len
            ai = attrs[i]
            return attrs[i + 1] || "" if (ai.equal?(name) || ai == name) && attrs[i + 2].nil?
            i += 4
          end
          nil
        end
      end

      def set(name, value)
        colon = name.byteindex(":")
        if colon
          prefix = name.byteslice(0, colon)
          local = name.byteslice(colon + 1, name.bytesize - colon - 1)
          if prefix == "xmlns"
            return _set_attr_with_ns_raw(name, value, nil)
          end
          ns = _lookup_namespace(prefix)
          if ns
            return _set_attr_with_ns_raw(local, value, ns)
          end
        end

        _set_attr_with_ns_raw(name, value, nil)
      end

      def _extract_subtree_content
        first = @first_child
        return +"" unless first

        # Fast path for single text/cdata child (most leaf elements!)
        if XML::Text.equal?(first.class) && first._next_sibling.nil?
          s = first._content
          return s ? s.dup : +""
        end

        cap = if (@node_type == DOCUMENT_NODE || @node_type == HTML_DOCUMENT_NODE) && (sz = @source_bytesize) > 128
          sz >> 1
        else
          128
        end
        buf = Pure::BinaryBuffer.new(cap)
        _collect_text_recursive(first, buf)
        Pure::BinaryBuffer.to_utf8_string(buf)
      end

      def _collect_text_recursive(cur, buf, depth = 0)
        if depth >= 128
          _collect_text_iterative(cur, buf)
          return
        end
        next_depth = depth + 1
        while cur
          kc = cur.class
          if XML::Text.equal?(kc)
            s = cur._content
            buf.append_as_bytes(s) if s
          elsif XML::Element.equal?(kc)
            fc = cur._first_child
            if fc
              if XML::Text.equal?(fc.class) && fc._next_sibling.nil?
                s = fc._content
                buf.append_as_bytes(s) if s
              else
                _collect_text_recursive(fc, buf, next_depth)
              end
            end
          else
            t = cur._node_type
            if t == TEXT_NODE || t == CDATA_SECTION_NODE || t == ENTITY_REF_NODE
              s = cur._content
              buf.append_as_bytes(s) if s
            end
            fc = cur._first_child
            _collect_text_recursive(fc, buf, next_depth) if fc
          end
          cur = cur._next_sibling
        end
      end

      def _collect_text_iterative(start, buf)
        stop = start._parent
        cur = start
        while cur
          kc = cur.class
          if XML::Text.equal?(kc)
            s = cur._content
            buf.append_as_bytes(s) if s
          elsif XML::Element.equal?(kc)
            fc = cur._first_child
            if fc
              cur = fc
              next
            end
          else
            t = cur._node_type
            if t == TEXT_NODE || t == CDATA_SECTION_NODE || t == ENTITY_REF_NODE
              s = cur._content
              buf.append_as_bytes(s) if s
            end
            fc = cur._first_child
            if fc
              cur = fc
              next
            end
          end
          while true
            nxt = cur._next_sibling
            if nxt
              cur = nxt
              break
            end
            par = cur._parent
            return if par.nil? || par.equal?(stop)
            cur = par
          end
        end
      end

      def _decode_entities_basic(str)
        return str unless str.byteindex("&")

        Pure::XmlParser.decode_entities(str, @document)
      end

      def _check_cycle!(target_parent, child_node)
        anc = target_parent
        while anc
          raise RuntimeError, "cycle detected" if anc.equal?(child_node)
          anc = anc._parent
        end
      end

      def _reconcile_namespaces_on_attach(node, remap = nil, top = node)
        return unless node._node_type == ELEMENT_NODE

        p = node._parent
        return if p && p._node_type == DOCUMENT_FRAG_NODE

        parent_is_elem = p && p._node_type == ELEMENT_NODE

        # Step A: Deduplicate redundant ns_defs already bound identically on an ancestor
        if parent_is_elem && (defs = node._ns_defs)
          kept = nil
          i = 0
          len = defs.length
          while i < len
            d = defs[i]
            anc = p._lookup_namespace(d.prefix)
            if anc && anc.href == d.href
              (remap ||= {}.compare_by_identity)[d] = anc
              if node._namespace.equal?(d)
                node._namespace = anc
              end
            else
              (kept ||= []) << d
            end
            i += 1
          end
          node._ns_defs = kept
        end

        # Remap node._namespace if an ancestor def was deduplicated
        if remap && node._namespace && (mapped = remap[node._namespace])
          node._namespace = mapped
        end

        # Step B: Ensure active node._namespace is declared in scope
        if (ns = node._namespace)
          in_scope = node._lookup_namespace(ns.prefix)
          if in_scope && in_scope.href == ns.href
            node._namespace = in_scope
          elsif ns.prefix.nil? && in_scope && !(node._ns_defs && node._ns_defs.any? { |d| d.prefix.nil? })
            # Inherited default namespace adopts new parent's default namespace when reparented
            node._namespace = in_scope
          elsif ns.prefix && !node.equal?(top) && !(top._ns_defs && top._ns_defs.any? { |d| d.prefix == ns.prefix }) &&
              node._lookup_namespace(ns.prefix).nil?
            # Match libxml2 xmlReconciliateNs: hoist undeclared prefix onto root of reparented subtree
            node._namespace = top._define_local_namespace(ns.prefix, ns.href)
          else
            node._namespace = node._define_local_namespace(ns.prefix, ns.href)
          end
        else
          # Step C: Unnamespaced element: resolve prefix:local or inherit default / parent namespace
          colon = node._name.byteindex(":")
          if colon
            pref = node._name.byteslice(0, colon)
            found = node._lookup_namespace(pref)
            if found
              node._name = node._name.byteslice(colon + 1, node._name.bytesize - colon - 1)
              node._namespace = found
            end
          elsif parent_is_elem
            explicit_default_def = node._ns_defs && node._ns_defs.find { |d| d.prefix.nil? }
            if explicit_default_def
              node._namespace = explicit_default_def
            else
              def_ns = p._lookup_namespace(nil)
              if def_ns
                node._namespace = def_ns
              elsif @document.namespace_inheritance && p._namespace
                node._namespace = p._namespace
              end
            end
          end
        end

        # Step D: Reconcile attributes on node
        if (attrs = node._attrs)
          i = 0
          len = attrs.length
          while i < len
            ans = attrs[i + 2]
            if ans
              if remap && (mapped = remap[ans])
                ans = mapped
                attrs[i + 2] = ans
                attrs[i + 3]._namespace = ans if attrs[i + 3]
              else
                in_scope = node._lookup_namespace(ans.prefix)
                if in_scope && in_scope.href == ans.href
                  attrs[i + 2] = in_scope
                  attrs[i + 3]._namespace = in_scope if attrs[i + 3]
                elsif ans.prefix && !node.equal?(top) && !(top._ns_defs && top._ns_defs.any? { |d| d.prefix == ans.prefix }) &&
                    node._lookup_namespace(ans.prefix).nil?
                  new_ns = top._define_local_namespace(ans.prefix, ans.href)
                  attrs[i + 2] = new_ns
                  attrs[i + 3]._namespace = new_ns if attrs[i + 3]
                else
                  new_ns = node._define_local_namespace(ans.prefix, ans.href)
                  attrs[i + 2] = new_ns
                  attrs[i + 3]._namespace = new_ns if attrs[i + 3]
                end
              end
            elsif (acolon = attrs[i].byteindex(":"))
              apref = attrs[i].byteslice(0, acolon)
              found = node._lookup_namespace(apref)
              if found
                alocal = attrs[i].byteslice(acolon + 1, attrs[i].bytesize - acolon - 1)
                attrs[i] = alocal
                attrs[i + 2] = found
                if (aobj = attrs[i + 3])
                  aobj._name = alocal
                  aobj._namespace = found
                end
              end
            end
            i += 4
          end
        end

        # Step E: Recurse on element children
        c = node._first_child
        while c
          _reconcile_namespaces_on_attach(c, remap, top) if c._node_type == ELEMENT_NODE
          c = c._next_sibling
        end
      end

      def _validate_reparent!(target_parent, child_node)
        pt = target_parent._node_type
        ct = child_node._node_type
        if pt == ATTRIBUTE_NODE
          unless ct == TEXT_NODE || ct == ENTITY_REF_NODE
            raise ArgumentError, "cannot reparent #{child_node.class} there"
          end
          return
        end
        unless pt == ELEMENT_NODE || pt == DOCUMENT_NODE || pt == HTML_DOCUMENT_NODE || pt == DOCUMENT_FRAG_NODE || pt == ENTITY_REF_NODE
          raise ArgumentError, "cannot reparent #{child_node.class} there"
        end
        if ct == ENTITY_DECL || ct == ELEMENT_DECL || ct == ATTRIBUTE_DECL ||
            ct == DOCUMENT_NODE || ct == HTML_DOCUMENT_NODE ||
            (ct == DTD_NODE && pt != DOCUMENT_NODE && pt != HTML_DOCUMENT_NODE)
          raise ArgumentError, "cannot reparent #{child_node.class} there"
        end
      end

      def add_child_node(node)
        _validate_reparent!(self, node)
        _check_cycle!(self, node)

        node.unlink if node._parent
        node._adopt_into_document(@document) unless node._document.equal?(@document)

        if node._node_type == TEXT_NODE && @last_child && @last_child._node_type == TEXT_NODE
          merged = (@last_child._content || "") + (node._content || "")
          @last_child._content = merged
          node._content = merged
          XML::Text._record_merge(node, @last_child) if node.is_a?(XML::Text)
          return @last_child
        end

        _append_child_fast(node)
        _reconcile_namespaces_on_attach(node) if node._node_type == ELEMENT_NODE
        node
      end

      def add_child_node_and_reparent_attrs(node)
        add_child_node(node)
      end

      def add_next_sibling_node(node)
        raise("Cannot add sibling to a node with no parent") unless @parent
        _validate_reparent!(@parent, node)
        return node if node.equal?(self)
        _check_cycle!(@parent, node)

        node.unlink if node._parent
        node._adopt_into_document(@document) unless node._document.equal?(@document)

        p = @parent
        nxt = @next_sibling
        node._parent = p
        node._prev_sibling = self
        node._next_sibling = nxt
        @next_sibling = node
        if nxt
          nxt._prev_sibling = node
        else
          p._last_child = node
        end
        _reconcile_namespaces_on_attach(node) if node._node_type == ELEMENT_NODE
        node
      end

      def add_previous_sibling_node(node)
        raise("Cannot add sibling to a node with no parent") unless @parent
        _validate_reparent!(@parent, node)
        return node if node.equal?(self)
        _check_cycle!(@parent, node)

        node.unlink if node._parent
        node._adopt_into_document(@document) unless node._document.equal?(@document)

        p = @parent
        prv = @prev_sibling
        node._parent = p
        node._next_sibling = self
        node._prev_sibling = prv
        @prev_sibling = node
        if prv
          prv._next_sibling = node
        else
          p._first_child = node
        end
        _reconcile_namespaces_on_attach(node) if node._node_type == ELEMENT_NODE
        node
      end

      def replace_node(node)
        p = @parent
        raise("Cannot replace a node with no parent") unless p
        _validate_reparent!(p, node)
        return self if node.equal?(self)
        _check_cycle!(p, node)

        node.unlink if node._parent
        node._adopt_into_document(@document) unless node._document.equal?(@document)

        prv = @prev_sibling
        nxt = @next_sibling

        # Unlink self
        @parent = nil
        @prev_sibling = nil
        @next_sibling = nil

        # Handle text merging with adjacent text siblings
        if node._node_type == TEXT_NODE
          if prv && prv._node_type == TEXT_NODE
            prv._content = (prv._content || "") + (node._content || "")
            if nxt && nxt._node_type == TEXT_NODE
              prv._content = prv._content + (nxt._content || "")
              nxt_after = nxt._next_sibling
              prv._next_sibling = nxt_after
              if nxt_after
                nxt_after._prev_sibling = prv
              else
                p._last_child = prv
              end
              nxt._parent = nil
              nxt._prev_sibling = nil
              nxt._next_sibling = nil
            else
              prv._next_sibling = nxt
              if nxt
                nxt._prev_sibling = prv
              else
                p._last_child = prv
              end
            end
            return prv
          elsif nxt && nxt._node_type == TEXT_NODE
            nxt._content = (node._content || "") + (nxt._content || "")
            nxt._prev_sibling = prv
            if prv
              prv._next_sibling = nxt
            else
              p._first_child = nxt
            end
            return nxt
          end
        end

        node._parent = p
        node._prev_sibling = prv
        node._next_sibling = nxt
        if prv
          prv._next_sibling = node
        else
          p._first_child = node
        end
        if nxt
          nxt._prev_sibling = node
        else
          p._last_child = node
        end
        _reconcile_namespaces_on_attach(node) if node._node_type == ELEMENT_NODE
        node
      end

      def add_sibling(next_or_previous, node_or_tags)
        raise("Cannot add sibling to a node with no parent") unless @parent

        impl = next_or_previous == :next ? :add_next_sibling_node : :add_previous_sibling_node
        iter = next_or_previous == :next ? :reverse_each : :each

        node_or_tags = @parent.coerce(node_or_tags)
        if node_or_tags.is_a?(XML::NodeSet)
          if text?
            pivot = Nokogiri::XML::Node.new("dummy", @document)
            send(impl, pivot)
          else
            pivot = self
          end
          node_or_tags.send(iter) { |n| pivot.send(impl, n) }
          pivot.unlink if text?
        else
          send(impl, node_or_tags)
        end
        node_or_tags
      end

      def in_context(contents, options_int)
        if @node_type == DTD_NODE || @node_type == ENTITY_DECL || @node_type == ELEMENT_DECL || @node_type == ATTRIBUTE_DECL
          raise RuntimeError, "error parsing fragment (1)"
        end
        if @document.html?
          Pure::Html4Parser.parse_in_context(self, contents, options_int)
        else
          Pure::XmlParser.parse_in_context(self, contents, options_int)
        end
      end

      def _copy_node(level, new_parent_doc, method_name, ns_map = nil)
        target_doc = new_parent_doc || @document
        ns_map ||= {}.compare_by_identity
        target_doc._mark_has_ctrl_attr if target_doc && !target_doc.equal?(@document) && @document && @document._has_ctrl_attr?
        _copy_node_fast(level, target_doc, ns_map, target_doc ? target_doc._has_decorators? : false)
      end

      def compare(other)
        Pure::XPathEvaluator.doc_order_compare(self, other)
      end

      def _path_segment(node)
        t = node._node_type
        p = node._parent
        case t
        when ELEMENT_NODE
          label = if node._namespace
            node._namespace.prefix ? "#{node._namespace.prefix}:#{node._name}" : "*"
          else
            node._name
          end
          return label unless p

          pos = 0
          total = 0
          c = p._first_child
          while c
            if c._node_type == ELEMENT_NODE
              c_match = if node._namespace
                if node._namespace.prefix
                  c._name == node._name && c._namespace && c._namespace.href == node._namespace.href
                else
                  true # default ns elements use "*" which counts all element siblings
                end
              else
                c._name == node._name && c._namespace.nil?
              end
              if c_match
                total += 1
                pos = total if c.equal?(node)
              end
            end
            c = c._next_sibling
          end
          total > 1 ? "#{label}[#{pos}]" : label
        when TEXT_NODE, CDATA_SECTION_NODE
          return "text()" unless p
          pos = 0
          total = 0
          c = p._first_child
          while c
            ct = c._node_type
            if ct == TEXT_NODE || ct == CDATA_SECTION_NODE
              total += 1
              pos = total if c.equal?(node)
            end
            c = c._next_sibling
          end
          total > 1 ? "text()[#{pos}]" : "text()"
        when COMMENT_NODE
          return "comment()" unless p
          pos = 0
          total = 0
          c = p._first_child
          while c
            if c._node_type == COMMENT_NODE
              total += 1
              pos = total if c.equal?(node)
            end
            c = c._next_sibling
          end
          total > 1 ? "comment()[#{pos}]" : "comment()"
        when PI_NODE
          "processing-instruction('#{node._name}')"
        else
          node._name.to_s
        end
      end

      def keywordify(keywords)
        case keywords
        when Enumerable
          keywords
        when String
          keywords.scan(/\S+/)
        else
          raise ArgumentError,
            "Keyword attributes must be passed as either a String or an Enumerable, but received #{keywords.class}"
        end
      end

      def _encode_serialized_output(out, encoding)
        out.encode(encoding, fallback: ->(ch) { "&##{ch.ord};" })
      rescue Encoding::ConverterNotFoundError, Encoding::InvalidByteSequenceError
        out.force_encoding(encoding)
      end

      def native_write_to(io, encoding, indentation, save_options)
        out = Pure::Serializer.serialize_to_string(self, encoding, indentation, save_options)
        if encoding
          enc = EncodingHandler.resolve_encoding(encoding)
          if enc && out.encoding != enc
            out = _encode_serialized_output(out, enc)
          end
        end
        io << out
        io
      end

      def to_format(save_option, options)
        options[:save_with] = save_option unless options[:save_with]
        serialize(options)
      end

      def write_format_to(save_option, io, options)
        options[:save_with] ||= save_option
        write_to(io, options)
      end

      def inspect_attributes
        [:name, :namespace, :attribute_nodes, :children]
      end
    end
  end
end

require_relative "node/save_options"
