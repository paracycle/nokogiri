#!/usr/bin/env ruby
# frozen_string_literal: true

# Persistent piped worker process for scripts/run_libxslt_conformance.rb.
# Speaks newline-delimited JSON on stdin/stdout so hundreds of GNOME libxslt
# stylesheet/document pairs execute quickly with clean subprocess isolation
# between Native Nokogiri (libxslt) and Pure-Ruby Nokogiri.
#
# Usage:
#   ruby [--zjit] [-Ilib] scripts/libxslt_conformance_worker.rb <native|pure>

require "base64"
require "fileutils"
require "json"
require "tmpdir"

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
  $stderr.puts("libxslt_conformance_worker: expected native Nokogiri, loaded pure-Ruby instead")
  exit 2
elsif mode == "pure" && !is_pure
  $stderr.puts("libxslt_conformance_worker: expected pure-Ruby Nokogiri, loaded native gem instead")
  exit 2
end

module LibxsltConformanceWorker
  XSLT_NS = "http://www.w3.org/1999/XSL/Transform"
  MAX_MSG_LEN = 400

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
    bt = Array(e.backtrace).first(3).map { |line| line.sub(%r{\A.*/lib/}, "lib/") }
    msg = e.message.to_s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace).strip[0, MAX_MSG_LEN]
    {
      "error_class" => e.class.name,
      "error_msg" => msg,
      "backtrace" => bt,
    }
  end

  def extract_output_meta(xsl_doc)
    meta = {
      "method" => nil,
      "encoding" => nil,
      "indent" => nil,
      "omit_xml_decl" => nil,
      "has_xsl_message" => false,
    }
    return meta unless xsl_doc && xsl_doc.root

    xsl_doc.root.children.each do |child|
      next unless child.element?
      next unless child.namespace && child.namespace.href == XSLT_NS
      next unless child.name == "output"

      meta["method"] = child["method"] if child["method"]
      meta["encoding"] = child["encoding"] if child["encoding"]
      meta["indent"] = child["indent"] if child["indent"]
      meta["omit_xml_decl"] = child["omit-xml-declaration"] if child["omit-xml-declaration"]
    end

    # Quick check for <xsl:message> anywhere in the stylesheet
    begin
      msgs = xsl_doc.xpath(".//xsl:message", "xsl" => XSLT_NS)
      meta["has_xsl_message"] = !msgs.empty?
    rescue StandardError
      meta["has_xsl_message"] = false
    end

    meta
  rescue StandardError
    meta
  end

  def run_in_scratch(create_out_dir: false)
    Dir.mktmpdir("nokogiri-libxslt-case-") do |tmp|
      Dir.mkdir(File.join(tmp, "out")) if create_out_dir
      Dir.chdir(tmp) { yield(tmp) }
    end
  end

  def collect_written_files(dir)
    files = {}
    Dir.glob(File.join(dir, "**", "*")).sort.each do |path|
      next unless File.file?(path)

      rel = path.delete_prefix("#{dir}/")
      files[rel] = encode_val(File.binread(path))
    end
    files
  end

  def handle_xslt_case(req)
    xsl_path = req["xsl_path"]
    xml_path = req["xml_path"]
    params = Array(req["params"])
    capture_written = req["capture_written_files"] ? true : false
    create_out_dir = req["create_out_dir"] ? true : false

    xsl_bytes = File.binread(xsl_path)
    xml_bytes = File.binread(xml_path)

    run_in_scratch(create_out_dir: create_out_dir) do |scratch_dir|
      # Stage 1: Parse stylesheet XML with real file URL + compile stylesheet
      xsl_doc = nil
      output_meta = nil
      sheet = nil
      compile_error = nil

      begin
        xsl_doc = Nokogiri::XML::Document.parse(
          xsl_bytes,
          xsl_path,
          nil,
          Nokogiri::XML::ParseOptions::DEFAULT_XSLT
        )
        output_meta = extract_output_meta(xsl_doc)
        sheet = Nokogiri::XSLT::Stylesheet.parse_stylesheet_doc(xsl_doc)
      rescue StandardError => e
        compile_error = format_error(e)
      end

      unless compile_error.nil?
        return {
          "status" => "ok",
          "output_meta" => output_meta,
          "compile_ok" => false,
          "compile_error" => compile_error,
          "transform_ok" => nil,
          "serialize_ok" => nil,
        }
      end

      # Stage 2: Parse source XML with real file URL + transform
      result_doc = nil
      transform_error = nil

      begin
        xml_doc = Nokogiri::XML::Document.parse(
          xml_bytes,
          xml_path,
          nil,
          Nokogiri::XML::ParseOptions::DEFAULT_XSLT
        )
        result_doc = sheet.transform(xml_doc, params)
      rescue StandardError => e
        transform_error = format_error(e)
      end

      unless transform_error.nil?
        return {
          "status" => "ok",
          "output_meta" => output_meta,
          "compile_ok" => true,
          "transform_ok" => false,
          "transform_error" => transform_error,
          "serialize_ok" => nil,
        }
      end

      # Stage 3: Serialize transformed result document
      serialized = nil
      serialize_error = nil

      begin
        serialized = sheet.serialize(result_doc)
      rescue StandardError => e
        serialize_error = format_error(e)
      end

      unless serialize_error.nil?
        return {
          "status" => "ok",
          "output_meta" => output_meta,
          "compile_ok" => true,
          "transform_ok" => true,
          "result_doc_class" => result_doc.class.name,
          "result_doc_encoding" => encode_val(result_doc.encoding),
          "serialize_ok" => false,
          "serialize_error" => serialize_error,
        }
      end

      resp = {
        "status" => "ok",
        "output_meta" => output_meta,
        "compile_ok" => true,
        "transform_ok" => true,
        "result_doc_class" => result_doc.class.name,
        "result_doc_encoding" => encode_val(result_doc.encoding),
        "serialize_ok" => true,
        "output" => encode_val(serialized),
        "output_bytesize" => serialized.bytesize,
        "output_encoding" => serialized.encoding.name,
      }

      if capture_written
        resp["written_files"] = collect_written_files(scratch_dir)
      end

      resp
    end
  rescue StandardError => e
    {
      "status" => "error",
    }.merge(format_error(e))
  end

  def dispatch(req)
    case req["op"]
    when "ping"
      { "status" => "ok", "pong" => true }
    when "xslt_case"
      handle_xslt_case(req)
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
    LibxsltConformanceWorker.dispatch(req)
  rescue SystemStackError => e
    {
      "status" => "crash",
      "error_class" => "SystemStackError",
      "error_msg" => "#{e.message} @ #{Array(e.backtrace).first(3).join(" <- ")}",
    }
  rescue NoMemoryError => e
    {
      "status" => "crash",
      "error_class" => "NoMemoryError",
      "error_msg" => e.message.to_s[0, 300],
    }
  end
  PROTOCOL_OUT.puts(JSON.generate(resp))
end
