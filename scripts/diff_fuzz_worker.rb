#!/usr/bin/env ruby
# frozen_string_literal: true

# Long-lived child worker process for scripts/diff_fuzz.rb.
# Speaks newline-delimited JSON on stdin/stdout with base64-encoded binary inputs
# so arbitrary NUL, non-UTF-8, and invalid-encoding byte sequences survive cleanly.
#
# Usage:
#   ruby [--zjit] [-Ilib] scripts/diff_fuzz_worker.rb <mode>
# Modes:
#   native         - installed native Nokogiri gem (libxml2 / libxslt / libgumbo)
#   pure           - pure-Ruby Nokogiri from ROOT/lib
#   pure_fallback  - pure-Ruby Nokogiri with String#append_as_bytes removed (Ruby 3.2/3.3 BinaryBuffer::Fallback)
#   pure_ractor    - pure-Ruby Nokogiri executing each case inside concurrent Ractor.new workers

require "base64"
require "json"
require "stringio"

mode = ARGV.fetch(0) { "pure" }
ROOT = File.expand_path("..", __dir__)

if mode.start_with?("pure")
  lib_dir = File.join(ROOT, "lib")
  $LOAD_PATH.unshift(lib_dir) unless $LOAD_PATH.include?(lib_dir)

  if defined?(Gem)
    version_file = File.join(lib_dir, "nokogiri", "version", "constant.rb")
    version_file = File.join(lib_dir, "nokogiri", "version.rb") unless File.exist?(version_file)
    pure_version = if File.exist?(version_file)
      File.read(version_file)[/VERSION\s*=\s*"([^"]+)"/, 1] || "1.20.0.dev"
    else
      "1.20.0.dev"
    end

    gemspec_path = File.join(ROOT, "nokogiri.gemspec")
    gemspec_path = File.join(ROOT, "nokogiri-pure.gemspec") unless File.exist?(gemspec_path)

    spec = Gem::Specification.new do |s|
      s.name = "nokogiri"
      s.version = pure_version
      s.summary = "nokogiri-pure"
      s.authors = ["nokogiri-pure"]
      s.require_paths = ["lib"]
    end
    spec.loaded_from = gemspec_path
    spec.instance_variable_set(:@full_gem_path, ROOT)
    Gem.loaded_specs["nokogiri"] = spec
  end

  if mode == "pure_fallback" && String.method_defined?(:append_as_bytes)
    String.undef_method(:append_as_bytes)
  end
end

require "nokogiri"

is_pure = Nokogiri.respond_to?(:pure_ruby?) && Nokogiri.pure_ruby?
if mode == "native" && is_pure
  $stderr.puts("diff_fuzz_worker: expected native Nokogiri, loaded pure-Ruby instead")
  exit 2
elsif mode.start_with?("pure") && !is_pure
  $stderr.puts("diff_fuzz_worker: expected pure-Ruby Nokogiri, loaded native gem instead")
  exit 2
end

if mode == "pure_fallback" && Nokogiri::Pure::BinaryBuffer::HAS_APPEND_AS_BYTES
  $stderr.puts("diff_fuzz_worker: failed to force BinaryBuffer::Fallback")
  exit 2
end

module DiffFuzzWorker
  MAX_DOM_DEPTH = 400

  module TestDecorator
    def decorated_marker
      @decorated_marker_hits = (@decorated_marker_hits || 0) + 1
    end
  end

  class ChunkedIO
    def initialize(chunks)
      @chunks = chunks.dup
    end

    def read(len = nil, outbuf = nil)
      if @chunks.empty?
        if len
          outbuf&.clear
          return nil
        end
        if outbuf
          outbuf.clear
          return outbuf
        end
        return +""
      end

      chunk = @chunks.shift
      if len && chunk.bytesize > len
        @chunks.unshift(chunk.byteslice(len..-1))
        chunk = chunk.byteslice(0, len)
      end

      if outbuf
        outbuf.replace(chunk)
      else
        chunk
      end
    end
  end

  class XmlSaxCollector < Nokogiri::XML::SAX::Document
    attr_reader :events, :had_error, :error_messages

    def initialize
      super
      @events = []
      @had_error = false
      @error_messages = []
    end

    def start_document
      @events << ["sd"]
    end

    def end_document
      @events << ["ed"]
    end

    def xmldecl(version, encoding, standalone)
      @events << ["xd", version, encoding, standalone]
    end

    def start_element_namespace(name, attrs = [], prefix = nil, uri = nil, ns = [])
      attr_list = attrs.map { |a| [a.localname, a.prefix, a.uri, a.value] }
      ns_list = ns.map { |p, h| [p, h] }
      @events << ["se", name, attr_list, prefix, uri, ns_list]
    end

    def end_element_namespace(name, prefix = nil, uri = nil)
      @events << ["ee", name, prefix, uri]
    end

    def characters(str)
      if !@events.empty? && @events.last[0] == "ch"
        @events.last[1] = @events.last[1] + str
      else
        @events << ["ch", +str]
      end
    end

    def comment(str)
      @events << ["cm", str]
    end

    def cdata_block(str)
      @events << ["cd", str]
    end

    def processing_instruction(name, content)
      @events << ["pi", name, content]
    end

    def error(msg)
      @had_error = true
      @error_messages << msg if @error_messages.length < 5
    end
  end

  class Html4SaxCollector < Nokogiri::XML::SAX::Document
    attr_reader :events, :had_error

    def initialize
      super
      @events = []
      @had_error = false
    end

    def start_document
      @events << ["sd"]
    end

    def end_document
      @events << ["ed"]
    end

    def start_element(name, attrs = [])
      @events << ["se", name, attrs.map { |k, v| [k, v] }]
    end

    def end_element(name)
      @events << ["ee", name]
    end

    def characters(str)
      if !@events.empty? && @events.last[0] == "ch"
        @events.last[1] = @events.last[1] + str
      else
        @events << ["ch", +str]
      end
    end

    def comment(str)
      @events << ["cm", str]
    end

    def cdata_block(str)
      if !@events.empty? && @events.last[0] == "cd"
        @events.last[1] = @events.last[1] + str
      else
        @events << ["cd", +str]
      end
    end

    def error(_msg)
      @had_error = true
    end
  end

  module_function

  def encode_val(v)
    case v
    when String
      if v.encoding == Encoding::UTF_8 && v.valid_encoding?
        v
      else
        { "__b64__" => Base64.strict_encode64(v.b), "enc" => v.encoding.name }
      end
    when Array
      v.map { |x| encode_val(x) }
    when Hash
      out = {}
      v.each { |k, val| out[encode_val(k.to_s)] = encode_val(val) }
      out
    when Symbol
      v.to_s
    else
      v
    end
  end

  def decode_input(b64, enc_name = nil)
    raw = Base64.strict_decode64(b64)
    if enc_name && !enc_name.empty?
      raw.force_encoding(Encoding.find(enc_name))
    else
      raw.force_encoding(Encoding::UTF_8)
    end
    raw
  end

  def canonical_dom(node, depth = 0)
    return ["DEPTH_LIMIT"] if depth > MAX_DOM_DEPTH

    t = node.type
    case t
    when Nokogiri::XML::Node::DOCUMENT_NODE,
         Nokogiri::XML::Node::HTML_DOCUMENT_NODE,
         Nokogiri::XML::Node::DOCUMENT_FRAG_NODE
      children = node.children.map { |c| canonical_dom(c, depth + 1) }
      [t, node.name, children]
    when Nokogiri::XML::Node::ELEMENT_NODE
      ns = node.namespace
      ns_defs = node.namespace_definitions.map { |n| [n.prefix, n.href] }
      attrs = node.attribute_nodes.map do |a|
        ans = a.namespace
        [a.name, ans&.prefix, ans&.href, a.value]
      end
      children = node.children.map { |c| canonical_dom(c, depth + 1) }
      [t, node.name, ns&.prefix, ns&.href, ns_defs, attrs, children]
    when Nokogiri::XML::Node::DTD_NODE
      [t, node.name, node.external_id, node.system_id]
    when Nokogiri::XML::Node::PI_NODE
      [t, node.name, node.content]
    else
      [t, node.name, node.content]
    end
  end

  def slice_chunks(bytes, chunk_sizes)
    chunks = []
    pos = 0
    total = bytes.bytesize
    idx = 0
    while pos < total
      sz = chunk_sizes[idx % chunk_sizes.length]
      sz = 1 if sz.nil? || sz < 1
      chunks << bytes.byteslice(pos, sz)
      pos += sz
      idx += 1
    end
    chunks << bytes.byteslice(0, 0) if chunks.empty?
    chunks
  end

  def collect_tree_nodes(root)
    list = []
    stack = [root]
    while !stack.empty? && list.length < 256
      n = stack.pop
      list << n
      next if n.type == Nokogiri::XML::Node::ENTITY_DECL || n.type == Nokogiri::XML::Node::ENTITY_REF_NODE
      ch = n.children
      i = ch.length - 1
      while i >= 0
        stack << ch[i]
        i -= 1
      end
    end
    list
  end

  def canonical_node_path(node, doc)
    if node.is_a?(Nokogiri::XML::Namespace)
      return ["ns", node.prefix, node.href]
    end

    if node.type == Nokogiri::XML::Node::ATTRIBUTE_NODE
      parent = node.parent
      p_path = parent ? canonical_node_path(parent, doc) : []
      ans = node.namespace
      return ["attr", p_path, node.name, ans&.prefix, ans&.href]
    end

    chain = []
    cur = node
    steps = 0
    while cur && cur != doc && steps < MAX_DOM_DEPTH
      parent = cur.parent
      break unless parent

      idx = 0
      sib = parent.children.first
      found = false
      while sib
        if sib == cur
          found = true
          break
        end
        idx += 1
        sib = sib.next_sibling
      end
      chain << (found ? idx : -1)
      cur = parent
      steps += 1
    end
    chain.reverse
  end

  def encode_scalar(val)
    case val
    when Float
      if val.nan?
        ["float", "NaN"]
      elsif val.infinite?
        ["float", val > 0 ? "Inf" : "-Inf"]
      elsif val == 0.0
        ["float", (1.0 / val < 0) ? "-0.0" : "0.0"]
      else
        ["float", format("%.12g", val)]
      end
    when Integer
      ["float", format("%.12g", val.to_f)]
    when TrueClass, FalseClass
      ["bool", val]
    when String
      ["str", encode_val(val)]
    else
      ["other", val.class.name, val.to_s]
    end
  end

  def handle_layer1(req)
    sublayer = req["sublayer"]
    input = decode_input(req["input_b64"], req["input_enc"])
    parse_enc = req["parse_enc"]
    parse_opts = req["parse_opts"]
    save_opts = req["save_opts"]

    doc = case sublayer
    when "xml"
      if parse_opts
        Nokogiri::XML::Document.parse(input, nil, parse_enc, parse_opts)
      else
        Nokogiri::XML::Document.parse(input, nil, parse_enc)
      end
    when "html4"
      if parse_opts
        Nokogiri::HTML4::Document.parse(input, nil, parse_enc, parse_opts)
      else
        Nokogiri::HTML4::Document.parse(input, nil, parse_enc)
      end
    when "html5"
      Nokogiri::HTML5::Document.parse(input)
    when "xml_frag"
      Nokogiri::XML::DocumentFragment.parse(input)
    when "html4_frag"
      Nokogiri::HTML4::DocumentFragment.parse(input)
    when "html5_frag"
      Nokogiri::HTML5::DocumentFragment.parse(input)
    when "c14n"
      Nokogiri::XML::Document.parse(input, nil, parse_enc)
    else
      raise ArgumentError, "Unknown layer1 sublayer: #{sublayer}"
    end

    err_count = doc.respond_to?(:errors) ? doc.errors.length : 0
    dom = canonical_dom(doc)

    serialized = case sublayer
    when "xml", "xml_frag"
      if save_opts
        doc.to_xml(save_with: save_opts)
      else
        doc.to_xml
      end
    when "html4", "html4_frag"
      case req["save_method"]
      when "to_xhtml"
        doc.to_xhtml
      else
        save_opts ? doc.to_html(save_with: save_opts) : doc.to_html
      end
    when "html5", "html5_frag"
      doc.to_html
    when "c14n"
      c14n_opts = req["c14n_opts"] || {}
      mode_val = c14n_opts["mode"] || Nokogiri::XML::XML_C14N_1_0
      ns_list = c14n_opts["ns_list"]
      with_comments = c14n_opts["with_comments"] ? true : false
      doc.canonicalize(mode_val, ns_list, with_comments)
    end

    {
      "status" => "ok",
      "error_count" => err_count,
      "dom" => encode_val(dom),
      "serialized" => encode_val(serialized),
    }
  rescue StandardError => e
    {
      "status" => "error",
      "error_class" => e.class.name,
      "error_msg" => encode_val(e.message.to_s[0, 300]),
    }
  end

  def handle_layer2(req)
    sublayer = req["sublayer"]
    input = decode_input(req["input_b64"], req["input_enc"])
    chunk_sizes = req["chunk_sizes"] || [3]
    chunks = slice_chunks(input.b, chunk_sizes)

    case sublayer
    when "xml_push"
      collector = XmlSaxCollector.new
      parser = Nokogiri::XML::SAX::PushParser.new(collector)
      chunks.each { |c| parser << c }
      parser.finish
      {
        "status" => "ok",
        "had_error" => collector.had_error,
        "events" => encode_val(collector.events),
      }
    when "html4_push"
      collector = Html4SaxCollector.new
      parser = Nokogiri::HTML4::SAX::PushParser.new(collector)
      chunks.each { |c| parser << c }
      parser.finish
      {
        "status" => "ok",
        "had_error" => collector.had_error,
        "events" => encode_val(collector.events),
      }
    when "xml_reader_io"
      io = ChunkedIO.new(chunks)
      reader = Nokogiri::XML::Reader.from_io(io)
      rows = []
      reader.each do |node|
        rows << [
          node.node_type,
          node.depth,
          node.name,
          node.local_name,
          node.prefix,
          node.namespace_uri,
          node.value,
          node.empty_element?,
          node.attribute_hash.sort,
          node.namespaces.sort,
          node.attributes.sort,
        ]
        break if rows.length >= 2000
      end
      {
        "status" => "ok",
        "rows" => encode_val(rows),
      }
    else
      raise ArgumentError, "Unknown layer2 sublayer: #{sublayer}"
    end
  rescue StandardError => e
    {
      "status" => "error",
      "error_class" => e.class.name,
      "error_msg" => encode_val(e.message.to_s[0, 300]),
    }
  end

  def ancestor_of?(maybe_anc, node)
    cur = node
    steps = 0
    while cur && steps < MAX_DOM_DEPTH
      return true if cur == maybe_anc
      cur = cur.parent
      steps += 1
    end
    false
  end

  def handle_layer3(req)
    doc_kind = req["doc_kind"] || "xml"
    base_str = decode_input(req["base_b64"], "UTF-8")
    donor_str = decode_input(req["donor_b64"], "UTF-8")
    use_decorator = req["use_decorator"] ? true : false
    ops = req["ops"] || []

    doc = doc_kind == "html4" ? Nokogiri::HTML4::Document.parse(base_str) : Nokogiri::XML::Document.parse(base_str)
    donor = doc_kind == "html4" ? Nokogiri::HTML4::Document.parse(donor_str) : Nokogiri::XML::Document.parse(donor_str)

    if use_decorator
      doc.decorators(Nokogiri::XML::Node) << TestDecorator
      doc.decorate!
    end

    op_errors = []
    ops.each_with_index do |op, op_idx|
      nodes = collect_tree_nodes(doc)
      donor_nodes = collect_tree_nodes(donor)
      next if nodes.length < 2

      # Skip index 0 (Document) for element/node operations unless explicitly targeted
      target = nodes[1 + (op["target_idx"].to_i % (nodes.length - 1))]
      other = nodes[1 + (op["other_idx"].to_i % (nodes.length - 1))]
      donor_node = donor_nodes.length > 1 ? donor_nodes[1 + (op["donor_idx"].to_i % (donor_nodes.length - 1))] : nil

      begin
        case op["op"]
        when "add_child_el"
          # Skip mutating EntityReference directly: libxml2 aliases ent_ref->children into dtd->children
          if target.type != Nokogiri::XML::Node::ENTITY_REF_NODE
            el = doc.create_element(op["name"] || "n")
            el.content = op["text"] if op["text"]
            target.add_child(el)
          end
        when "add_child_text"
          if target.type != Nokogiri::XML::Node::ENTITY_REF_NODE
            target.add_child(doc.create_text_node(op["text"] || "t"))
          end
        when "add_child_comment"
          if target.type != Nokogiri::XML::Node::ENTITY_REF_NODE
            target.add_child(doc.create_comment(op["text"] || "c"))
          end
        when "add_child_cdata"
          if target.type != Nokogiri::XML::Node::ENTITY_REF_NODE
            target.add_child(doc.create_cdata(op["text"] || "cd"))
          end
        when "add_child_move"
          # Native ext/nokogiri/xml_node.c calls xmlUnlinkNode BEFORE checking cycles, corrupting doc mid-sequence
          if target.element? && other != target && !ancestor_of?(other, target)
            target.add_child(other)
          end
        when "add_child_donor"
          target.add_child(donor_node) if donor_node && target.element?
        when "add_prev_el"
          el = doc.create_element(op["name"] || "prev")
          target.add_previous_sibling(el) if target.parent && target.parent != doc
        when "add_next_el"
          el = doc.create_element(op["name"] || "nxt")
          target.add_next_sibling(el) if target.parent && target.parent != doc
        when "before_markup"
          target.before(op["markup"] || "<b/>") if target.parent && target.parent != doc
        when "after_markup"
          target.after(op["markup"] || "<a/>") if target.parent && target.parent != doc
        when "replace_markup"
          target.replace(op["markup"] || "<rep/>") if target.parent && target.parent != doc
        when "swap_markup"
          target.swap(op["markup"] || "<sw/>") if target.parent && target.parent != doc
        when "unlink"
          target.unlink if target.parent && target.parent != doc
        when "dup_attach"
          # Native Nokogiri 1.19.7 segfaults in noko_xml_document_pin_node on DTD#dup(1)
          if target.element? && other.type != Nokogiri::XML::Node::DTD_NODE
            depth_arg = op["deep"] ? 1 : 0
            copied = other.dup(depth_arg)
            target.add_child(copied)
          end
        when "set_attr"
          target[op["attr_name"] || "k"] = op["attr_val"] || "v" if target.element?
        when "remove_attr"
          if target.element?
            aname = op["attr_name"]
            if aname.nil? || aname.empty?
              first_a = target.attribute_nodes.first
              aname = first_a.name if first_a
            end
            target.remove_attribute(aname) if aname
          end
        when "add_ns_def"
          if target.element?
            target.add_namespace_definition(op["prefix"], op["href"] || "urn:ns")
          end
        when "set_ns"
          if target.element?
            ns = target.namespace_definitions.first
            target.namespace = ns if ns
          end
        when "set_content"
          if target.type != Nokogiri::XML::Node::ENTITY_REF_NODE && target.type != Nokogiri::XML::Node::ENTITY_DECL
            target.content = op["text"] || "txt"
          end
        when "set_inner_html"
          target.inner_html = op["markup"] || "<span>x</span>" if target.element?
        when "remove_namespaces"
          doc.remove_namespaces!
        end
      rescue StandardError => e
        op_errors << [op_idx, op["op"], e.class.name]
      end
    end

    decorator_count = 0
    if use_decorator
      collect_tree_nodes(doc).each do |n|
        decorator_count += 1 if n.is_a?(TestDecorator)
      end
    end

    serialized = doc_kind == "html4" ? doc.to_html : doc.to_xml
    {
      "status" => "ok",
      "op_errors" => op_errors,
      "decorator_count" => decorator_count,
      "dom" => encode_val(canonical_dom(doc)),
      "serialized" => encode_val(serialized),
    }
  rescue StandardError => e
    {
      "status" => "error",
      "error_class" => e.class.name,
      "error_msg" => encode_val(e.message.to_s[0, 300]),
    }
  end

  def handle_layer4(req)
    sublayer = req["sublayer"]
    doc_kind = req["doc_kind"] || "xml"
    doc_str = decode_input(req["doc_b64"], "UTF-8")
    query = req["query"]
    ns_map = req["ns_map"]
    ctx_idx = req["context_idx"].to_i

    doc = case doc_kind
    when "html4" then Nokogiri::HTML4::Document.parse(doc_str)
    when "html5" then Nokogiri::HTML5::Document.parse(doc_str)
    when "html4_frag" then Nokogiri::HTML4::DocumentFragment.parse(doc_str)
    when "html5_frag" then Nokogiri::HTML5::DocumentFragment.parse(doc_str)
    else Nokogiri::XML::Document.parse(doc_str)
    end

    nodes = collect_tree_nodes(doc)
    ctx = nodes[ctx_idx % nodes.length] || doc

    res = case sublayer
    when "css"
      ns_map ? ctx.css(query, ns_map) : ctx.css(query)
    when "xpath"
      ns_map ? ctx.xpath(query, ns_map) : ctx.xpath(query)
    else
      raise ArgumentError, "Unknown layer4 sublayer: #{sublayer}"
    end

    if res.is_a?(Nokogiri::XML::NodeSet)
      paths = res.map { |n| canonical_node_path(n, doc) }
      out = { "status" => "ok", "kind" => "nodeset", "paths" => encode_val(paths) }
      if sublayer == "css"
        first_node = ns_map ? ctx.at_css(query, ns_map) : ctx.at_css(query)
        out["at_path"] = first_node ? encode_val(canonical_node_path(first_node, doc)) : nil
        if ns_map.nil?
          elem_nodes = nodes.select { |n| n.type == Nokogiri::XML::Node::ELEMENT_NODE }.first(8)
          out["matches"] = elem_nodes.map { |n| n.matches?(query) }
        end
      end
      out
    else
      { "status" => "ok", "kind" => "scalar", "value" => encode_scalar(res) }
    end
  rescue StandardError => e
    {
      "status" => "error",
      "error_class" => e.class.name,
      "error_msg" => encode_val(e.message.to_s[0, 300]),
    }
  end

  def capture_str(s)
    {
      "b64" => Base64.strict_encode64(s.b),
      "enc" => s.encoding.name,
      "valid" => s.valid_encoding?,
    }
  end

  def handle_ruby_api(req)
    api = req["api"]
    raw = Base64.strict_decode64(req["input_b64"])
    input_enc = req["input_enc"] || "UTF-8"
    raw.force_encoding(Encoding.find(input_enc))
    src = req["as_io"] ? StringIO.new(raw) : raw
    parse_enc = req["parse_enc"]
    ser_enc = req["ser_enc"]

    doc = case api
    when "xml_parse"
      parse_enc ? Nokogiri::XML.parse(src, nil, parse_enc) : Nokogiri::XML.parse(src)
    when "xml_frag"
      Nokogiri::XML.fragment(src)
    when "html4_parse"
      parse_enc ? Nokogiri::HTML4.parse(src, nil, parse_enc) : Nokogiri::HTML4.parse(src)
    when "html4_frag"
      parse_enc ? Nokogiri::HTML4.fragment(src, parse_enc) : Nokogiri::HTML4.fragment(src)
    when "html4_read_memory"
      Nokogiri::HTML4::Document.read_memory(src, nil, parse_enc, Nokogiri::XML::ParseOptions::DEFAULT_HTML)
    when "html5_parse"
      parse_enc ? Nokogiri::HTML5.parse(src, nil, parse_enc) : Nokogiri::HTML5.parse(src)
    when "html5_frag"
      parse_enc ? Nokogiri::HTML5.fragment(src, parse_enc) : Nokogiri::HTML5.fragment(src)
    else
      raise ArgumentError, "Unknown ruby_api: #{api}"
    end

    is_xml = (api == "xml_parse" || api == "xml_frag")
    is_frag = doc.is_a?(Nokogiri::XML::DocumentFragment)
    doc_enc = is_frag ? doc.document.encoding : doc.encoding
    meta_enc = doc.respond_to?(:meta_encoding) ? doc.meta_encoding : nil

    out_default = capture_str(is_xml ? doc.to_xml : doc.to_html)

    out_enc = nil
    if !is_xml && ser_enc
      out_enc = begin
        { "ok" => capture_str(doc.to_html(encoding: ser_enc)) }
      rescue StandardError => e
        { "err" => e.class.name }
      end
    end

    node_htmls = nil
    if !is_xml && !is_frag
      node_htmls = []
      %w[head p div].each do |tag|
        n = doc.at_css(tag)
        next unless n

        node_htmls << [tag, capture_str(n.to_html)]
      end
    end

    {
      "status" => "ok",
      "doc_encoding" => encode_val(doc_enc),
      "meta_encoding" => encode_val(meta_enc),
      "dom" => encode_val(canonical_dom(doc)),
      "out_default" => out_default,
      "out_enc" => out_enc,
      "node_htmls" => node_htmls,
    }
  rescue StandardError => e
    {
      "status" => "error",
      "error_class" => e.class.name,
      "error_msg" => encode_val(e.message.to_s[0, 300]),
    }
  end

  def dispatch(req)
    case req["layer"]
    when "layer1" then handle_layer1(req)
    when "layer2" then handle_layer2(req)
    when "layer3" then handle_layer3(req)
    when "layer4" then handle_layer4(req)
    when "layer6" then handle_ruby_api(req)
    else
      { "status" => "error", "error_class" => "ArgumentError", "error_msg" => "Unknown layer: #{req["layer"]}" }
    end
  end

  def dispatch_ractor(req)
    json_req = JSON.generate(req).freeze
    workers = Array.new(2) do
      Ractor.new(json_req) do |payload|
        r = JSON.parse(payload)
        JSON.generate(DiffFuzzWorker.dispatch(r))
      end
    end
    outs = workers.map { |r| r.respond_to?(:value) ? r.value : r.take }
    parsed0 = JSON.parse(outs[0])
    parsed1 = JSON.parse(outs[1])
    if parsed0 != parsed1
      {
        "status" => "error",
        "error_class" => "RactorNondeterminismError",
        "error_msg" => "Two concurrent Ractors produced different results",
      }
    else
      parsed0
    end
  rescue StandardError => e
    {
      "status" => "error",
      "error_class" => e.class.name,
      "error_msg" => encode_val(e.message.to_s[0, 300]),
    }
  end
end

$stdout.sync = true
handshake = {
  "ready" => true,
  "mode" => mode,
  "version" => Nokogiri::VERSION,
  "pure_ruby" => is_pure,
  "uses_libxml" => Nokogiri.uses_libxml?,
  "fallback" => (is_pure ? !Nokogiri::Pure::BinaryBuffer::HAS_APPEND_AS_BYTES : false),
}
$stdout.puts(JSON.generate(handshake))

while (line = $stdin.gets)
  line = line.strip
  next if line.empty?

  req = JSON.parse(line)
  break if req["op"] == "quit"

  resp = if mode == "pure_ractor"
    DiffFuzzWorker.dispatch_ractor(req)
  else
    DiffFuzzWorker.dispatch(req)
  end
  $stdout.puts(JSON.generate(resp))
end
