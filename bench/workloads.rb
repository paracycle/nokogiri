# frozen_string_literal: true

require_relative "fixtures"

module BenchWorkloads
  Workload = Struct.new(:id, :name, :category, :unit, :setup, :run)

  def self.all
    @all ||= [
      Workload.new(
        "xml_parse_small",
        "XML Parse Small (~5KB)",
        "XML Parse",
        "ops/s",
        -> { BenchFixtures.xml_small },
        ->(xml) { Nokogiri::XML(xml) },
      ),
      Workload.new(
        "xml_parse_medium",
        "XML Parse Medium (~100KB)",
        "XML Parse",
        "ops/s",
        -> { BenchFixtures.xml_medium },
        ->(xml) { Nokogiri::XML(xml) },
      ),
      Workload.new(
        "xml_parse_large",
        "XML Parse Large (~500KB)",
        "XML Parse",
        "ops/s",
        -> { BenchFixtures.xml_large },
        ->(xml) { Nokogiri::XML(xml) },
      ),
      Workload.new(
        "html4_parse",
        "HTML4 Parse (~50KB)",
        "HTML Parse",
        "ops/s",
        -> { BenchFixtures.html4_medium },
        ->(html) { Nokogiri::HTML4(html) },
      ),
      Workload.new(
        "html5_parse_small",
        "HTML5 Parse Small (~10KB)",
        "HTML Parse",
        "ops/s",
        -> { BenchFixtures.html5_small },
        ->(html) { Nokogiri::HTML5(html) },
      ),
      Workload.new(
        "html5_parse_medium",
        "HTML5 Parse Medium (~100KB)",
        "HTML Parse",
        "ops/s",
        -> { BenchFixtures.html5_medium },
        ->(html) { Nokogiri::HTML5(html) },
      ),
      Workload.new(
        "dom_traverse",
        "DOM Tree Walk & Text Extraction",
        "DOM",
        "ops/s",
        -> { Nokogiri::XML(BenchFixtures.xml_medium) },
        lambda do |doc|
          elems = 0
          text_bytes = 0
          doc.traverse do |node|
            if node.element?
              elems += 1
            elsif node.text?
              text_bytes += node.text.bytesize
            end
          end
          elems + text_bytes
        end,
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
      Workload.new(
        "css_simple",
        "CSS Selectors (tag, .class, #id, descendant)",
        "Selectors",
        "ops/s",
        -> { Nokogiri::HTML5(BenchFixtures.html5_medium) },
        lambda do |doc|
          doc.css("article").length +
            doc.css(".card-title").length +
            doc.css("#featured-item").length +
            doc.css("section.catalog article a").length
        end,
      ),
      Workload.new(
        "css_complex",
        "CSS Selectors (child >, attr [k=v], :nth-child, combinators)",
        "Selectors",
        "ops/s",
        -> { Nokogiri::HTML5(BenchFixtures.html5_medium) },
        lambda do |doc|
          doc.css("main > section.catalog > article.product-card[data-status='active'] > div.meta span.price").length +
            doc.css("table.data-grid tbody > tr:nth-child(2n+1) > td[data-col='total']").length +
            doc.css("ul.tags > li.tag + li.tag").length
        end,
      ),
      Workload.new(
        "xpath_simple",
        "XPath Simple (//tag[@attr='val'], descendant & predicates)",
        "XPath",
        "ops/s",
        -> { Nokogiri::XML(BenchFixtures.xml_medium) },
        lambda do |doc|
          doc.xpath("//xmlns:item[@status='active']").length +
            doc.xpath("//xmlns:order[@region='us-east']/xmlns:customer/xmlns:name").length
        end,
      ),
      Workload.new(
        "xpath_complex",
        "XPath Complex (axes, functions, unions, nested predicates)",
        "XPath",
        "ops/s",
        -> { Nokogiri::XML(BenchFixtures.xml_medium) },
        lambda do |doc|
          doc.xpath("//xmlns:order[count(.//xmlns:item[@status='active']) >= 2]/xmlns:items/xmlns:item[contains(@sku, 'PRO') and position() <= 3]/xmlns:price | //xmlns:order[@priority='high']/xmlns:customer/xmlns:name[starts-with(., 'Customer')]").length +
            doc.xpath("//xmlns:item[@status='backorder']/following-sibling::xmlns:item[1]/ancestor::xmlns:order/@id").length
        end,
      ),
      Workload.new(
        "xml_sax",
        "XML SAX Streaming Parse (~100KB)",
        "Streaming",
        "ops/s",
        lambda do
          handler_class = Class.new(Nokogiri::XML::SAX::Document) do
            attr_reader :elements, :text_bytes

            def initialize
              @elements = 0
              @text_bytes = 0
            end

            def start_element(_name, _attrs = [])
              @elements += 1
            end

            def characters(str)
              @text_bytes += str.bytesize
            end
          end
          [BenchFixtures.xml_medium, handler_class]
        end,
        lambda do |ctx|
          xml, handler_class = ctx
          handler = handler_class.new
          Nokogiri::XML::SAX::Parser.new(handler).parse(xml)
          handler.elements + handler.text_bytes
        end,
      ),
      Workload.new(
        "xml_reader",
        "XML Pull Reader Streaming (~100KB)",
        "Streaming",
        "ops/s",
        -> { BenchFixtures.xml_medium },
        lambda do |xml|
          elems = 0
          text_bytes = 0
          Nokogiri::XML::Reader(xml).each do |node|
            nt = node.node_type
            if nt == Nokogiri::XML::Reader::TYPE_ELEMENT
              elems += 1
              node.name
              node.attribute("status")
            elsif nt == Nokogiri::XML::Reader::TYPE_TEXT
              val = node.value
              text_bytes += val.bytesize if val
            end
          end
          elems + text_bytes
        end,
      ),
      Workload.new(
        "xml_serialize",
        "XML Serialization (to_xml)",
        "Serialization",
        "ops/s",
        -> { Nokogiri::XML(BenchFixtures.xml_medium) },
        ->(doc) { doc.to_xml.bytesize },
      ),
      Workload.new(
        "html5_serialize",
        "HTML5 Serialization (to_html)",
        "Serialization",
        "ops/s",
        -> { Nokogiri::HTML5(BenchFixtures.html5_medium) },
        ->(doc) { doc.to_html.bytesize },
      ),
      Workload.new(
        "xml_builder",
        "XML::Builder Document Construction",
        "Builder",
        "ops/s",
        -> { nil },
        lambda do |_|
          builder = Nokogiri::XML::Builder.new(encoding: "UTF-8") do |xml|
            xml.catalog(version: "2.0") do
              xml.comment "Generated via XML::Builder"
              i = 0
              while i < 60
                xml.product(id: "P#{i + 1}", status: (i % 2 == 0) ? "active" : "draft") do
                  xml.name "Product #{i + 1} & Bundle"
                  xml.price format("%.2f", 19.99 + i), currency: "USD"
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
