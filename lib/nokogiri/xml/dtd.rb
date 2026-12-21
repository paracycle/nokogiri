# frozen_string_literal: true

module Nokogiri
  module XML
    class DTD < Nokogiri::XML::Node
      attr_reader :external_id
      attr_reader :system_id

      class << self
        def _fast_new(doc, name, external_id, system_id)
          dtd = allocate
          dtd._init_dtd(doc, name, external_id, system_id)
          dtd
        end
      end

      def _init_dtd(doc, name, external_id, system_id)
        _init_node(doc, DTD_NODE, name, nil, 0)
        @external_id = external_id
        @system_id   = system_id
        @notations   = {}
        @elements    = {}
        @entities    = {}
        @dtd_attrs   = {}
        self
      end

      def _register_notation(notation)
        @notations[notation.name] = notation
      end

      def _register_element(decl)
        @elements[decl.name] = decl
      end

      def _register_entity(decl)
        @entities[decl.name] = decl
      end

      def _has_entity?(name)
        @entities.key?(name)
      end

      def _notations_hash
        @notations
      end

      def _register_attribute(decl)
        @dtd_attrs[decl.name] = decl
      end

      def notations
        @notations.dup
      end

      def elements
        @elements.dup
      end

      def entities
        @entities.dup
      end

      def attributes
        @dtd_attrs.dup
      end

      def keys
        @dtd_attrs.keys
      end

      def each
        return to_enum(:each) unless block_given?

        @dtd_attrs.each do |key, value|
          yield([key, value])
        end
      end

      def validate(document)
        Pure::DtdValidator.validate(self, document)
      end

      def html_dtd?
        @name.casecmp("html").zero?
      end

      def html5_dtd?
        html_dtd? &&
          @external_id.nil? &&
          (@system_id.nil? || @system_id == "about:legacy-compat")
      end

      def _copy_node(level, new_parent_doc, _method_name, _ns_map = nil)
        target_doc = new_parent_doc || @document
        copy = self.class._fast_new(
          target_doc,
          @name ? @name.dup : nil,
          @external_id ? @external_id.dup : nil,
          @system_id ? @system_id.dup : nil,
        )
        if level != 0
          @notations.each_value { |n| copy._register_notation(n.dup) }
          @elements.each_value { |e| copy._register_element(e.dup(level, target_doc)) }
          @entities.each_value { |e| copy._register_entity(e.dup(level, target_doc)) }
          @dtd_attrs.each_value { |a| copy._register_attribute(a.dup(level, target_doc)) }
          c = @first_child
          while c
            copy._append_child_fast(c.dup(level, target_doc))
            c = c._next_sibling
          end
        end
        target_doc.decorate(copy) if target_doc && target_doc._has_decorators?
        copy
      end

      undef_method :attribute_nodes
      undef_method :values
      undef_method :content
      undef_method :namespace
      undef_method :namespace_definitions
      undef_method :line
      undef_method :line= if method_defined?(:line=)
    end
  end
end
