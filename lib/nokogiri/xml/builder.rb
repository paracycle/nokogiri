# frozen_string_literal: true

module Nokogiri
  module XML
    class Builder
      include Nokogiri::ClassResolver

      DEFAULT_DOCUMENT_OPTIONS = { namespace_inheritance: true }.freeze

      attr_accessor :doc
      attr_accessor :parent
      attr_accessor :context
      attr_accessor :arity

      def self.with(root, &block)
        new({}, root, &block)
      end

      def initialize(options = {}, root = nil, &block)
        if root
          @doc = root.document
          @parent = root
        else
          @parent = @doc = related_class("Document").new
        end

        @context        = nil
        @arity          = nil
        @ns_prefix      = nil
        @tag_name_cache = Thread.current[:nokogiri_builder_tag_cache] || (Thread.current[:nokogiri_builder_tag_cache] = {})

        if options.empty?
          @doc.namespace_inheritance = true
        else
          @doc.namespace_inheritance = true unless options.key?(:namespace_inheritance)
          options.each do |k, v|
            @doc.send(:"#{k}=", v)
          end
        end

        return unless block

        @arity = block.arity
        if @arity <= 0
          @context = eval("self", block.binding)
          instance_eval(&block)
        else
          yield self
        end

        @parent = @doc
      end

      def text(string)
        insert(@doc.create_text_node(string))
      end

      def cdata(string)
        insert(@doc.create_cdata(string))
      end

      def comment(string)
        insert(@doc.create_comment(string))
      end

      def [](ns_prefix)
        @ns_prefix = ns_prefix.to_s
        self
      end

      def to_xml(*args)
        @doc.to_xml(*args)
      end

      def <<(string)
        @doc.fragment(string).children.each { |x| insert(x) }
      end

      def method_missing(method, *args, &block)
        if @context && @context.respond_to?(method)
          @context.send(method, *args, &block)
        else
          cache = @tag_name_cache
          tag = cache[method]
          unless tag
            s = method.name
            last_b = s.getbyte(s.bytesize - 1)
            tag = (last_b == 95 || last_b == 33) ? -s.byteslice(0, s.bytesize - 1) : s
            cache[method] = tag if cache.size < 4096
          end
          node = _create_element_fast(tag, args)
          bind_ns(node) if @ns_prefix
          insert(node, &block)
        end
      end

      private

      def _create_element_fast(tag, args)
        elm = Element._fast_new(@doc, tag, 0)
        @doc.decorate(elm) if @doc._has_decorators?

        i = 0
        alen = args.length
        while i < alen
          arg = args[i]
          if arg.is_a?(Hash)
            arg.each do |k, v|
              key = k.is_a?(Symbol) ? k.name : k.to_s
              if key.getbyte(0) == 120 && (key == "xmlns" || key.start_with?("xmlns:"))
                ns_name = key.bytesize == 5 ? nil : key.byteslice(6, key.bytesize - 6)
                elm.add_namespace_definition(ns_name, v)
              else
                elm[key] = v.to_s
              end
            end
          else
            s = arg.to_s
            elm._append_child_fast(Text._fast_new(@doc, s, 0)) unless s.empty?
          end
          i += 1
        end

        if (defs = elm._ns_defs)
          j = 0
          dlen = defs.length
          while j < dlen
            d = defs[j]
            if d.prefix.nil? || d.prefix.empty?
              elm._namespace = d
              break
            end
            j += 1
          end
        end

        elm
      end

      def bind_ns(node)
        prefix = @ns_prefix
        return if prefix.nil?

        cur = node
        while cur && !cur.equal?(@doc)
          if (defs = cur._ns_defs)
            i = 0
            dlen = defs.length
            while i < dlen
              if defs[i].prefix == prefix
                @ns_prefix = nil
                node.namespace = defs[i]
                return
              end
              i += 1
            end
          end
          cur = cur.equal?(node) ? @parent : cur._parent
        end

        @ns_prefix = nil
        raise ArgumentError, "Namespace prefix #{prefix.inspect} has not been defined"
      end

      def insert(node, &block)
        node = @parent.add_child(node)
        if block
          begin
            old_parent = @parent
            @parent = node
            @arity ||= block.arity
            if @arity <= 0
              instance_eval(&block)
            else
              yield(self)
            end
          ensure
            @parent = old_parent
          end
        end
        NodeBuilder.new(node, self)
      end

      class NodeBuilder # :nodoc:
        def initialize(node, doc_builder)
          @node = node
          @doc_builder = doc_builder
        end

        def []=(k, v)
          @node[k] = v
        end

        def [](k)
          @node[k]
        end

        def method_missing(method, *args, &block)
          opts = args.last.is_a?(Hash) ? args.pop : {}
          mstr = method.to_s
          last_b = mstr.getbyte(mstr.bytesize - 1)
          if last_b == 33 # '!'
            @node["id"] = mstr.byteslice(0, mstr.bytesize - 1)
            @node.content = args.first if args.first
          elsif last_b == 61 # '='
            @node[mstr.byteslice(0, mstr.bytesize - 1)] = args.first
          else
            existing = @node["class"]
            @node["class"] = existing ? "#{existing} #{mstr}" : mstr
            @node.content = args.first if args.first
          end

          opts.each do |k, v|
            ks = k.to_s
            existing = @node[ks]
            @node[ks] = existing ? "#{existing} #{v}" : v.to_s
          end

          if block
            old_parent = @doc_builder.parent
            @doc_builder.parent = @node

            arity = @doc_builder.arity || block.arity
            value = if arity <= 0
              @doc_builder.instance_eval(&block)
            else
              yield(@doc_builder)
            end

            @doc_builder.parent = old_parent
            return value
          end
          self
        end
      end
    end
  end
end
