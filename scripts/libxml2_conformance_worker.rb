#!/usr/bin/env ruby
# frozen_string_literal: true

# Persistent piped worker process for scripts/run_libxml2_conformance.rb.
# Speaks newline-delimited JSON on stdin/stdout so thousands of libxml2 and
# W3C xmlconf files execute in seconds with clean isolation between Native
# Nokogiri (libxml2/libxslt) and Pure-Ruby Nokogiri.
#
# Usage:
#   ruby [--zjit] [-Ilib] scripts/libxml2_conformance_worker.rb <native|pure>

require "base64"
require "json"

# Redirect $stdout to $stderr during require/execution so stray prints never
# corrupt the NDJSON protocol; write responses exclusively to PROTOCOL_OUT.
PROTOCOL_OUT = $stdout.dup
PROTOCOL_OUT.binmode
PROTOCOL_OUT.sync = true
$stdout.reopen($stderr)
$stdout.sync = true
$stdin.binmode

mode = ARGV.fetch(0) { "pure" }
ROOT = File.expand_path("..", __dir__)

if mode == "pure"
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
end

require "nokogiri"

is_pure = Nokogiri.respond_to?(:pure_ruby?) && Nokogiri.pure_ruby?
if mode == "native" && is_pure
  $stderr.puts("libxml2_conformance_worker: expected native Nokogiri, loaded pure-Ruby instead")
  exit 2
elsif mode == "pure" && !is_pure
  $stderr.puts("libxml2_conformance_worker: expected pure-Ruby Nokogiri, loaded native gem instead")
  exit 2
end

module Libxml2ConformanceWorker
  MAX_DOM_DEPTH = 1000
  MAX_READER_ROWS = 50_000
  PUSH_CHUNK_SIZES = [7, 13, 1, 29, 3, 64].freeze

  C14N_MODES = {
    "1_0" => Nokogiri::XML::XML_C14N_1_0,
    "1_1" => Nokogiri::XML::XML_C14N_1_1,
    "exc_1_0" => Nokogiri::XML::XML_C14N_EXCLUSIVE_1_0,
  }.freeze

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
      @error_messages << msg.to_s[0, 200] if @error_messages.length < 5
    end
  end

  @schema_cache = {}
  @rng_cache = {}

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

  def format_error(e)
    {
      "status" => "error",
      "error_class" => e.class.name,
      "error_msg" => encode_val(e.message.to_s[0, 300]),
    }
  end

  def serialize_errors(errs, limit = 8)
    Array(errs).first(limit).map do |e|
      {
        "message" => encode_val(e.to_s.strip[0, 240]),
        "level" => e.respond_to?(:level) ? e.level : nil,
        "domain" => e.respond_to?(:domain) ? e.domain : nil,
        "code" => e.respond_to?(:code) ? e.code : nil,
        "warning" => e.respond_to?(:warning?) ? e.warning? : false,
        "fatal" => e.respond_to?(:fatal?) ? e.fatal? : false,
      }
    end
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
    when Nokogiri::XML::Node::ENTITY_REF_NODE
      [t, node.name]
    else
      content = begin
        node.content
      rescue StandardError
        nil
      end
      [t, node.name, content]
    end
  end

  def slice_chunks(bytes, chunk_sizes = PUSH_CHUNK_SIZES)
    chunks = []
    pos = 0
    total = bytes.bytesize
    idx = 0
    while pos < total
      sz = chunk_sizes[idx % chunk_sizes.length]
      chunks << bytes.byteslice(pos, sz)
      pos += sz
      idx += 1
    end
    chunks << bytes.byteslice(0, 0) if chunks.empty?
    chunks
  end

  def canonical_node_path(node, doc)
    if node.is_a?(Nokogiri::XML::Namespace)
      return ["ns", node.prefix, node.href]
    end

    if node == doc
      return ["doc"]
    end

    if node.type == Nokogiri::XML::Node::ATTRIBUTE_NODE
      parent = node.parent
      p_path = parent ? canonical_node_path(parent, doc) : []
      ans = node.namespace
      return ["attr", p_path, node.name, ans&.prefix, ans&.href, node.value]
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
    ["node", chain.reverse, node.type, node.name]
  end

  def encode_xpath_result(val, doc)
    case val
    when Nokogiri::XML::NodeSet
      paths = val.map { |n| canonical_node_path(n, doc) }
      { "kind" => "nodeset", "length" => val.length, "nodes" => encode_val(paths) }
    when Float
      repr = if val.nan?
        "NaN"
      elsif val.infinite?
        val > 0 ? "Inf" : "-Inf"
      elsif val == 0.0
        (1.0 / val < 0) ? "-0.0" : "0.0"
      else
        format("%.12g", val)
      end
      { "kind" => "float", "value" => repr }
    when Integer
      { "kind" => "float", "value" => format("%.12g", val.to_f) }
    when TrueClass, FalseClass
      { "kind" => "bool", "value" => val }
    when String
      { "kind" => "string", "value" => encode_val(val) }
    else
      { "kind" => "other", "class" => val.class.name, "value" => encode_val(val.to_s) }
    end
  end

  # --- Handlers ---

  # Suite 1 & 2: Core XML / Errors (strict + recover + optional noent)
  def handle_xml_parse(req)
    path = req["path"]
    bytes = File.binread(path)
    old10 = req["old10"] ? true : false
    run_noent = req["run_noent"] ? true : false

    strict_res = begin
      doc = Nokogiri::XML::Document.parse(bytes, path) do |c|
        c.strict.nonet
        c.old10 if old10
      end
      non_warn = doc.errors.reject { |e| e.respond_to?(:warning?) && e.warning? }
      {
        "status" => "ok",
        "error_count" => doc.errors.length,
        "non_warning_error_count" => non_warn.length,
        "errors" => serialize_errors(non_warn, 5),
      }
    rescue StandardError => e
      format_error(e)
    end

    recover_res = begin
      doc = Nokogiri::XML::Document.parse(bytes, path) do |c|
        c.recover.nonet
        c.old10 if old10
      end
      non_warn = doc.errors.reject { |e| e.respond_to?(:warning?) && e.warning? }
      {
        "status" => "ok",
        "encoding" => encode_val(doc.encoding),
        "error_count" => doc.errors.length,
        "non_warning_error_count" => non_warn.length,
        "errors" => serialize_errors(non_warn, 5),
        "dom" => encode_val(canonical_dom(doc)),
        "serialized" => encode_val(doc.to_xml),
      }
    rescue StandardError => e
      format_error(e)
    end

    out = {
      "status" => "ok",
      "strict" => strict_res,
      "recover" => recover_res,
    }

    if run_noent
      noent_res = begin
        doc = Nokogiri::XML::Document.parse(bytes, path) do |c|
          c.recover.noent.nonet
          c.old10 if old10
        end
        non_warn = doc.errors.reject { |e| e.respond_to?(:warning?) && e.warning? }
        {
          "status" => "ok",
          "error_count" => doc.errors.length,
          "non_warning_error_count" => non_warn.length,
          "dom" => encode_val(canonical_dom(doc)),
          "serialized" => encode_val(doc.to_xml),
        }
      rescue StandardError => e
        format_error(e)
      end
      out["noent"] = noent_res
    end

    out
  rescue StandardError => e
    format_error(e)
  end

  # Suite 3: DTD Validation (dtdload.dtdattr + doc.validate, plus dtdvalid parse-time check)
  def handle_dtd_validate(req)
    path = req["path"]
    bytes = File.binread(path)

    main_res = begin
      doc = Nokogiri::XML::Document.parse(bytes, path) do |c|
        c.recover.dtdload.dtdattr.nonet
      end
      parse_errs = doc.errors.reject { |e| e.respond_to?(:warning?) && e.warning? }
      val_errs = doc.validate
      val_non_warn = val_errs.nil? ? nil : val_errs.reject { |e| e.respond_to?(:warning?) && e.warning? }
      valid = parse_errs.empty? && (val_non_warn.nil? || val_non_warn.empty?)
      {
        "status" => "ok",
        "parse_error_count" => parse_errs.length,
        "parse_errors" => serialize_errors(parse_errs, 5),
        "has_dtd" => !val_errs.nil?,
        "validate_error_count" => val_non_warn ? val_non_warn.length : 0,
        "validate_errors" => serialize_errors(val_non_warn || [], 5),
        "valid" => valid,
        "dom" => encode_val(canonical_dom(doc)),
        "serialized" => encode_val(doc.to_xml),
      }
    rescue StandardError => e
      format_error(e)
    end

    dtdvalid_res = begin
      doc2 = Nokogiri::XML::Document.parse(bytes, path) do |c|
        c.recover.dtdload.dtdattr.dtdvalid.nonet
      end
      errs2 = doc2.errors.reject { |e| e.respond_to?(:warning?) && e.warning? }
      {
        "status" => "ok",
        "error_count" => errs2.length,
        "valid" => errs2.empty?,
        "errors" => serialize_errors(errs2, 5),
      }
    rescue StandardError => e
      format_error(e)
    end

    {
      "status" => "ok",
      "validate" => main_res,
      "dtdvalid" => dtdvalid_res,
    }
  rescue StandardError => e
    format_error(e)
  end

  # Suite 4: HTML4 Parser
  def handle_html4_parse(req)
    path = req["path"]
    bytes = File.binread(path)
    doc = Nokogiri::HTML4::Document.parse(bytes, path)
    {
      "status" => "ok",
      "encoding" => encode_val(doc.encoding),
      "error_count" => doc.errors.length,
      "dom" => encode_val(canonical_dom(doc)),
      "serialized" => encode_val(doc.to_html),
    }
  rescue StandardError => e
    format_error(e)
  end

  # Suite 5: Streaming XML (SAX::Parser, SAX::PushParser chunked, XML::Reader)
  def handle_streaming(req)
    path = req["path"]
    bytes = File.binread(path)

    sax_res = begin
      collector = XmlSaxCollector.new
      parser = Nokogiri::XML::SAX::Parser.new(collector)
      parser.parse_memory(bytes)
      {
        "status" => "ok",
        "had_error" => collector.had_error,
        "error_messages" => encode_val(collector.error_messages),
        "events" => encode_val(collector.events),
      }
    rescue StandardError => e
      format_error(e)
    end

    push_res = begin
      collector = XmlSaxCollector.new
      parser = Nokogiri::XML::SAX::PushParser.new(collector)
      slice_chunks(bytes).each { |ch| parser << ch }
      parser.finish
      {
        "status" => "ok",
        "had_error" => collector.had_error,
        "error_messages" => encode_val(collector.error_messages),
        "events" => encode_val(collector.events),
      }
    rescue StandardError => e
      format_error(e)
    end

    reader_res = begin
      reader = Nokogiri::XML::Reader.from_memory(bytes, path)
      rows = []
      truncated = false
      err_info = nil
      begin
        reader.each do |node|
          attrs = begin
            node.attribute_hash.sort
          rescue StandardError
            []
          end
          ns = begin
            node.namespaces.sort
          rescue StandardError
            []
          end
          rows << [
            node.node_type,
            node.depth,
            node.name,
            node.local_name,
            node.prefix,
            node.namespace_uri,
            node.value,
            node.empty_element?,
            attrs,
            ns,
          ]
          if rows.length >= MAX_READER_ROWS
            truncated = true
            break
          end
        end
      rescue Nokogiri::XML::SyntaxError => se
        err_info = { "error_class" => se.class.name, "error_msg" => encode_val(se.message.to_s[0, 240]) }
      end
      {
        "status" => "ok",
        "raised" => err_info,
        "truncated" => truncated,
        "rows" => encode_val(rows),
      }
    rescue StandardError => e
      format_error(e)
    end

    {
      "status" => "ok",
      "sax_parser" => sax_res,
      "sax_push" => push_res,
      "xml_reader" => reader_res,
    }
  rescue StandardError => e
    format_error(e)
  end

  # Suite 6a: XPath batch over a single document (or empty doc for standalone exprs)
  def handle_xpath_batch(req)
    doc_path = req["doc_path"]
    exprs = req["exprs"] || []

    doc = if doc_path
      bytes = File.binread(doc_path)
      Nokogiri::XML::Document.parse(bytes, doc_path) do |c|
        c.recover.dtdload.dtdattr.noent.nonet
      end
    else
      Nokogiri::XML::Document.new
    end

    ctx_node = (doc_path && doc.root) ? doc.root : doc

    results = exprs.map do |expr|
      begin
        val = ctx_node.xpath(expr)
        { "status" => "ok", "result" => encode_xpath_result(val, doc) }
      rescue StandardError => e
        format_error(e)
      end
    end

    { "status" => "ok", "results" => results }
  rescue StandardError => e
    format_error(e)
  end

  # Suite 6b: C14N (whole-doc + optional xpath-filtered)
  def handle_c14n(req)
    xml_path = req["xml_path"]
    xpath_path = req["xpath_path"]
    ns_path = req["ns_path"]
    mode = C14N_MODES.fetch(req["mode"])
    with_comments = req["with_comments"] ? true : false

    bytes = File.binread(xml_path)
    doc = Nokogiri::XML::Document.parse(bytes, xml_path) do |c|
      c.recover.dtdload.dtdattr.noent.nowarning.nonet
    end

    ns_list = if ns_path && File.exist?(ns_path)
      raw_ns = File.read(ns_path).strip
      raw_ns = raw_ns[1..-2] if raw_ns.start_with?("'") && raw_ns.end_with?("'") && raw_ns.length >= 2
      raw_ns.empty? ? nil : raw_ns.split(",")
    end

    whole_res = begin
      out = doc.canonicalize(mode, ns_list, with_comments)
      { "status" => "ok", "output" => encode_val(out) }
    rescue StandardError => e
      format_error(e)
    end

    xpath_res = nil
    if xpath_path && File.exist?(xpath_path)
      xpath_res = begin
        xdoc = Nokogiri::XML::Document.parse(File.binread(xpath_path), xpath_path) do |c|
          c.recover.dtdattr.noent.nonet
        end
        xnode = xdoc.root
        ns_map = {}
        xnode.namespace_definitions.each { |n| ns_map[n.prefix] = n.href if n.prefix }
        nodeset = doc.xpath(xnode.content, ns_map)
        inc_nodes = {}
        inc_ns = {}
        nodeset.each do |n|
          if n.is_a?(Nokogiri::XML::Namespace)
            inc_ns[[n.prefix, n.href]] = true
          else
            inc_nodes[n] = true
          end
        end
        out = doc.canonicalize(mode, ns_list, with_comments) do |node, parent|
          if node.is_a?(Nokogiri::XML::Namespace)
            inc_ns.key?([node.prefix, node.href]) && (!parent || inc_nodes.key?(parent))
          else
            inc_nodes.key?(node)
          end
        end
        { "status" => "ok", "nodeset_len" => nodeset.length, "output" => encode_val(out) }
      rescue StandardError => e
        format_error(e)
      end
    end

    {
      "status" => "ok",
      "whole" => whole_res,
      "xpath" => xpath_res,
    }
  rescue StandardError => e
    format_error(e)
  end

  # Suite 6c: XInclude
  def handle_xinclude(req)
    path = req["path"]
    bytes = File.binread(path)
    doc = Nokogiri::XML::Document.parse(bytes, path) { |c| c.recover.nonet }
    xinc_err = nil
    begin
      doc.do_xinclude
    rescue StandardError => e
      xinc_err = format_error(e)
    end
    {
      "status" => "ok",
      "xinclude_error" => xinc_err,
      "error_count" => doc.errors.length,
      "errors" => serialize_errors(doc.errors, 5),
      "dom" => encode_val(canonical_dom(doc)),
      "serialized" => encode_val(doc.to_xml),
    }
  rescue StandardError => e
    format_error(e)
  end

  # Suite 6d: W3C XSD
  def compile_xsd(schema_path)
    return @schema_cache[schema_path] if @schema_cache.key?(schema_path)

    # Keep cache bounded
    @schema_cache.clear if @schema_cache.size >= 32
    entry = begin
      sdoc = Nokogiri::XML::Document.parse(File.binread(schema_path), schema_path) { |c| c.strict.nonet }
      schema = Nokogiri::XML::Schema.from_document(sdoc)
      { ok: true, schema: schema }
    rescue StandardError => e
      { ok: false, error: format_error(e) }
    end
    @schema_cache[schema_path] = entry
  end

  def handle_xsd(req)
    schema_path = req["schema_path"]
    xml_path = req["xml_path"]

    compiled = compile_xsd(schema_path)
    unless compiled[:ok]
      return {
        "status" => "ok",
        "compile_ok" => false,
        "compile_error" => compiled[:error],
      }
    end

    schema = compiled[:schema]
    doc = Nokogiri::XML::Document.parse(File.binread(xml_path), xml_path) { |c| c.recover.nonet }
    errs = schema.validate(doc)
    valid = schema.valid?(doc)
    {
      "status" => "ok",
      "compile_ok" => true,
      "valid" => valid,
      "error_count" => errs.length,
      "errors" => serialize_errors(errs, 5),
    }
  rescue StandardError => e
    format_error(e)
  end

  # Suite 6e: RELAX NG
  def compile_rng(schema_path)
    return @rng_cache[schema_path] if @rng_cache.key?(schema_path)

    @rng_cache.clear if @rng_cache.size >= 32
    entry = begin
      rdoc = Nokogiri::XML::Document.parse(File.binread(schema_path), schema_path) { |c| c.strict.nonet }
      rng = Nokogiri::XML::RelaxNG.from_document(rdoc)
      { ok: true, schema: rng }
    rescue StandardError => e
      { ok: false, error: format_error(e) }
    end
    @rng_cache[schema_path] = entry
  end

  def handle_relaxng(req)
    schema_path = req["schema_path"]
    xml_path = req["xml_path"]

    compiled = compile_rng(schema_path)
    unless compiled[:ok]
      return {
        "status" => "ok",
        "compile_ok" => false,
        "compile_error" => compiled[:error],
      }
    end

    rng = compiled[:schema]
    doc = Nokogiri::XML::Document.parse(File.binread(xml_path), xml_path) do |c|
      c.recover.dtdload.dtdattr.noent.nonet
    end
    errs = rng.validate(doc)
    valid = rng.valid?(doc)
    {
      "status" => "ok",
      "compile_ok" => true,
      "valid" => valid,
      "error_count" => errs.length,
      "errors" => serialize_errors(errs, 5),
    }
  rescue StandardError => e
    format_error(e)
  end

  # Suite 7 helper: Parse xmlconf.xml catalog cleanly using Nokogiri
  def handle_parse_xmlconf_catalog(req)
    catalog_path = req["catalog_path"]
    xmlconf_dir = File.dirname(catalog_path)
    doc = Nokogiri::XML::Document.parse(File.binread(catalog_path), catalog_path) do |c|
      c.recover.noent.dtdload.nonet
    end

    tests = []
    doc.xpath("//TEST").each do |t|
      bases = []
      profile = nil
      cur = t
      while cur && cur.element?
        b = cur["xml:base"]
        bases.unshift(b) if b && !b.empty?
        profile ||= cur["PROFILE"] if cur.name == "TESTCASES" && cur["PROFILE"] && !cur["PROFILE"].empty?
        cur = cur.parent
      end
      rel = File.join(*bases, t["URI"].to_s)
      full = File.join(xmlconf_dir, rel)
      if !File.exist?(full) && rel.include?("eduni/namespaces/misc/")
        alt_rel = rel.sub("eduni/namespaces/misc/", "eduni/misc/")
        alt_full = File.join(xmlconf_dir, alt_rel)
        if File.exist?(alt_full)
          rel = alt_rel
          full = alt_full
        end
      end

      tests << {
        "id" => t["ID"].to_s,
        "type" => t["TYPE"].to_s,
        "uri" => rel,
        "path" => full,
        "exists" => File.exist?(full),
        "recommendation" => t["RECOMMENDATION"],
        "version" => t["VERSION"],
        "edition" => t["EDITION"],
        "entities" => t["ENTITIES"],
        "sections" => t["SECTIONS"],
        "profile" => profile,
      }
    end

    { "status" => "ok", "tests" => encode_val(tests) }
  rescue StandardError => e
    format_error(e)
  end

  # Suite 7: Single W3C xmlconf test
  def handle_xmlconf_test(req)
    path = req["path"]
    type = req["type"]
    entities = req["entities"]
    old10 = req["old10"] ? true : false
    bytes = File.binread(path)
    load_ents = entities != "none"

    # Pass 1: STRICT parse (+ DTDLOAD/NOENT/OLD10), and for valid/invalid also DTDATTR + doc.validate
    strict_res = begin
      doc = Nokogiri::XML::Document.parse(bytes, path) do |c|
        c.strict.nonet.nowarning
        if type == "valid" || type == "invalid"
          c.dtdload.dtdattr
          c.noent if load_ents
        elsif load_ents
          c.dtdload.noent
        end
        c.old10 if old10
      end
      parse_errs = doc.errors.reject { |e| e.respond_to?(:warning?) && e.warning? }
      out = {
        "status" => "ok",
        "well_formed" => true,
        "parse_error_count" => parse_errs.length,
        "parse_errors" => serialize_errors(parse_errs, 3),
      }
      if type == "valid" || type == "invalid"
        ve = doc.validate
        v_non_warn = ve.nil? ? [] : ve.reject { |e| e.respond_to?(:warning?) && e.warning? }
        out["validate_error_count"] = v_non_warn.length
        out["validate_errors"] = serialize_errors(v_non_warn, 3)
        out["valid_via_validate"] = parse_errs.empty? && v_non_warn.empty?
      end
      out
    rescue Nokogiri::XML::SyntaxError => se
      {
        "status" => "syntax_error",
        "well_formed" => false,
        "error_class" => se.class.name,
        "error_msg" => encode_val(se.message.to_s[0, 240]),
      }
    rescue StandardError => e
      format_error(e)
    end

    # Pass 2 (for valid/invalid): parse-time DTDVALID (matching libxml2/runxmlconf.c!)
    dtdvalid_res = nil
    if type == "valid" || type == "invalid"
      dtdvalid_res = begin
        doc2 = Nokogiri::XML::Document.parse(bytes, path) do |c|
          c.strict.nonet.dtdvalid.nowarning
          c.dtdload.noent if load_ents
          c.old10 if old10
        end
        errs2 = doc2.errors.reject { |e| e.respond_to?(:warning?) && e.warning? }
        {
          "status" => "ok",
          "well_formed" => true,
          "error_count" => errs2.length,
          "errors" => serialize_errors(errs2, 3),
          "valid" => errs2.empty?,
        }
      rescue Nokogiri::XML::SyntaxError => se
        {
          "status" => "syntax_error",
          "well_formed" => false,
          "error_class" => se.class.name,
          "error_msg" => encode_val(se.message.to_s[0, 240]),
        }
      rescue StandardError => e
        format_error(e)
      end
    end

    {
      "status" => "ok",
      "strict" => strict_res,
      "dtdvalid" => dtdvalid_res,
    }
  rescue StandardError => e
    format_error(e)
  end

  def dispatch(req)
    case req["op"]
    when "ping"
      { "status" => "ok", "pong" => true }
    when "xml_parse"
      handle_xml_parse(req)
    when "dtd_validate"
      handle_dtd_validate(req)
    when "html4_parse"
      handle_html4_parse(req)
    when "streaming"
      handle_streaming(req)
    when "xpath_batch"
      handle_xpath_batch(req)
    when "c14n"
      handle_c14n(req)
    when "xinclude"
      handle_xinclude(req)
    when "xsd"
      handle_xsd(req)
    when "relaxng"
      handle_relaxng(req)
    when "parse_xmlconf_catalog"
      handle_parse_xmlconf_catalog(req)
    when "xmlconf_test"
      handle_xmlconf_test(req)
    else
      { "status" => "error", "error_class" => "ArgumentError", "error_msg" => "Unknown op: #{req["op"]}" }
    end
  end
end

# Handshake
PROTOCOL_OUT.puts(JSON.generate({
  "ready" => true,
  "mode" => mode,
  "pure_ruby" => is_pure,
  "nokogiri_version" => Nokogiri::VERSION,
  "libxml_version" => Nokogiri::VERSION_INFO.dig("libxml", "loaded"),
  "libxslt_version" => Nokogiri::VERSION_INFO.dig("libxslt", "loaded"),
  "ruby_description" => RUBY_DESCRIPTION,
}))

while (line = $stdin.gets)
  line = line.strip
  next if line.empty?

  req = begin
    JSON.parse(line)
  rescue JSON::ParserError => e
    PROTOCOL_OUT.puts(JSON.generate({ "status" => "error", "error_class" => "JSON::ParserError", "error_msg" => e.message }))
    next
  end

  break if req["op"] == "quit"

  resp = begin
    Libxml2ConformanceWorker.dispatch(req)
  rescue SystemStackError => e
    {
      "status" => "crash",
      "error_class" => "SystemStackError",
      "error_msg" => "#{e.message} @ #{Array(e.backtrace).first(3).join(" <- ")}",
    }
  end
  PROTOCOL_OUT.puts(JSON.generate(resp))
end
