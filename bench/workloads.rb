# frozen_string_literal: true

require_relative "fixtures"

module BenchWorkloads
  Workload = Struct.new(:id, :name, :category, :unit, :setup, :run)

  def self.eager_full_walk(doc)
    elem_bytes = 0
    attr_bytes = 0
    text_bytes = 0
    stack = [doc]
    while (n = stack.pop)
      if n.element?
        elem_bytes += n.name.bytesize
        n.attribute_nodes.each do |a|
          attr_bytes += a.name.bytesize + a.value.bytesize
        end
      elsif n.text? || n.cdata?
        text_bytes += n.content.bytesize
      end
      c = n.child
      while c
        stack << c
        c = c.next_sibling
      end
    end
    elem_bytes + attr_bytes + text_bytes
  end

  def self.sibling_walk(doc)
    elems = 0
    text_bytes = 0
    stack = [doc]
    while (n = stack.pop)
      if n.element?
        elems += 1
      elsif n.text?
        text_bytes += n.text.bytesize
      end
      c = n.child
      while c
        stack << c
        c = c.next_sibling
      end
    end
    elems + text_bytes
  end

  def self.all
    @all ||= [
      # --- XML Parse ---
      Workload.new(
        "xml_parse_small",
        "XML Parse Small (~5KB)",
        "XML Parse",
        "ops/s",
        -> { BenchFixtures.xml_small },
        ->(xml) { Nokogiri::XML(xml).root.name.bytesize },
      ),
      Workload.new(
        "xml_parse_large",
        "XML Parse Large (~500KB)",
        "XML Parse",
        "ops/s",
        -> { BenchFixtures.xml_large },
        ->(xml) { Nokogiri::XML(xml).root.name.bytesize },
      ),
      Workload.new(
        "xml_parse_high_entropy",
        "XML Parse High-Entropy (~1MB unique UTF-8/entities)",
        "XML Parse",
        "ops/s",
        -> { BenchFixtures.xml_high_entropy },
        ->(xml) { Nokogiri::XML(xml).root.name.bytesize },
      ),
      Workload.new(
        "xml_parse_5mb",
        "XML Parse 5MB (~3,650 orders)",
        "XML Parse",
        "ops/s",
        -> { BenchFixtures.xml_5mb },
        ->(xml) { Nokogiri::XML(xml).root.name.bytesize },
      ),
      Workload.new(
        "xml_parse_keep_live",
        "XML Parse 500KB Keep-10-Live (GC pressure)",
        "XML Parse",
        "ops/s",
        -> { [BenchFixtures.xml_large, Array.new(10), [0]] },
        lambda do |ctx|
          xml, ring, idx = ctx
          doc = Nokogiri::XML(xml)
          ring[idx[0] % 10] = doc
          idx[0] += 1
          doc.root.name.bytesize
        end,
      ),
      Workload.new(
        "xml_parse_eager_walk",
        "XML Parse 5MB + Full Eager Walk (tags/attrs/text)",
        "XML Parse",
        "ops/s",
        -> { BenchFixtures.xml_5mb },
        ->(xml) { BenchWorkloads.eager_full_walk(Nokogiri::XML(xml)) },
      ),
      Workload.new(
        "xml_parse_real_slow_xpath",
        "XML Parse Real Upstream slow-xpath.xml (~1.8MB)",
        "XML Parse",
        "ops/s",
        -> { BenchFixtures.slow_xpath_xml },
        ->(xml) { Nokogiri::XML(xml).root.name.bytesize },
      ),

      # --- HTML Parse ---
      Workload.new(
        "html4_parse_real",
        "HTML4 Parse Real Upstream tlm.html (~69KB)",
        "HTML Parse",
        "ops/s",
        -> { BenchFixtures.html4_medium },
        ->(html) { Nokogiri::HTML4(html).root.name.bytesize },
      ),
      Workload.new(
        "html5_parse_medium",
        "HTML5 Parse Medium (~100KB)",
        "HTML Parse",
        "ops/s",
        -> { BenchFixtures.html5_medium },
        ->(html) { Nokogiri::HTML5(html).root.name.bytesize },
      ),
      Workload.new(
        "html5_parse_high_entropy",
        "HTML5 Parse High-Entropy (~500KB unique tokens)",
        "HTML Parse",
        "ops/s",
        -> { BenchFixtures.html5_high_entropy },
        ->(html) { Nokogiri::HTML5(html).root.name.bytesize },
      ),
      Workload.new(
        "html5_parse_3mb_walk",
        "HTML5 Parse 3MB + Full Eager Walk (tags/attrs/text)",
        "HTML Parse",
        "ops/s",
        -> { BenchFixtures.html5_3mb },
        ->(html) { BenchWorkloads.eager_full_walk(Nokogiri::HTML5(html)) },
      ),

      # --- Serialization ---
      Workload.new(
        "xml_serialize_repetitive",
        "XML Serialize Repetitive (~50KB to_xml)",
        "Serialization",
        "ops/s",
        -> { Nokogiri::XML(BenchFixtures.xml_50kb) },
        ->(doc) { doc.to_xml.bytesize },
      ),
      Workload.new(
        "xml_serialize_high_entropy",
        "XML Serialize High-Entropy (~1MB unique attrs to_xml)",
        "Serialization",
        "ops/s",
        -> { Nokogiri::XML(BenchFixtures.xml_high_entropy) },
        ->(doc) { doc.to_xml(save_with: Nokogiri::XML::Node::SaveOptions::AS_XML).bytesize },
      ),
      Workload.new(
        "html5_serialize",
        "HTML5 Serialize (~100KB to_html)",
        "Serialization",
        "ops/s",
        -> { Nokogiri::HTML5(BenchFixtures.html5_medium) },
        ->(doc) { doc.to_html.bytesize },
      ),

      # --- DOM ---
      Workload.new(
        "dom_walk_siblings",
        "DOM Tree Walk (child / next_sibling)",
        "DOM",
        "ops/s",
        -> { Nokogiri::XML(BenchFixtures.xml_medium) },
        ->(doc) { BenchWorkloads.sibling_walk(doc) },
      ),
      Workload.new(
        "dom_mutate",
        "DOM Mutation (add_child/before/after/unlink/attrs)",
        "DOM",
        "ops/s",
        -> { nil },
        lambda do |_|
          doc = Nokogiri::XML::Document.new
          root = Nokogiri::XML::Node.new("root", doc)
          doc.root = root

          nodes = []
          i = 0
          while i < 40
            item = Nokogiri::XML::Node.new("item", doc)
            item["id"] = "n#{i}"
            item["class"] = (i % 2 == 0) ? "even" : "odd"
            item.content = "Item #{i}"
            root.add_child(item)
            nodes << item
            i += 1
          end

          j = 0
          while j < 10
            target = nodes[j * 4]
            before_node = Nokogiri::XML::Node.new("before", doc)
            before_node["ref"] = target["id"]
            target.add_previous_sibling(before_node)

            after_node = Nokogiri::XML::Node.new("after", doc)
            after_node["ref"] = target["id"]
            target.add_next_sibling(after_node)

            target["class"] = "updated"
            target.delete("id")
            j += 1
          end

          k = 0
          while k < nodes.length
            nodes[k].unlink if (k % 2 == 1)
            k += 1
          end

          root.children.length
        end,
      ),

      # --- Selectors ---
      Workload.new(
        "css_html4_large",
        "CSS Selectors on 300KB HTML4 (no HTML5 local-name-is)",
        "Selectors",
        "ops/s",
        -> { Nokogiri::HTML4(BenchFixtures.html4_large) },
        lambda do |doc|
          doc.css("div.post a").length +
            doc.css("div.post table tr td").length +
            doc.css("div.post > p > b").length
        end,
      ),
      Workload.new(
        "css_15k_uncached",
        "CSS 15K-Node HTML5 (2,000 rotating uncached selectors)",
        "Selectors",
        "ops/s",
        lambda do
          doc = Nokogiri::HTML5(BenchFixtures.html5_15k)
          qs = Array.new(2000) do |i|
            "article#card-#{(i % 1000) + 1}[data-status*='a'][data-category]:not(.nonexistent-#{i}) span.price"
          end
          [doc, qs, [0]]
        end,
        lambda do |ctx|
          doc, qs, idx = ctx
          q = qs[idx[0] % qs.length]
          idx[0] += 1
          doc.css(q).length
        end,
      ),

      # --- XPath ---
      Workload.new(
        "xpath_15k_complex",
        "XPath 15K-Node XML (axes, functions, predicates)",
        "XPath",
        "ops/s",
        -> { Nokogiri::XML(BenchFixtures.xml_15k) },
        lambda do |doc|
          doc.xpath("//xmlns:item[contains(xmlns:title, 'PRO') and number(xmlns:price) > 100]").length +
            doc.xpath("//xmlns:item[@status='backorder']/following-sibling::xmlns:item[1]/ancestor::xmlns:order/@id").length
        end,
      ),
      Workload.new(
        "xpath_15k_uncached",
        "XPath 15K-Node XML (2,000 rotating uncached queries)",
        "XPath",
        "ops/s",
        lambda do
          doc = Nokogiri::XML(BenchFixtures.xml_15k)
          qs = Array.new(2000) do |i|
            "//xmlns:item[contains(xmlns:title, 'PRO') and number(xmlns:price) > #{50 + (i % 100) + (i * 0.0001)}]"
          end
          [doc, qs, [0]]
        end,
        lambda do |ctx|
          doc, qs, idx = ctx
          q = qs[idx[0] % qs.length]
          idx[0] += 1
          doc.xpath(q).length
        end,
      ),

      # --- Streaming ---
      Workload.new(
        "xml_sax_v2",
        "XML SAX v2 Streaming (start_element_namespace, ~100KB)",
        "Streaming",
        "ops/s",
        lambda do
          handler_class = Class.new(Nokogiri::XML::SAX::Document) do
            attr_reader :total

            def initialize
              @total = 0
            end

            def start_element_namespace(_name, attrs = [], _prefix = nil, _uri = nil, _ns = [])
              @total += 1 + attrs.length
            end

            def characters(str)
              @total += str.bytesize
            end
          end
          [BenchFixtures.xml_medium, handler_class]
        end,
        lambda do |ctx|
          xml, handler_class = ctx
          handler = handler_class.new
          Nokogiri::XML::SAX::Parser.new(handler).parse(xml)
          handler.total
        end,
      ),
      Workload.new(
        "xml_reader_attrs",
        "XML::Reader Reading node.attributes (~100KB)",
        "Streaming",
        "ops/s",
        -> { BenchFixtures.xml_medium },
        lambda do |xml|
          total = 0
          Nokogiri::XML::Reader(xml).each do |node|
            nt = node.node_type
            if nt == Nokogiri::XML::Reader::TYPE_ELEMENT
              total += node.name.bytesize
              node.attributes.each { |k, v| total += k.bytesize + v.bytesize }
            elsif nt == Nokogiri::XML::Reader::TYPE_TEXT
              val = node.value
              total += val.bytesize if val
            end
          end
          total
        end,
      ),

      # --- Validation & Transform ---
      Workload.new(
        "xsd_validate",
        "W3C XSD Validate (~100KB PO with po.xsd)",
        "Validation & Transform",
        "ops/s",
        -> { [Nokogiri::XML::Schema(BenchFixtures.po_xsd), Nokogiri::XML(BenchFixtures.po_xml_100kb)] },
        ->(ctx) { ctx[0].validate(ctx[1]).length },
      ),
      Workload.new(
        "relaxng_validate",
        "RELAX NG Validate (~100KB Address Book)",
        "Validation & Transform",
        "ops/s",
        -> { [Nokogiri::XML::RelaxNG(BenchFixtures.address_book_rlx), Nokogiri::XML(BenchFixtures.address_book_xml_100kb)] },
        ->(ctx) { ctx[0].validate(ctx[1]).length },
      ),
      Workload.new(
        "xslt_transform",
        "XSLT 1.0 Transform (~100KB XML, sort/templates/predicates)",
        "Validation & Transform",
        "ops/s",
        -> { [Nokogiri::XSLT(BenchFixtures.heavy_xslt), Nokogiri::XML(BenchFixtures.xml_medium)] },
        ->(ctx) { ctx[0].transform(ctx[1]).to_html.bytesize },
      ),

      # --- Builder ---
      Workload.new(
        "xml_builder",
        "XML::Builder Construction (500 items)",
        "Builder",
        "ops/s",
        -> { nil },
        lambda do |_|
          builder = Nokogiri::XML::Builder.new(encoding: "UTF-8") do |xml|
            xml.catalog(version: "2.0") do
              xml.comment "Generated via XML::Builder"
              i = 0
              while i < 500
                xml.product(id: "P#{i + 1}", status: (i % 2 == 0) ? "active" : "draft") do
                  xml.name "Product #{i + 1} & Bundle"
                  xml.price format("%.2f", 19.99 + (i % 200)), currency: "USD"
                  xml.tags do
                    xml.tag "ruby"
                    xml.tag "zjit"
                  end
                  xml.cdata "Raw <payload> #{i}" if (i % 10 == 0)
                end
                i += 1
              end
            end
          end
          builder.doc.root.children.length
        end,
      ),
    ].freeze
  end

  def self.find(id)
    all.find { |w| w.id == id }
  end
end
