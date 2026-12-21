#!/usr/bin/env ruby
# frozen_string_literal: true

# Persistent two-process differential testing & fuzzing harness comparing
# Pure-Ruby Nokogiri against Native Nokogiri (libxml2 / libxslt / libgumbo)
# across all 5 differential layers, with deterministic --seed and built-in
# automatic delta-minimization (--shrink).
#
# 100% portable: zero hardcoded machine paths.
#
# Usage:
#   ruby scripts/diff_fuzz.rb [options]
#   ruby scripts/diff_fuzz.rb --seed 42 --seconds 180 --corpus path/to/files
#   ruby scripts/diff_fuzz.rb --seed 42 --iterations 2000 --layers xml,html4,xpath,dom_seq

require "base64"
require "fileutils"
require "json"
require "open3"
require "optparse"
require "rbconfig"
require "set"
require "time"

ROOT = File.expand_path("..", __dir__)
WORKER_SCRIPT = File.join(__dir__, "diff_fuzz_worker.rb")
PURE_LIB = File.join(ROOT, "lib")
TRACKED_METRICS_DIR = File.join(ROOT, "metrics")
METRICS_DIR = begin
  env_dir = ENV["NOKOGIRI_METRICS_DIR"]
  env_dir && !env_dir.empty? ? File.expand_path(env_dir) : TRACKED_METRICS_DIR
end
DEFAULT_RECORD_PATH = File.join(METRICS_DIR, "fuzzing.json")
DEFAULT_RUBY = ENV.fetch("RUBY_HEAD", RbConfig.ruby)

CAMPAIGN_BASE_CASES = 73_000
CAMPAIGN_BUGS_FIXED = 36
CAMPAIGN_FILES_FIXED = 18

LAYER_METADATA = {
  "xml" => { name: "XML Document", notes: "XML 1.0 parse + DOM + to_xml/C14N differential" },
  "html4" => { name: "HTML4 Document", notes: "HTML4 parse + DOM + to_html differential" },
  "html5" => { name: "HTML5 Document", notes: "WHATWG HTML5 parse + DOM + to_html vs libgumbo" },
  "xml_frag" => { name: "XML Fragment", notes: "XML::DocumentFragment parse & serialize differential" },
  "html4_frag" => { name: "HTML4 Fragment", notes: "HTML4::DocumentFragment parse & serialize differential" },
  "html5_frag" => { name: "HTML5 Fragment", notes: "HTML5::DocumentFragment parse & serialize differential" },
  "c14n" => { name: "C14N 1.0 / 1.1", notes: "Inclusive & Exclusive Canonical XML differential" },
  "xml_push" => { name: "XML SAX PushParser", notes: "Random chunk-split streaming SAX::PushParser differential" },
  "html4_push" => { name: "HTML4 SAX PushParser", notes: "Random chunk-split HTML4::SAX::PushParser differential" },
  "xml_reader_io" => { name: "XML::Reader (IO)", notes: "Streaming pull XML::Reader cursor differential" },
  "dom_seq" => { name: "DOM Mutation Sequences", notes: "Stateful node add/move/unlink/dup/decorator sequences" },
  "css" => { name: "CSS Selectors", notes: "Complex CSS3/leading-combinator selector matching (.css/.at_css/.matches?) on Document/Element/Fragment" },
  "xpath" => { name: "XPath 1.0 Queries", notes: "Axes, predicates, functions & namespaces differential" },
  "ruby_api" => { name: "Ruby Wrappers & Dirty Encodings", notes: "Invalid UTF-8, ASCII-8BIT/ISO-8859-1/Win-1252/UTF-16, StringIO, read_memory, meta_encoding & to_html(encoding:)" },
  "self_diff" => { name: "Self-Diff (ZJIT / Fallback / Ractor)", notes: "--zjit vs interpreter, BinaryBuffer::Fallback & concurrent Ractor parity" },
}.freeze

ALL_SUBLAYERS = %w[
  xml html4 html5 xml_frag html4_frag html5_frag c14n
  xml_push html4_push xml_reader_io
  dom_seq
  css xpath
  ruby_api
  self_diff
].freeze

VERIFICATION_LAYERS = %w[
  xml html4 html5 xml_frag html4_frag html5_frag c14n
  xml_push html4_push xml_reader_io
  dom_seq
  css xpath
  ruby_api
  self_diff
].freeze

LAYER_ALIASES = {
  "all" => ALL_SUBLAYERS,
  "verify" => VERIFICATION_LAYERS,
  "layer1" => %w[xml html4 html5 xml_frag html4_frag html5_frag c14n],
  "layer2" => %w[xml_push html4_push xml_reader_io],
  "layer3" => %w[dom_seq],
  "layer4" => %w[css xpath],
  "layer5" => %w[self_diff],
  "layer6" => %w[ruby_api],
}.freeze

# XML ParseOptions bitmask values (identical in libxml2 & pure-Ruby Nokogiri)
module ParseOptBits
  STRICT       = 0
  RECOVER      = 1 << 0
  NOENT        = 1 << 1
  DTDLOAD      = 1 << 2
  DTDATTR      = 1 << 3
  NOERROR      = 1 << 5
  NOWARNING    = 1 << 6
  NOBLANKS     = 1 << 8
  NONET        = 1 << 11
  NOCDATA      = 1 << 14
  DEFAULT_XML  = RECOVER | NONET
  DEFAULT_HTML = RECOVER | NOERROR | NOWARNING | NONET
end

# SaveOptions bitmask values (exact match to Nokogiri::XML::Node::SaveOptions)
module SaveOptBits
  FORMAT         = 1 << 0
  NO_DECLARATION = 1 << 1
  NO_EMPTY_TAGS  = 1 << 2
  NO_XHTML       = 1 << 3
  AS_XHTML       = 1 << 4
  AS_XML         = 1 << 5
  AS_HTML        = 1 << 6
end

class PersistentWorker
  attr_reader :mode, :handshake

  def initialize(ruby_bin:, jit_flags:, mode:, timeout: 5.0)
    @ruby_bin = ruby_bin
    @jit_flags = jit_flags
    @mode = mode
    @timeout = timeout
    @extra_env = {}
    @stdin = nil
    @stdout = nil
    @stderr = nil
    @wait_thr = nil
    @handshake = nil
    spawn_worker!(initial: true)
  end

  def attempt_spawn(env)
    close
    cmd = [@ruby_bin, *@jit_flags]
    cmd << "-I#{PURE_LIB}" if @mode.start_with?("pure")
    cmd << WORKER_SCRIPT
    cmd << @mode

    @stdin, @stdout, @stderr, @wait_thr = env.empty? ? Open3.popen3(*cmd) : Open3.popen3(env, *cmd)
    @stdin.sync = true
    @stdout.binmode
    @stdin.binmode

    ready = IO.select([@stdout], nil, nil, 15.0)
    unless ready
      err = drain_stderr
      kill_worker!
      return "timed out during startup. stderr=#{err}"
    end

    line = @stdout.gets
    unless line
      err = drain_stderr
      kill_worker!
      return "exited during startup. stderr=#{err}"
    end

    @handshake = JSON.parse(line)
    unless @handshake["ready"]
      err = drain_stderr
      kill_worker!
      return "bad handshake: #{line.inspect} stderr=#{err}"
    end
    nil
  end

  def spawn_worker!(initial: false)
    err = attempt_spawn(@extra_env)
    return if err.nil?

    if initial && @mode == "native" && err =~ /lib(?:e)?xslt\.so/
      nix_lib = Dir.glob("/nix/store/*-libxslt-*/lib").select { |d| File.exist?(File.join(d, "libexslt.so.0")) }.sort.last
      if nix_lib
        cur_ld = ENV["LD_LIBRARY_PATH"].to_s
        merged = cur_ld.empty? ? nix_lib : "#{nix_lib}:#{cur_ld}"
        @extra_env["LD_LIBRARY_PATH"] = merged
        err2 = attempt_spawn(@extra_env)
        return if err2.nil?
        err = err2
      end
    end

    raise "Worker #{@mode} #{err}"
  end

  def call(req, timeout: @timeout)
    spawn_worker! unless alive?

    payload = JSON.generate(req)
    @stdin.puts(payload)

    ready = IO.select([@stdout], nil, nil, timeout)
    unless ready
      err = drain_stderr
      kill_worker!
      return { "status" => "timeout", "error_class" => "Timeout", "error_msg" => "Timed out after #{timeout}s", "stderr" => err }
    end

    line = @stdout.gets
    unless line
      err = drain_stderr
      status_code = @wait_thr ? @wait_thr.value.exitstatus : nil
      kill_worker!
      return {
        "status" => "crash",
        "error_class" => "WorkerCrash",
        "error_msg" => "Worker #{@mode} crashed (exit=#{status_code.inspect})",
        "stderr" => err,
      }
    end

    JSON.parse(line)
  rescue IOError, Errno::EPIPE, Errno::ECONNRESET, JSON::ParserError => e
    err = drain_stderr
    kill_worker!
    {
      "status" => "crash",
      "error_class" => e.class.name,
      "error_msg" => e.message.to_s[0, 300],
      "stderr" => err,
    }
  end

  def alive?
    @wait_thr && @wait_thr.alive? && @stdin && !@stdin.closed? && @stdout && !@stdout.closed?
  end

  def close
    return unless @wait_thr

    begin
      @stdin.puts('{"op":"quit"}') if @stdin && !@stdin.closed?
    rescue StandardError
      nil
    end
    begin
      @stdin&.close
    rescue StandardError
      nil
    end
    begin
      @wait_thr.join(1.0)
    rescue StandardError
      nil
    end
    kill_worker!
  end

  private

  def drain_stderr
    return "" unless @stderr && !@stderr.closed?

    buf = +""
    while IO.select([@stderr], nil, nil, 0.02)
      chunk = @stderr.read_nonblock(4096, exception: false)
      break if chunk.nil? || chunk == :wait_readable

      buf << chunk
      break if buf.bytesize >= 4096
    end
    buf.strip
  rescue StandardError
    ""
  end

  def kill_worker!
    if @wait_thr && @wait_thr.alive?
      begin
        Process.kill("KILL", @wait_thr.pid)
      rescue StandardError
        nil
      end
      begin
        @wait_thr.join(1.0)
      rescue StandardError
        nil
      end
    end
    [@stdin, @stdout, @stderr].each do |io|
      io&.close unless io&.closed?
    rescue StandardError
      nil
    end
    @stdin = @stdout = @stderr = @wait_thr = nil
  end
end

module FuzzCorpus
  BUILTIN_XML_SEEDS = [
    %(<?xml version="1.0" encoding="UTF-8"?><root><child id="1">hello</child></root>),
    %(<root xmlns="urn:default" xmlns:a="urn:a" xmlns:b="urn:b" a:k="v" xml:lang="en"><a:item b:x="1 &amp; 2"><sub xmlns="">plain</sub></a:item></root>),
    %(<!DOCTYPE root [<!ENTITY greet "Hello &amp; Welcome"><!ATTLIST item status CDATA "open">]><root><item>&greet;</item></root>),
    %(<doc><!-- comment 1 --><![CDATA[raw <tag> &amp; ] ]> end]]><?target pi data?><p>line1\r\nline2\rline3</p></doc>),
    %(<r a="&#x09;&#x0A;&#x0D;  spaced  " b='single "quote" &apos;ok&apos;'>&#65;&#x20AC;&#x1F680;åé€日🚀</r>),
    %(<root xmlns:p="urn:p" xmlns:q="urn:q"><p:a q:x="1" p:y="2" z="3"><b xmlns:p="urn:p2" p:k="4"/></p:a></root>),
    %(<empty/>),
    %(<root><a/><b attr=""/><c>   \n\t  </c><d><![CDATA[]]></d><e><!----></e><f><?pi?></f></root>),
  ].freeze

  BUILTIN_HTML4_SEEDS = [
    %(<!DOCTYPE html><html><head><title>Test</title><meta charset="utf-8"></head><body><div class="a b" id="x"><p>Hello &amp; <b>world</b><br><img src="a.png" alt="å€🚀"></p></div></body></html>),
    %(<div><p>first<p>second<ul><li>one<li>two</ul><table><tr><td>1<td>2<tr><th>3</table></div>),
    %(<script>var x = "</div><![CDATA[a]]>"; if (a < b && c > d) {}</script><style>a > b { content: "</style>"; }</style>),
    %(<textarea><b>not a tag &amp; entity</b></textarea><title><i>not a tag &lt;</i></title>),
    %(<p data-x=unquoted disabled checked SELECTED href='a&b=1&copy=2&amp;c=3'>text &copy; &notin; &bogus;</p>),
    %(<!--[if IE]><div>cond</div><![endif]--><![CDATA[<span>cdata</span>]]><?xml version="1.0"?><p>after</p>),
    %(<a href="http://example.com/?a=1&b=2">link</a><input type="text" value="a&quot;b">),
  ].freeze

  BUILTIN_HTML5_SEEDS = [
    %(<!DOCTYPE html><html><head><meta charset="utf-8"><title>H5</title></head><body><main><p><b><i>overlap</b></i></p></main></body></html>),
    %(<!DOCTYPE html><table><b>fostered</b><tr><td>cell<div>nested</div></td></tr></table>),
    %(<!DOCTYPE html><svg viewBox="0 0 10 10"><foreignObject><p>hi</p></foreignObject><linearGradient/></svg><math><mi>x</mi></math>),
    %(<!DOCTYPE html><template><tr><td>inside template</td></tr></template><noscript><p>ns</p></noscript>),
    %(<!DOCTYPE html><p>a&amp;b &copy &NotEqualTilde; &#0; &#x10FFFF; &#xD800; &#x80; &#x9F;</p>),
    %(<!DOCTYPE html><select><option>1<option>2<optgroup><option>3</select><form><input><button>ok</button></form>),
    %(<!DOCTYPE html><plaintext><b>raw until eof),
    %(<!DOCTYPE html><xmp><div>literal</div></xmp><iframe src="x"><p>raw</p></iframe>),
  ].freeze

  BUILTIN_FRAG_SEEDS = [
    %(<p>hello</p><span>world</span>),
    %(plain text &amp; <b>bold</b><!-- c -->),
    %(<td>cell1</td><td>cell2</td>),
    %(<tr><td>row</td></tr>),
    %(<option value="1">one</option><option>two</option>),
    %(<svg><circle r="5"/></svg>),
    %(<![CDATA[<span>section</span>]]>),
  ].freeze

  module_function

  def load_external(dirs, max_bytes: 65_536)
    xml_files = []
    html_files = []
    exts_xml = %w[.xml .xhtml .svg .rss .atom .xslt .xsd].freeze
    exts_html = %w[.html .htm].freeze

    dirs.each do |dir|
      next unless Dir.exist?(dir)

      Dir.glob(File.join(dir, "**", "*")).sort.each do |path|
        next unless File.file?(path)

        ext = File.extname(path).downcase
        next unless exts_xml.include?(ext) || exts_html.include?(ext)
        next if File.size(path) > max_bytes || File.size(path) == 0

        data = File.binread(path)
        if exts_xml.include?(ext)
          xml_files << { path: path, data: data }
        else
          html_files << { path: path, data: data }
        end
      rescue StandardError
        next
      end
    end

    { xml: xml_files, html: html_files }
  end
end

class FuzzGenerator
  MULTIBYTE_TOKENS = ["å", "é", "€", "日", "🚀"].freeze
  CONTROL_TOKENS = ["\x00", "\x01", "\x09", "\x0A", "\x0B", "\x0C", "\x0D", "\x1F", "\r\n"].freeze
  ENTITY_TOKENS = [
    "&amp;", "&#38;", "&#x26;", "&#x0;", "&#0;", "&#x10FFFF;", "&#x110000;",
    "&bogus;", "&#999999999;", "&lt;", "&gt;", "&quot;", "&apos;",
    "&#10;", "&#13;", "&#9;", "&#xD800;", "&copy;", "&copy", "&nbsp;",
  ].freeze
  ALL_INJECT_TOKENS = (MULTIBYTE_TOKENS + CONTROL_TOKENS + ENTITY_TOKENS).freeze

  XML_PARSE_OPTS = [
    nil,
    ParseOptBits::DEFAULT_XML,
    ParseOptBits::STRICT,
    ParseOptBits::RECOVER,
    ParseOptBits::DEFAULT_XML | ParseOptBits::NOENT,
    ParseOptBits::DEFAULT_XML | ParseOptBits::NOBLANKS,
    ParseOptBits::DEFAULT_XML | ParseOptBits::NOCDATA,
    ParseOptBits::DEFAULT_XML | ParseOptBits::NOENT | ParseOptBits::NOBLANKS | ParseOptBits::NOCDATA,
    ParseOptBits::DEFAULT_XML | ParseOptBits::DTDATTR,
  ].freeze

  HTML_PARSE_OPTS = [
    nil,
    ParseOptBits::DEFAULT_HTML,
    ParseOptBits::DEFAULT_HTML | ParseOptBits::NOBLANKS,
    ParseOptBits::RECOVER,
  ].freeze

  XML_SAVE_OPTS = [
    nil,
    SaveOptBits::FORMAT,
    SaveOptBits::NO_EMPTY_TAGS,
    SaveOptBits::NO_DECLARATION,
    SaveOptBits::FORMAT | SaveOptBits::NO_EMPTY_TAGS,
    SaveOptBits::AS_XHTML,
    SaveOptBits::AS_XML | SaveOptBits::NO_DECLARATION,
  ].freeze

  HTML_SAVE_OPTS = [
    [nil, nil],
    [nil, SaveOptBits::FORMAT],
    [nil, SaveOptBits::NO_EMPTY_TAGS],
    ["to_xhtml", nil],
  ].freeze

  COLLISION_NAMES = %w[
    a b c d e f g h i j k l m n o p q r s t u v w x y z
    div span p tr td th li ul ol dl dt dd pre nav img svg br hr
    table title tbody thead tfoot tdata tcell tnode tline tname ttype
    input image index iframe item icon info init
    section select script style strong small source span1 span2
    article aside address abbr area audio
    header footer figure figcaption fieldset form
    meta main mark menu math
    data-a data-b data-id data-val data-x data-y
    class id href src alt rel name type value title style role
  ].freeze

  def initialize(rng:, external_corpus:)
    @rng = rng
    @ext_xml = external_corpus[:xml]
    @ext_html = external_corpus[:html]
    @offset_cursor = 0
    @corpus_xml_cursor = 0
    @corpus_html_cursor = 0
  end

  def pick(arr)
    arr[@rng.rand(arr.length)]
  end

  def b64(str)
    Base64.strict_encode64(str.b)
  end

  # ---------------- Layer 1 ----------------

  def gen_layer1(sublayer)
    case sublayer
    when "xml"
      gen_xml_case
    when "html4"
      gen_html4_case
    when "html5"
      gen_html5_case
    when "xml_frag"
      gen_xml_frag_case
    when "html4_frag"
      gen_html4_frag_case
    when "html5_frag"
      gen_html5_frag_case
    when "c14n"
      gen_c14n_case
    end
  end

  def gen_xml_case
    strategy = @rng.rand(100)
    raw = if strategy < 12 && !@ext_xml.empty?
      entry = @ext_xml[@corpus_xml_cursor % @ext_xml.length]
      @corpus_xml_cursor += 1
      @rng.rand(2) == 0 ? entry[:data] : mutate_bytes(entry[:data])
    elsif strategy < 36
      gen_offset_sweep_xml
    elsif strategy < 52
      gen_truncated(gen_structured_xml)
    elsif strategy < 64
      gen_collision_storm_xml
    elsif strategy < 88
      gen_structured_xml
    else
      mutate_bytes(pick(FuzzCorpus::BUILTIN_XML_SEEDS))
    end

    parse_opts = @rng.rand(3) == 0 ? pick(XML_PARSE_OPTS) : nil
    save_opts = @rng.rand(3) == 0 ? pick(XML_SAVE_OPTS) : nil
    input_enc = "UTF-8"
    parse_enc = nil
    if @rng.rand(12) == 0
      # Test ISO-8859-1 / explicit encoding conversion
      input_enc = pick(%w[UTF-8 BINARY ISO-8859-1])
      parse_enc = pick([nil, "UTF-8", "ISO-8859-1"])
    end

    {
      "layer" => "layer1",
      "sublayer" => "xml",
      "input_b64" => b64(raw),
      "input_enc" => input_enc,
      "parse_enc" => parse_enc,
      "parse_opts" => parse_opts,
      "save_opts" => save_opts,
    }
  end

  def gen_html4_case
    strategy = @rng.rand(100)
    raw = if strategy < 15 && !@ext_html.empty?
      entry = @ext_html[@corpus_html_cursor % @ext_html.length]
      @corpus_html_cursor += 1
      @rng.rand(2) == 0 ? entry[:data] : mutate_bytes(entry[:data])
    elsif strategy < 38
      gen_offset_sweep_html
    elsif strategy < 54
      gen_truncated(gen_structured_html4)
    elsif strategy < 66
      gen_collision_storm_html
    elsif strategy < 88
      gen_structured_html4
    else
      mutate_bytes(pick(FuzzCorpus::BUILTIN_HTML4_SEEDS))
    end

    parse_opts = @rng.rand(3) == 0 ? pick(HTML_PARSE_OPTS) : nil
    save_method, save_opts = @rng.rand(3) == 0 ? pick(HTML_SAVE_OPTS) : [nil, nil]

    {
      "layer" => "layer1",
      "sublayer" => "html4",
      "input_b64" => b64(raw),
      "input_enc" => "UTF-8",
      "parse_opts" => parse_opts,
      "save_method" => save_method,
      "save_opts" => save_opts,
    }
  end

  def gen_html5_case
    strategy = @rng.rand(100)
    raw = if strategy < 12 && !@ext_html.empty?
      entry = pick(@ext_html)
      s = @rng.rand(2) == 0 ? entry[:data] : mutate_html5_str(entry[:data])
      ensure_valid_utf8(s)
    elsif strategy < 36
      ensure_valid_utf8(gen_offset_sweep_html(valid_utf8_only: true))
    elsif strategy < 54
      ensure_valid_utf8(gen_truncated(gen_structured_html5, utf8_safe: true))
    elsif strategy < 66
      gen_collision_storm_html
    elsif strategy < 88
      gen_structured_html5
    else
      ensure_valid_utf8(mutate_html5_str(pick(FuzzCorpus::BUILTIN_HTML5_SEEDS)))
    end

    {
      "layer" => "layer1",
      "sublayer" => "html5",
      "input_b64" => b64(raw),
      "input_enc" => "UTF-8",
    }
  end

  def gen_xml_frag_case
    raw = case @rng.rand(5)
    when 0 then gen_offset_sweep_xml(fragment: true)
    when 1 then gen_truncated(pick(FuzzCorpus::BUILTIN_FRAG_SEEDS))
    when 2 then gen_structured_xml(fragment: true)
    when 3 then gen_collision_storm_xml(fragment: true)
    else mutate_bytes(pick(FuzzCorpus::BUILTIN_FRAG_SEEDS))
    end
    save_opts = @rng.rand(3) == 0 ? pick(XML_SAVE_OPTS) : nil
    {
      "layer" => "layer1",
      "sublayer" => "xml_frag",
      "input_b64" => b64(raw),
      "input_enc" => "UTF-8",
      "save_opts" => save_opts,
    }
  end

  def gen_html4_frag_case
    raw = case @rng.rand(5)
    when 0 then gen_offset_sweep_html(fragment: true)
    when 1 then gen_truncated(pick(FuzzCorpus::BUILTIN_FRAG_SEEDS + FuzzCorpus::BUILTIN_HTML4_SEEDS))
    when 2 then gen_structured_html4(fragment: true)
    when 3 then gen_collision_storm_html(fragment: true)
    else mutate_bytes(pick(FuzzCorpus::BUILTIN_FRAG_SEEDS))
    end
    {
      "layer" => "layer1",
      "sublayer" => "html4_frag",
      "input_b64" => b64(raw),
      "input_enc" => "UTF-8",
    }
  end

  def gen_html5_frag_case
    raw = case @rng.rand(4)
    when 0 then ensure_valid_utf8(gen_offset_sweep_html(fragment: true, valid_utf8_only: true))
    when 1 then ensure_valid_utf8(gen_truncated(pick(FuzzCorpus::BUILTIN_FRAG_SEEDS), utf8_safe: true))
    when 2 then gen_structured_html5(fragment: true)
    else ensure_valid_utf8(mutate_html5_str(pick(FuzzCorpus::BUILTIN_FRAG_SEEDS)))
    end
    {
      "layer" => "layer1",
      "sublayer" => "html5_frag",
      "input_b64" => b64(raw),
      "input_enc" => "UTF-8",
    }
  end

  def gen_c14n_case
    raw = if @rng.rand(4) == 0
      pick(FuzzCorpus::BUILTIN_XML_SEEDS)
    else
      gen_structured_xml(c14n_friendly: true)
    end
    mode_val = pick([0, 1, 2]) # C14N_1_0, EXCLUSIVE_1_0, C14N_1_1
    ns_list = if mode_val == 1 && @rng.rand(2) == 0
      pick([nil, [], ["a"], ["b"], %w[a b], %w[a c]])
    end
    with_comments = @rng.rand(2) == 0
    {
      "layer" => "layer1",
      "sublayer" => "c14n",
      "input_b64" => b64(raw),
      "input_enc" => "UTF-8",
      "c14n_opts" => {
        "mode" => mode_val,
        "ns_list" => ns_list,
        "with_comments" => with_comments,
      },
    }
  end

  # ---------------- Layer 2 ----------------

  def gen_layer2(sublayer)
    raw = case sublayer
    when "xml_push", "xml_reader_io"
      case @rng.rand(6)
      when 0 then gen_offset_sweep_xml(well_formed_bias: true)
      when 1 then gen_collision_storm_xml
      when 2 then pick(FuzzCorpus::BUILTIN_XML_SEEDS)
      when 3
        !@ext_xml.empty? ? pick(@ext_xml)[:data] : gen_structured_xml
      when 4 then gen_truncated(gen_structured_xml)
      else gen_structured_xml
      end
    when "html4_push"
      case @rng.rand(5)
      when 0 then gen_offset_sweep_html
      when 1 then gen_collision_storm_html
      when 2 then pick(FuzzCorpus::BUILTIN_HTML4_SEEDS)
      when 3 then gen_truncated(gen_structured_html4)
      else gen_structured_html4
      end
    end

    chunk_sizes = case @rng.rand(8)
    when 0 then [1]
    when 1 then [2]
    when 2 then [3]
    when 3 then [5]
    when 4 then [7]
    when 5 then Array.new(8) { @rng.rand(1..11) }
    when 6 then targeted_boundary_chunks(raw)
    else Array.new(12) { pick([1, 1, 2, 3, 4, 7, 13]) }
    end

    {
      "layer" => "layer2",
      "sublayer" => sublayer,
      "input_b64" => b64(raw),
      "input_enc" => "UTF-8",
      "chunk_sizes" => chunk_sizes,
    }
  end

  # ---------------- Layer 3 ----------------

  def gen_layer3
    doc_kind = @rng.rand(3) == 0 ? "html4" : "xml"
    base_str = doc_kind == "html4" ? gen_structured_html4 : gen_structured_xml
    donor_str = doc_kind == "html4" ? gen_structured_html4 : gen_structured_xml
    use_decorator = @rng.rand(3) == 0

    op_names = %w[
      add_child_el add_child_text add_child_comment add_child_cdata
      add_child_move add_child_donor
      add_prev_el add_next_el
      before_markup after_markup replace_markup swap_markup
      unlink dup_attach
      set_attr remove_attr
      add_ns_def set_ns
      set_content set_inner_html
      remove_namespaces
    ]

    n_ops = @rng.rand(5..18)
    ops = Array.new(n_ops) do
      op_name = pick(op_names)
      # Remove namespaces occasionally, not every op
      op_name = "add_child_el" if op_name == "remove_namespaces" && @rng.rand(4) != 0
      op = {
        "op" => op_name,
        "target_idx" => @rng.rand(0..30),
        "other_idx" => @rng.rand(0..30),
        "donor_idx" => @rng.rand(0..20),
      }
      case op_name
      when "add_child_el", "add_prev_el", "add_next_el"
        op["name"] = pick(%w[div span item node a b p x])
        op["text"] = pick(["hi", "å€🚀", "a & b < c", "", nil])
      when "add_child_text", "add_child_comment", "add_child_cdata", "set_content"
        op["text"] = pick(["txt", "a & b < c > d", "hello å€🚀", "  spaced  ", ""])
      when "before_markup", "after_markup", "replace_markup", "swap_markup", "set_inner_html"
        op["markup"] = pick([
          "<m>1</m>",
          "<m a=\"1\">hi</m><n>2</n>",
          "plain &amp; text",
          "<!-- c --><i>x</i>",
          "<span class=\"s\">å€🚀</span>",
          "",
        ])
      when "dup_attach"
        op["deep"] = @rng.rand(2) == 0
      when "set_attr"
        op["attr_name"] = pick(%w[id class k data-x a:k xml:lang xmlns:z])
        op["attr_val"] = pick(["1", "", "a & b \"q\"", "å€🚀", "urn:z"])
      when "remove_attr"
        op["attr_name"] = pick(["", "id", "class", "k", "nonexistent"])
      when "add_ns_def"
        op["prefix"] = pick([nil, "p", "q", "ns1"])
        op["href"] = pick(["urn:p", "urn:q", "urn:ns1", "http://example.org/ns"])
      end
      op
    end

    {
      "layer" => "layer3",
      "sublayer" => "dom_seq",
      "doc_kind" => doc_kind,
      "base_b64" => b64(base_str),
      "donor_b64" => b64(donor_str),
      "use_decorator" => use_decorator,
      "ops" => ops,
    }
  end

  # ---------------- Layer 4 ----------------

  def gen_layer4(sublayer)
    doc_kind = if sublayer == "css"
      pick(%w[xml html4 html5 html4_frag html5_frag])
    else
      pick(%w[xml xml html4 html5])
    end
    doc_str, ns_map = gen_query_doc(doc_kind)
    ctx_idx = if sublayer == "css"
      # Heavily test non-document Element contexts (~70%) alongside Document/Fragment root (~30%)
      @rng.rand(10) < 7 ? @rng.rand(1..20) : 0
    else
      @rng.rand(3) == 0 ? @rng.rand(1..16) : 0
    end

    query = case sublayer
    when "css" then gen_css_selector(doc_kind, ns_map)
    when "xpath" then gen_xpath_expr(doc_kind, ns_map)
    end

    {
      "layer" => "layer4",
      "sublayer" => sublayer,
      "doc_kind" => doc_kind,
      "doc_b64" => b64(doc_str),
      "context_idx" => ctx_idx,
      "query" => query,
      "ns_map" => (doc_kind == "xml" && @rng.rand(10) < 7 ? ns_map : nil),
    }
  end

  # ---------------- Layer 6: Ruby Wrapper & Dirty-Encoding API ----------------

  INVALID_UTF8_SEQS = [
    "\x80".b, "\xC0".b, "\xC0\xAF".b, "\xC3".b, "\xE2\x82".b,
    "\xED\xA0\x80".b, "\xF0\x9F\x98".b, "\xFE".b, "\xFF".b,
  ].freeze

  def gen_ruby_api
    api = pick(%w[xml_parse xml_frag html4_parse html4_frag html4_read_memory html5_parse html5_frag])
    is_xml = (api == "xml_parse" || api == "xml_frag")
    is_frag = (api == "xml_frag" || api == "html4_frag" || api == "html5_frag")

    enc_profile = pick(%w[
      utf8_invalid utf8_invalid utf8_valid
      ascii8bit_dirty ascii8bit_meta ascii8bit_bom
      us_ascii_valid us_ascii_invalid
      iso_8859_1 windows_1252 utf16le utf16be
    ])

    raw_bytes, input_enc = build_ruby_api_payload(api, is_xml, is_frag, enc_profile)

    as_io = if api == "html4_read_memory" || api == "xml_frag"
      false
    else
      @rng.rand(4) == 0
    end

    parse_enc = case api
    when "html4_read_memory"
      pick([nil, nil, nil, "utf-8", "UTF-8", "iso-8859-1", "ISO-8859-1", "windows-1252"])
    when "html4_parse", "html4_frag"
      pick([nil, nil, nil, "utf-8", "UTF-8", "iso-8859-1", "ISO-8859-1"])
    when "html5_parse", "html5_frag"
      pick([nil, nil, nil, "UTF-8", "ISO-8859-1", "Windows-1252"])
    when "xml_parse"
      pick([nil, nil, nil, "UTF-8", "ISO-8859-1"])
    else
      nil
    end

    # Avoid mismatched explicit UTF-8 parse_enc on UTF-16LE/BE raw streams unless deliberately testing error parity
    ser_enc = if !is_xml && @rng.rand(2) == 0
      pick(["utf-8", "UTF-8", "iso-8859-1", "ISO-8859-1"])
    else
      nil
    end

    {
      "layer" => "layer6",
      "sublayer" => "ruby_api",
      "api" => api,
      "input_b64" => b64(raw_bytes),
      "input_enc" => input_enc,
      "as_io" => as_io,
      "parse_enc" => parse_enc,
      "ser_enc" => ser_enc,
    }
  end

  def build_ruby_api_payload(_api, is_xml, is_frag, enc_profile)
    if is_xml
      base_utf8 = if is_frag
        pick([
          "<p>hello caf\u00E9</p><span a=\"1\">ok</span>",
          "Ships in 2 days ",
          "<!-- note --><item k=\"v\">text</item>",
        ])
      else
        decl_enc = pick([nil, "UTF-8", "utf-8", "ISO-8859-1", "iso-8859-1"])
        decl = decl_enc ? %(<?xml version="1.0" encoding="#{decl_enc}"?>) : ""
        "#{decl}<root><p>hello caf\u00E9</p><div a=\"1\">ok</div></root>"
      end
      return encode_ruby_api_bytes(base_utf8, enc_profile, is_frag: is_frag)
    end

    if is_frag
      base_utf8 = case @rng.rand(6)
      when 0 then "Ships in 2 days "
      when 1 then "  <body><p>caf\u00E9</p></body>"
      when 2 then "<div a=\"x\">t</div><!-- c --><p>hi</p>"
      when 3 then "<p>first</p><p>second</p>"
      when 4 then "<span>caf\u00E9 \u20AC</span>"
      else "<head><title>t</title></head><body><p>x</p></body>"
      end
      return encode_ruby_api_bytes(base_utf8, enc_profile, is_frag: true)
    end

    # Full HTML4/HTML5 document with varied <meta> charset headers & head/body shapes
    charset_val = pick(["utf-8", "UTF-8", "iso-8859-1", "ISO-8859-1", "windows-1252", "latin1"])
    head_inner = case @rng.rand(7)
    when 0 then %(<meta http-equiv="Content-Type" content="text/html; charset=#{charset_val}">)
    when 1 then %(<meta http-equiv="Content-Type" content="text/html; charset=#{charset_val}"><title>T</title>)
    when 2 then %(<meta charset="#{charset_val}">)
    when 3 then %(<meta charset="#{charset_val}"><title>T</title>)
    when 4 then %(<title>T</title>)
    when 5 then %(<!-- <meta charset="#{charset_val}"> --><title>T</title>)
    else ""
    end
    body_inner = case @rng.rand(5)
    when 0 then "<p>hello</p><div>world</div>"
    when 1 then "<p>caf\u00E9</p><p>second</p>"
    when 2 then "Ships in 2 days"
    when 3 then "<div a=\"v\">text</div><!-- note -->"
    else "<p>caf\u00E9 \u20AC</p>"
    end
    doctype = @rng.rand(2) == 0 ? "<!DOCTYPE html>" : ""
    base_utf8 = "#{doctype}<html><head>#{head_inner}</head><body>#{body_inner}</body></html>"
    encode_ruby_api_bytes(base_utf8, enc_profile, is_frag: false)
  end

  def encode_ruby_api_bytes(base_utf8, enc_profile, is_frag:)
    case enc_profile
    when "utf8_invalid"
      bad = pick(INVALID_UTF8_SEQS)
      raw = case @rng.rand(5)
      when 0 # inject into text/body
        b = base_utf8.b
        idx = b.byteindex("</p>") || b.byteindex("</body>") || b.bytesize
        b.byteslice(0, idx) + bad + b.byteslice(idx, b.bytesize - idx)
      when 1 # inject inside attribute value
        "<div a=\"x".b + bad + "y\">ok</div>".b
      when 2 # inject inside comment
        "<!-- ".b + bad + " --><p>hi</p>".b
      when 3 # inject inside tag name
        is_frag ? ("<div".b + bad + ">x</div>".b) : ("<html><body><p>a".b + bad + "b</p></body></html>".b)
      else # leading whitespace / body + bad byte
        "  <body>hi ".b + bad + "</body>".b
      end
      [raw, "UTF-8"]
    when "utf8_valid"
      [base_utf8.b, "UTF-8"]
    when "ascii8bit_dirty"
      bad = pick(INVALID_UTF8_SEQS)
      b = base_utf8.b
      idx = b.byteindex("</p>") || b.bytesize
      [b.byteslice(0, idx) + bad + b.byteslice(idx, b.bytesize - idx), "ASCII-8BIT"]
    when "ascii8bit_meta"
      # Produce bytes matching the meta charset when latin1/iso/win1252, or UTF-8 bytes
      if base_utf8.include?("iso-8859-1") || base_utf8.include?("ISO-8859-1") || base_utf8.include?("latin1")
        [base_utf8.encode("ISO-8859-1", invalid: :replace, undef: :replace).b, "ASCII-8BIT"]
      elsif base_utf8.include?("windows-1252")
        [base_utf8.encode("Windows-1252", invalid: :replace, undef: :replace).b, "ASCII-8BIT"]
      else
        [base_utf8.b, "ASCII-8BIT"]
      end
    when "ascii8bit_bom"
      bom_kind = @rng.rand(3)
      if bom_kind == 0
        ["\xEF\xBB\xBF".b + base_utf8.b, "ASCII-8BIT"]
      elsif bom_kind == 1
        ["\xFF\xFE".b + base_utf8.encode("UTF-16LE").b, "ASCII-8BIT"]
      else
        ["\xFE\xFF".b + base_utf8.encode("UTF-16BE").b, "ASCII-8BIT"]
      end
    when "us_ascii_valid"
      [base_utf8.encode("US-ASCII", invalid: :replace, undef: :replace, replace: "e").b, "US-ASCII"]
    when "us_ascii_invalid"
      b = base_utf8.encode("US-ASCII", invalid: :replace, undef: :replace, replace: "e").b
      [b + pick(["\x80".b, "\xFF".b]), "US-ASCII"]
    when "iso_8859_1"
      [base_utf8.encode("ISO-8859-1", invalid: :replace, undef: :replace, replace: "?").b, "ISO-8859-1"]
    when "windows_1252"
      [base_utf8.encode("Windows-1252", invalid: :replace, undef: :replace, replace: "?").b, "Windows-1252"]
    when "utf16le"
      [base_utf8.encode("UTF-16LE").b, "UTF-16LE"]
    when "utf16be"
      [base_utf8.encode("UTF-16BE").b, "UTF-16BE"]
    else
      [base_utf8.b, "UTF-8"]
    end
  end

  # ---------------- Helpers ----------------

  def gen_offset_sweep_xml(fragment: false, well_formed_bias: false)
    offset = @offset_cursor % 33
    @offset_cursor += 1
    tok = if well_formed_bias
      pick(MULTIBYTE_TOKENS + ["&amp;", "&#38;", "&lt;", "&quot;", "&#10;", "&#13;", "&#9;", "\r\n", "\t"])
    else
      pick(ALL_INJECT_TOKENS)
    end
    prefix = "a" * offset
    suffix = pick(["", "z", "tail", "llning", " &amp; end"])
    val = "#{prefix}#{tok}#{suffix}"
    slot = @rng.rand(9)

    body = case slot
    when 0 # double-quoted attr value
      %(<item name="#{val}" other="ok">t</item>)
    when 1 # single-quoted attr value
      %(<item name='#{val}' other='ok'>t</item>)
    when 2 # text content
      %(<item>#{val}</item>)
    when 3 # comment
      %(<item><!--#{val}--></item>)
    when 4 # PI
      %(<item><?pi #{val}?></item>)
    when 5 # CDATA
      %(<item><![CDATA[#{val}]]></item>)
    when 6 # tag name (multibyte/ascii)
      t_tok = pick(MULTIBYTE_TOKENS + %w[x 1 _ - .])
      tname = "t#{prefix}#{t_tok}#{@rng.rand(2) == 0 ? "z" : ""}"
      %(<#{tname} a="1">hi</#{tname}>)
    when 7 # attr name
      a_tok = pick(MULTIBYTE_TOKENS + %w[x 1 _ - .])
      aname = "k#{prefix}#{a_tok}"
      %(<item #{aname}="v">hi</item>)
    else # DTD
      %(<!DOCTYPE root [<!ENTITY e "#{prefix}#{pick(MULTIBYTE_TOKENS + ["&amp;", "&#65;"])}#{suffix}">]><root><item>&e;</item></root>)
    end

    return body if slot == 8
    fragment ? body : "<root>#{body}</root>"
  end

  def gen_offset_sweep_html(fragment: false, valid_utf8_only: false)
    offset = @offset_cursor % 33
    @offset_cursor += 1
    tok = if valid_utf8_only
      pick(MULTIBYTE_TOKENS + ENTITY_TOKENS + ["\x00", "\x09", "\x0A", "\x0C", "\x0D", "\r\n"])
    else
      pick(ALL_INJECT_TOKENS)
    end
    prefix = "a" * offset
    suffix = pick(["", "z", "end", " &amp; more"])
    val = "#{prefix}#{tok}#{suffix}"

    body = case @rng.rand(8)
    when 0 then %(<div data-k="#{val}" other="ok">t</div>)
    when 1 then %(<div data-k='#{val}' other='ok'>t</div>)
    when 2 then %(<div data-k=#{prefix}#{pick(MULTIBYTE_TOKENS + ["&amp;", "z"])}>t</div>)
    when 3 then %(<p>#{val}</p>)
    when 4 then %(<div><!--#{val}--></div>)
    when 5 then %(<script>var s = "#{val}";</script>)
    when 6 then %(<textarea>#{val}</textarea>)
    else %(<div><![CDATA[#{val}]]></div>)
    end

    fragment ? body : "<!DOCTYPE html><html><body>#{body}</body></html>"
  end

  def gen_collision_storm_xml(fragment: false)
    n_tags = @rng.rand(35..80)
    parts = []
    n_tags.times do |i|
      tname = if @rng.rand(3) == 0
        # Deliberate same-length / same-first-last-byte names
        "t#{"%02d" % (i % 24)}e"
      elsif @rng.rand(3) == 0
        "p#{i % 5}:#{pick(%w[table title item node a b span div])}"
      else
        pick(COLLISION_NAMES)
      end
      a1 = pick(COLLISION_NAMES)
      a2 = "k#{"%02d" % ((i + 3) % 24)}v"
      parts << %(<#{tname} #{a1}="v#{i}" #{a2}="w#{i}">#{i}</#{tname}>)
    end
    body = parts.join
    return body if fragment

    %(<root xmlns:p0="urn:0" xmlns:p1="urn:1" xmlns:p2="urn:2" xmlns:p3="urn:3" xmlns:p4="urn:4">#{body}</root>)
  end

  def gen_collision_storm_html(fragment: false)
    n_tags = @rng.rand(35..80)
    parts = []
    n_tags.times do |i|
      tname = pick(%w[div span p a b i em strong code table tr td th li ul ol section article nav header footer main label button])
      a1 = pick(COLLISION_NAMES)
      a2 = "data-#{"%02d" % (i % 24)}"
      if %w[tr td th].include?(tname)
        parts << %(<table><tr><td #{a1}="v#{i}" #{a2}="w#{i}">#{i}</td></tr></table>)
      else
        parts << %(<#{tname} #{a1}="v#{i}" #{a2}="w#{i}">#{i}</#{tname}>)
      end
    end
    body = parts.join
    fragment ? body : "<!DOCTYPE html><html><body>#{body}</body></html>"
  end

  def gen_structured_xml(fragment: false, c14n_friendly: false)
    decl = (!fragment && @rng.rand(3) == 0) ? %(<?xml version="1.0" encoding="UTF-8"?>\n) : ""
    dtd = if !fragment && !c14n_friendly && @rng.rand(5) == 0
      %(<!DOCTYPE root [<!ENTITY ent "val&amp;1"><!ATTLIST item d CDATA "def">]>\n)
    else
      ""
    end

    use_default_ns = @rng.rand(2) == 0
    ns_attrs = []
    ns_attrs << %(xmlns="urn:def") if use_default_ns
    ns_attrs << %(xmlns:a="urn:a") if @rng.rand(3) != 0
    ns_attrs << %(xmlns:b="urn:b") if @rng.rand(2) == 0
    ns_attrs << %(xmlns:c="urn:c") if c14n_friendly && @rng.rand(2) == 0

    body = gen_xml_children(depth: 0, max_depth: @rng.rand(2..4), has_a: ns_attrs.any? { |s| s.include?(":a=") }, has_b: ns_attrs.any? { |s| s.include?(":b=") }, has_ent: !dtd.empty?)
    return body if fragment

    "#{decl}#{dtd}<root#{ns_attrs.empty? ? "" : " " + ns_attrs.join(" ")}>#{body}</root>"
  end

  def gen_xml_children(depth:, max_depth:, has_a:, has_b:, has_ent:)
    n = @rng.rand(1..4)
    out = +""
    n.times do
      kind = @rng.rand(10)
      if kind < 5 && depth < max_depth
        prefix = if has_a && @rng.rand(4) == 0
          "a:"
        elsif has_b && @rng.rand(5) == 0
          "b:"
        else
          ""
        end
        name = "#{prefix}#{pick(%w[item node box el p div table title])}"
        attrs = []
        used = Set.new
        @rng.rand(0..3).times do
          ap = (has_a && @rng.rand(4) == 0) ? "a:" : ((has_b && @rng.rand(5) == 0) ? "b:" : (@rng.rand(8) == 0 ? "xml:" : ""))
          an = ap == "xml:" ? pick(%w[lang space]) : pick(%w[id k v name class title x y])
          qname = "#{ap}#{an}"
          next if used.include?(qname)

          used << qname
          av = pick([
            "1", "", "a &amp; b", "x&lt;y&gt;z", "q&quot;r", "åé€日🚀",
            "  multi  space  ", "line1&#10;line2&#9;tab",
          ])
          q = @rng.rand(3) == 0 ? "'" : '"'
          attrs << "#{qname}=#{q}#{av}#{q}"
        end
        # Occasional namespace redeclaration / default ns reset
        if @rng.rand(6) == 0
          attrs << pick([%(xmlns=""), %(xmlns="urn:sub"), %(xmlns:a="urn:a2"), %(xmlns:d="urn:d")])
        end
        attr_str = attrs.empty? ? "" : " #{attrs.join(" ")}"
        if @rng.rand(4) == 0
          out << "<#{name}#{attr_str}/>"
        else
          inner = gen_xml_children(depth: depth + 1, max_depth: max_depth, has_a: has_a, has_b: has_b, has_ent: has_ent)
          out << "<#{name}#{attr_str}>#{inner}</#{name}>"
        end
      elsif kind < 7
        t = pick(["hello", "  \n\t  ", "123.45", "a &amp; b &lt; c", "åé€日🚀", "line1\r\nline2", has_ent ? "&ent;" : "text"])
        out << t
      elsif kind == 7
        out << "<!-- #{pick(["note", "a-b", "å€🚀", ""])} -->"
      elsif kind == 8
        out << "<![CDATA[#{pick(["raw <x> & y", "a]b]]c", "å€🚀", ""])}]]>"
      else
        out << "<?#{pick(%w[pi target app])} #{pick(["k=1", "å€🚀", ""])}?>"
      end
    end
    out
  end

  def gen_structured_html4(fragment: false)
    parts = Array.new(@rng.rand(2..6)) { gen_html_snippet(html5: false) }.join
    return parts if fragment

    doctype = pick([
      "<!DOCTYPE html>",
      %(<!DOCTYPE HTML PUBLIC "-//W3C//DTD HTML 4.01//EN" "http://www.w3.org/TR/html4/strict.dtd">),
      "",
    ])
    head = @rng.rand(2) == 0 ? %(<head><title>#{pick(["T", "A &amp; B", "å€🚀"])}</title></head>) : ""
    "#{doctype}<html>#{head}<body>#{parts}</body></html>"
  end

  def gen_structured_html5(fragment: false)
    parts = Array.new(@rng.rand(2..6)) { gen_html_snippet(html5: true) }.join
    return parts if fragment

    doctype = @rng.rand(5) == 0 ? "" : "<!DOCTYPE html>"
    "#{doctype}<html><head><title>H5</title></head><body>#{parts}</body></html>"
  end

  def gen_html_snippet(html5:)
    case @rng.rand(12)
    when 0
      %(<div class="#{pick(["a", "a b", "x-1 y_2"])}" id="id#{@rng.rand(1..5)}"><p>#{pick(["hi", "a &amp; b", "å€🚀"])}<b>bold</b></p></div>)
    when 1
      %(<p>one<p>two<span>in</span>)
    when 2
      %(<ul><li>a<li>b<li>c</ul>)
    when 3
      %(<table><tr><td>1<td>2<tr><th>3</table>)
    when 4
      %(<a href="http://ex.test/?a=1&amp;b=2" data-x=unquoted disabled>link</a>)
    when 5
      %(<br><hr><img src="x.png" alt="a&quot;b"><input type="text" value="v">)
    when 6
      %(<script>if (a < b && c > d) { var s = "</p>"; }</script>)
    when 7
      %(<style>div > p { content: "<b>x</b>"; }</style>)
    when 8
      %(<textarea><b>&amp; text</b></textarea>)
    when 9
      %(<!-- #{pick(["comment", "a--b", "å€🚀"])} -->)
    when 10
      if html5
        %(<svg viewBox="0 0 10 10"><g><circle r="3"/><foreignObject><p>in svg</p></foreignObject></g></svg>)
      else
        %(<![CDATA[<span>cdata</span>]]>)
      end
    else
      if html5
        %(<p><b><i>overlap</b></i></p><template><tr><td>tpl</td></tr></template>)
      else
        %(<p>entities: &copy; &nbsp; &amp; &lt; &#65; &#x20AC; &copy</p>)
      end
    end
  end

  def gen_truncated(str, utf8_safe: false)
    bytes = str.b
    return str if bytes.bytesize <= 2

    cut = @rng.rand(1..(bytes.bytesize - 1))
    sliced = bytes.byteslice(0, cut)
    utf8_safe ? ensure_valid_utf8(sliced) : sliced
  end

  def mutate_bytes(str)
    buf = str.b.dup
    return buf if buf.empty?

    n_muts = @rng.rand(1..4)
    n_muts.times do
      break if buf.empty?

      pos = @rng.rand(buf.bytesize)
      case @rng.rand(7)
      when 0 # byte flip
        buf.setbyte(pos, @rng.rand(0..255))
      when 1 # insert special token
        tok = pick(ALL_INJECT_TOKENS + %w[< > / = " ' ! ? - [ ] ; &]).b
        buf.insert(pos, tok)
      when 2 # delete slice
        len = @rng.rand(1..[8, buf.bytesize - pos].min)
        buf = buf.byteslice(0, pos) + buf.byteslice(pos + len, buf.bytesize - pos - len)
      when 3 # truncate
        buf = buf.byteslice(0, pos)
      when 4 # duplicate slice
        len = @rng.rand(1..[16, buf.bytesize - pos].min)
        buf.insert(pos, buf.byteslice(pos, len))
      when 5 # inject control/NUL byte
        buf.insert(pos, pick(["\x00", "\r", "\r\n", "\x0B", "\x0C", "\x1F", "\xC3", "\xE2\x82", "\xF0\x9F"]).b)
      else # swap adjacent bytes
        if pos + 1 < buf.bytesize
          a = buf.getbyte(pos)
          b = buf.getbyte(pos + 1)
          buf.setbyte(pos, b)
          buf.setbyte(pos + 1, a)
        end
      end
    end
    buf
  end

  def mutate_html5_str(str)
    s = ensure_valid_utf8(str)
    return s if s.empty?

    n_muts = @rng.rand(1..3)
    n_muts.times do
      break if s.empty?

      pos = @rng.rand(s.length)
      case @rng.rand(5)
      when 0
        tok = pick(MULTIBYTE_TOKENS + ENTITY_TOKENS + %w[< > </ /> <!-- --> <![CDATA[ ]]> " ' = & \0 \r\n])
        s = s[0, pos] + tok + s[pos..]
      when 1
        len = @rng.rand(1..[6, s.length - pos].min)
        s = s[0, pos] + (s[pos + len..] || "")
      when 2
        s = s[0, pos]
      when 3
        len = @rng.rand(1..[12, s.length - pos].min)
        s = s[0, pos] + s[pos, len] + s[pos..]
      else
        s = s[0, pos] + pick(%w[<table> </table> <svg> </svg> <script> </script> <p> <b> </b> <i> </i>]) + s[pos..]
      end
    end
    s
  end

  def ensure_valid_utf8(str)
    s = str.dup.force_encoding(Encoding::UTF_8)
    s.valid_encoding? ? s : s.encode(Encoding::UTF_8, Encoding::UTF_8, invalid: :replace, undef: :replace)
  end

  def targeted_boundary_chunks(raw)
    bytes = raw.b
    patterns = ["<!DOCTYPE", "<!--", "-->", "<![CDATA[", "]]>", "<?", "?>", "&amp;", "&#", "\xC3", "\xE2", "\xF0"]
    cuts = []
    patterns.each do |pat|
      idx = bytes.byteindex(pat.b)
      if idx && idx + 1 < bytes.bytesize
        cuts << (idx + 1)
        cuts << (idx + 2) if idx + 2 < bytes.bytesize
      end
    end
    return [1, 2, 3] if cuts.empty?

    cuts = cuts.uniq.sort
    sizes = []
    prev = 0
    cuts.each do |c|
      sizes << (c - prev) if c > prev
      prev = c
    end
    sizes << (bytes.bytesize - prev) if prev < bytes.bytesize
    sizes.empty? ? [2] : sizes
  end

  def gen_query_doc(doc_kind)
    case doc_kind
    when "xml"
      ns_map = { "d" => "urn:def", "a" => "urn:a", "b" => "urn:b" }
      doc = <<~XML
        <root xmlns="urn:def" xmlns:a="urn:a" xmlns:b="urn:b" xml:lang="en" id="r0">
          <!-- first comment -->
          <?pi hello?>
          <item id="i1" class="alpha beta" lang="en-US" num="10" a:tag="foo-bar">
            <name>Alice</name>
            <score>10.5</score>
            <sub class="beta" data-val="hello world">  spaced   text  </sub>
            <empty/>
          </item>
          <a:item id="i2" class="beta gamma" lang="fr" num="-2.5" b:tag="baz">
            <a:name>Bob &amp; Co</a:name>
            <score>20</score>
            <sub class="gamma">åé€日🚀</sub>
            <![CDATA[cdata val]]>
          </a:item>
          <item id="i3" class="alpha" num="0">
            <name>Carol</name>
            <score>-3.5</score>
            <sub class="alpha beta">prefix-mid-suffix</sub>
            <sub class="delta">last</sub>
          </item>
          <extra id="e1" class="alpha">
            <item id="i4" num="4"><name>Dave</name><score>NaN</score></item>
          </extra>
        </root>
      XML
      [doc, ns_map]
    when "html4"
      doc = <<~HTML
        <!DOCTYPE html>
        <html><head><title>QueryDoc</title></head>
        <body>
          <div id="main" class="container primary" lang="en-US">
            <section class="alpha beta" data-code="foo-bar">
              <h1 id="h1">Title One</h1>
              <p class="lead">First <b>bold</b> text</p>
              <p class="body">Second <i>italic</i> text</p>
              <p class="empty"></p>
            </section>
            <ul class="list">
              <li class="item odd" data-n="1">One</li>
              <li class="item even" data-n="2">Two</li>
              <li class="item odd" data-n="3">Three</li>
              <li class="item even active" data-n="4">Four</li>
              <li class="item odd" data-n="5">Five</li>
            </ul>
            <div class="footer" data-tags="red green blue">
              <span class="badge">10</span>
              <span class="badge">20.5</span>
              <a href="https://example.org/docs/guide.html" title="Guide">Link</a>
            </div>
          </div>
        </body></html>
      HTML
      [doc, nil]
    when "html4_frag", "html5_frag"
      doc = <<~HTML
        <div id="main" class="container primary" lang="en-US">
          <section class="alpha beta" data-code="foo-bar">
            <h1 id="h1">Title One</h1>
            <p class="lead">First <b>bold</b><i>ital</i> text</p>
            <p class="body">Second <i>italic</i> text</p>
            <p class="empty"></p>
          </section>
          <ul class="list">
            <li class="item odd" data-n="1"><span>One</span></li>
            <li class="item even" data-n="2"><span>Two</span></li>
            <li class="item odd" data-n="3"><span>Three</span></li>
          </ul>
        </div>
        <article class="card featured" data-cat="news-tech" lang="en">
          <h2>Second Root</h2>
          <p class="detail">More <b>here</b></p>
          <span class="tag">ruby</span>
        </article>
        <p class="tail"><span>end</span></p>
      HTML
      [doc, nil]
    else # html5
      doc = <<~HTML
        <!DOCTYPE html>
        <html><head><meta charset="utf-8"><title>H5Query</title></head>
        <body>
          <main id="app" class="shell dark">
            <article class="card featured" data-cat="news-tech" lang="en">
              <h2>Headline</h2>
              <p class="intro">Hello å€🚀</p>
              <p class="detail">Details</p>
              <span class="tag">ruby</span><span class="tag">xml</span><span class="tag"></span>
            </article>
            <article class="card" data-cat="news">
              <h2>Second</h2>
              <p class="detail">More</p>
            </article>
            <ul id="nav">
              <li class="a">1</li>
              <li class="b">2</li>
              <li class="a b">3</li>
              <li class="c">4</li>
            </ul>
          </main>
        </body></html>
      HTML
      [doc, nil]
    end
  end

  def gen_css_selector(doc_kind, _ns_map)
    tags = case doc_kind
    when "xml" then %w[* item name score sub empty extra root a|item d|item *|item |item]
    when "html4" then %w[* div section h1 p b i ul li span a body html]
    when "html4_frag", "html5_frag" then %w[* div section h1 h2 p b i ul li span article]
    else %w[* main article h2 p span ul li body html]
    end

    classes = case doc_kind
    when "xml" then %w[.alpha .beta .gamma .delta .alpha.beta]
    when "html4" then %w[.container .primary .alpha .beta .lead .body .empty .list .item .odd .even .active .footer .badge]
    when "html4_frag", "html5_frag" then %w[.container .primary .alpha .beta .lead .body .empty .list .item .odd .even .card .featured .detail .tag .tail]
    else %w[.shell .dark .card .featured .intro .detail .tag .a .b .c .a.b]
    end

    ids = case doc_kind
    when "xml" then %w[#r0 #i1 #i2 #i3 #i4 #e1]
    when "html4", "html4_frag", "html5_frag" then %w[#main #h1]
    else %w[#app #nav]
    end

    attr_sels = case doc_kind
    when "xml"
      [
        "[id]", "[num]", "[class~='beta']", "[lang|='en']", "[id^='i']", "[id$='3']", "[class*='alp']",
        "[data-val='hello world']", "[a|tag^='foo']", "[num='10']",
      ]
    when "html4"
      [
        "[id]", "[class~='odd']", "[lang|='en']", "[data-code|='foo']", "[href^='https']",
        "[href$='.html']", "[href*='docs']", "[data-tags~='green']", "[data-n='3']", "[title='Guide']",
      ]
    when "html4_frag", "html5_frag"
      [
        "[id]", "[class~='odd']", "[lang|='en']", "[data-code|='foo']", "[data-n='2']",
        "[data-cat|='news']", "[data-cat^='news']", "[data-cat$='tech']",
      ]
    else
      [
        "[id]", "[data-cat|='news']", "[data-cat^='news']", "[data-cat$='tech']",
        "[class~='featured']", "[class*='ark']", "[lang='en']",
      ]
    end

    nth_args = %w[odd even 1 2 3 2n 2n+1 2n-1 3n+1 -n+2 -n+3 -2n+4 0n+2 n+2]
    pseudos = [
      ":first-child", ":last-child", ":only-child",
      ":first-of-type", ":last-of-type", ":only-of-type",
      ":empty", ":root",
      ":nth-child(#{pick(nth_args)})",
      ":nth-last-child(#{pick(nth_args)})",
      ":nth-of-type(#{pick(nth_args)})",
      ":nth-last-of-type(#{pick(nth_args)})",
    ]

    plain_tags = tags.reject { |t| t.include?("|") || t == "*" }

    build_simple = lambda do |compact: false|
      parts = []
      parts << pick(tags) if @rng.rand(3) != 0
      parts << pick(classes) if @rng.rand(compact ? 3 : 2) == 0
      parts << pick(ids) if @rng.rand(compact ? 8 : 5) == 0
      parts << pick(attr_sels) if @rng.rand(compact ? 5 : 3) == 0
      parts << pick(pseudos) if @rng.rand(compact ? 4 : 2) == 0
      if !compact && @rng.rand(4) == 0
        inner = pick([pick(classes), pick(attr_sels), ":first-child", ":last-child", ":empty"])
        parts << ":not(#{inner})"
      end
      if !compact && @rng.rand(4) == 0
        t1 = pick(plain_tags)
        t2 = pick(plain_tags)
        inner = pick([
          t1,
          pick(classes),
          "> #{t1}",
          "> #{t1} #{t2}",
          "> #{t1} > #{t2}",
          "+ #{t1}",
          "+ #{t1} #{t2}",
          "+ #{t1} + #{t2}",
          "~ #{t1}",
          "~ #{t1} #{t2}",
        ])
        parts << ":has(#{inner})"
      end
      parts << pick(tags) if parts.empty?
      parts.join
    end

    # ~45% leading-combinator selectors with 1 to 3 chained steps (plus comma mixes & syntax-error checks)
    if @rng.rand(100) < 45
      lead = pick(["> ", "+ ", "~ "])
      steps = pick([1, 2, 2, 3, 3])
      segs = ["#{lead}#{build_simple.call(compact: true)}"]
      (steps - 1).times do
        comb = pick([" ", " > ", " + ", " ~ "])
        segs << "#{comb}#{build_simple.call(compact: true)}"
      end
      first_branch = segs.join

      mode = @rng.rand(20)
      if mode < 4
        # Valid comma mix: leading combinator first, normal selector second
        b2 = [build_simple.call(compact: true)]
        b2 << "#{pick([" ", " > ", " + ", " ~ "])}#{build_simple.call(compact: true)}" if @rng.rand(2) == 0
        return "#{first_branch}, #{b2.join}"
      elsif mode == 4
        # Deliberately test invalid leading combinator after comma -> must raise SyntaxError identically!
        lead2 = pick(["> ", "+ ", "~ "])
        return @rng.rand(2) == 0 ? "#{build_simple.call(compact: true)}, #{lead2}#{build_simple.call(compact: true)}" : "#{first_branch}, #{lead2}#{build_simple.call(compact: true)}"
      else
        return first_branch
      end
    end

    n_branches = @rng.rand(4) == 0 ? 2 : 1
    branches = Array.new(n_branches) do
      segs = [build_simple.call]
      @rng.rand(0..2).times do
        comb = pick([" ", " > ", " + ", " ~ "])
        segs << "#{comb}#{build_simple.call}"
      end
      segs.join
    end
    branches.join(", ")
  end

  def gen_xpath_expr(doc_kind, _ns_map)
    node_tests = case doc_kind
    when "xml"
      %w[* d:item a:item d:name a:name d:score d:sub d:empty node() text() comment() processing-instruction() processing-instruction('pi')]
    when "html4"
      %w[* div section h1 p b i ul li span a node() text()]
    else
      %w[* main article h2 p span ul li node() text()]
    end

    axes = %w[
      child descendant descendant-or-self parent ancestor ancestor-or-self
      following-sibling preceding-sibling following preceding self
    ]

    case @rng.rand(14)
    when 0..3 # Path with axes and nested predicates
      steps = @rng.rand(1..3)
      prefix = @rng.rand(2) == 0 ? "//" : "/"
      parts = Array.new(steps) do
        ax = @rng.rand(3) == 0 ? "#{pick(axes)}::" : ""
        nt = pick(node_tests)
        pred = if @rng.rand(2) == 0
          p_expr = pick([
            "1",
            "last()",
            "position() > 1",
            "position() < last()",
            "position() mod 2 = 1",
            "position() = last() - 1",
            "@id",
            "@class",
            "contains(@class, 'a')",
            "starts-with(@id, 'i')",
            "not(@disabled)",
            "count(*) > 1",
            "string-length(.) > 3",
            "normalize-space(.) != ''",
            "number(@num) > 0",
            "lang('en')",
          ])
          "[#{p_expr}]"
        else
          ""
        end
        "#{ax}#{nt}#{pred}"
      end
      "#{prefix}#{parts.join("/")}"
    when 4 # Attribute & namespace axes
      pick([
        "//@*",
        "//*/attribute::*",
        "//*/namespace::*",
        "//@*[contains(., 'a')]",
        "//@id | //@class",
        "//*/@*[position() = 1]",
      ])
    when 5 # Unions
      a = "//#{pick(node_tests)}"
      b = "//#{pick(node_tests)}"
      "#{a} | #{b}"
    when 6 # String functions
      s = pick(["'hello world'", "'  a   b\t\nc  '", "'åé€日🚀'", "string((//*)[2])", "''"])
      pick([
        "string-length(#{s})",
        "normalize-space(#{s})",
        "contains(#{s}, 'o')",
        "starts-with(#{s}, 'h')",
        "substring-before(#{s}, ' ')",
        "substring-after(#{s}, ' ')",
        "substring(#{s}, #{pick(["0", "1", "2", "-2", "1.5", "2.6", "100", "0 div 0", "-1 div 0", "1 div 0"])})",
        "substring(#{s}, #{pick(["0", "1", "2", "-1", "1.5"])}, #{pick(["0", "2", "3.5", "-1", "100", "0 div 0", "1 div 0"])})",
        "translate(#{s}, 'aeiou ', 'AEIOU_')",
        "concat(#{s}, '-', 'end')",
      ])
    when 7 # Numeric / IEEE-754 edge cases
      n1 = pick(["0", "-0", "0.5", "-0.5", "1.5", "-1.5", "2.5", "-2.5", "10", "-3", "0 div 0", "1 div 0", "-1 div 0", "number(' 42.5 ')", "number('abc')"])
      n2 = pick(["0", "2", "-2", "3", "0.5", "1 div 0", "0 div 0"])
      pick([
        "round(#{n1})",
        "floor(#{n1})",
        "ceiling(#{n1})",
        "number(#{n1})",
        "#{n1} + #{n2}",
        "#{n1} - #{n2}",
        "#{n1} * #{n2}",
        "#{n1} div #{n2}",
        "#{n1} mod #{n2}",
        "-(#{n1})",
        "sum(//@num)",
        "sum(//d:score)",
        "sum(//span)",
      ])
    when 8 # Node-set comparisons (existential semantics!)
      op = pick(%w[= != < <= > >=])
      lhs = pick(["//d:score", "//li/@data-n", "//span", "//@id", "//p", "//*"])
      rhs = pick(["//d:score", "//span", "10", "-3.5", "'alpha'", "'1'", "true()", "false()", "0 div 0"])
      "#{lhs} #{op} #{rhs}"
    when 9 # local-name, name, namespace-uri, count, boolean, not
      target = pick(["//*", "(//*)[1]", "(//*)[3]", "//@*", "//comment()", "//text()"])
      pick([
        "local-name(#{target})",
        "name(#{target})",
        "namespace-uri(#{target})",
        "count(#{target})",
        "boolean(#{target})",
        "not(#{target})",
        "string(#{target})",
      ])
    when 10 # Nested predicates & context position/last
      pick([
        "(//*)[position() >= 2 and position() <= 5]",
        "//*[*[2]][position() = 1]",
        "//*[following-sibling::*[1]]",
        "//*[preceding-sibling::*[last()]]",
        "//*[ancestor::*[2]]",
        "//*[descendant::text()[contains(., 'o')]]",
        "//*[self::p or self::span or self::d:item or self::a:item]",
      ])
    when 11 # Boolean short-circuit and precedence
      pick([
        "true() or (1 div 0 = 0)",
        "false() and (1 div 0 = 0)",
        "not(not(//*))",
        "boolean('') = false()",
        "boolean(0) = false()",
        "boolean(0 div 0) = false()",
        "boolean(-0) = false()",
        "boolean('0') = true()",
        "('a' = 'a') = true()",
        "(1 < 2) < 3",
      ])
    when 12 # Relative paths from context node
      ax = pick(axes)
      nt = pick(node_tests)
      "#{ax}::#{nt}[position() <= 3]"
    else # Combined multi-axis traversal
      "//#{pick(node_tests)}/#{pick(axes)}::#{pick(node_tests)}[last()]"
    end
  end
end

module DiffOracle
  module_function

  def first_diff_path(a, b, path = [])
    return nil if a == b

    if a.class != b.class
      return [path, "type #{a.class} vs #{b.class}", a, b]
    end

    case a
    when Array
      if a.length != b.length
        # Still check common prefix first in case an earlier item differs
        min_len = [a.length, b.length].min
        min_len.times do |i|
          sub = first_diff_path(a[i], b[i], path + [i])
          return sub if sub
        end
        return [path, "length #{a.length} vs #{b.length}", a[min_len], b[min_len]]
      end
      a.length.times do |i|
        sub = first_diff_path(a[i], b[i], path + [i])
        return sub if sub
      end
    when Hash
      keys = (a.keys | b.keys).sort
      keys.each do |k|
        if !a.key?(k)
          return [path + [k], "missing key in native", nil, b[k]]
        elsif !b.key?(k)
          return [path + [k], "missing key in pure", a[k], nil]
        else
          sub = first_diff_path(a[k], b[k], path + [k])
          return sub if sub
        end
      end
    else
      return [path, "value mismatch", a, b]
    end
    nil
  end

  def normalize_signature(sublayer, kind, detail, well_formed_tag = nil)
    # Collapse numeric indices in path to keep deduplication sharp without merging distinct bugs
    sig_detail = detail.to_s.gsub(/\d+/, "N")[0, 120]
    [sublayer, well_formed_tag, kind, sig_detail].compact.join("|")
  end

  def compare(req, native_res, pure_res, label: nil)
    sublayer = label || req["sublayer"]

    # 1. Crash / timeout checks
    if pure_res["status"] == "crash" || pure_res["status"] == "timeout"
      kind = "pure_#{pure_res["status"]}"
      return {
        kind: kind,
        well_formed: true,
        signature: normalize_signature(sublayer, kind, pure_res["error_class"]),
        detail: "#{pure_res["error_class"]}: #{pure_res["error_msg"]} stderr=#{pure_res["stderr"]}",
        native: native_res,
        pure: pure_res,
      }
    end
    if native_res["status"] == "crash" || native_res["status"] == "timeout"
      kind = "native_#{native_res["status"]}"
      return {
        kind: kind,
        well_formed: false,
        signature: normalize_signature(sublayer, kind, native_res["error_class"]),
        detail: "#{native_res["error_class"]}: #{native_res["error_msg"]}",
        native: native_res,
        pure: pure_res,
      }
    end

    # 2. Exception parity
    if native_res["status"] != pure_res["status"]
      kind = native_res["status"] == "error" ? "native_err_pure_ok" : "native_ok_pure_err"
      err_cls = native_res["status"] == "error" ? native_res["error_class"] : pure_res["error_class"]
      err_msg = native_res["status"] == "error" ? native_res["error_msg"] : pure_res["error_msg"]
      return {
        kind: kind,
        well_formed: native_res["status"] == "ok",
        signature: normalize_signature(sublayer, kind, err_cls),
        detail: "#{kind} (#{err_cls}: #{err_msg})",
        native: native_res,
        pure: pure_res,
      }
    end

    if native_res["status"] == "error" && pure_res["status"] == "error"
      if native_res["error_class"] != pure_res["error_class"]
        kind = "exception_class_mismatch"
        return {
          kind: kind,
          well_formed: true,
          signature: normalize_signature(sublayer, kind, "#{native_res["error_class"]}_vs_#{pure_res["error_class"]}"),
          detail: "native=#{native_res["error_class"]} (#{native_res["error_msg"]}) vs pure=#{pure_res["error_class"]} (#{pure_res["error_msg"]})",
          native: native_res,
          pure: pure_res,
        }
      end
      return nil
    end

    # 3. Layer-specific comparisons
    case req["layer"]
    when "layer1"
      well_formed = if %w[html5 html5_frag].include?(req["sublayer"])
        true # HTML5 has a deterministic WHATWG spec even for invalid inputs
      else
        native_res["error_count"].to_i == 0
      end
      wf_tag = well_formed ? "wf" : "malformed"

      if native_res["dom"] != pure_res["dom"]
        dp = first_diff_path(native_res["dom"], pure_res["dom"])
        detail = dp ? "DOM diff at #{dp[0].inspect}: #{dp[1]} (native=#{dp[2].inspect[0, 120]} vs pure=#{dp[3].inspect[0, 120]})" : "DOM diff"
        # Classify DOM diff by structural slot for clean dedup
        slot_hint = dp ? "#{dp[0].last}_#{dp[1]}_#{dp[2].is_a?(Array) ? dp[2][0] : dp[2].class}_#{dp[3].is_a?(Array) ? dp[3][0] : dp[3].class}" : "dom"
        return {
          kind: "dom_mismatch",
          well_formed: well_formed,
          signature: normalize_signature(sublayer, "dom_mismatch", slot_hint, wf_tag),
          detail: detail,
          native: native_res,
          pure: pure_res,
        }
      end

      if native_res["serialized"] != pure_res["serialized"]
        kind = req["sublayer"] == "c14n" ? "c14n_mismatch" : "serialization_mismatch"
        n_s = native_res["serialized"].inspect
        p_s = pure_res["serialized"].inspect
        # Find first differing char index for signature hint
        hint = first_str_diff_hint(native_res["serialized"], pure_res["serialized"])
        return {
          kind: kind,
          well_formed: well_formed,
          signature: normalize_signature(sublayer, kind, hint, wf_tag),
          detail: "#{kind}: native=#{n_s[0, 160]} vs pure=#{p_s[0, 160]}",
          native: native_res,
          pure: pure_res,
        }
      end

    when "layer2"
      if req["sublayer"] == "xml_reader_io"
        if native_res["rows"] != pure_res["rows"]
          dp = first_diff_path(native_res["rows"], pure_res["rows"])
          detail = dp ? "Reader diff at #{dp[0].inspect}: #{dp[1]} (native=#{dp[2].inspect[0, 120]} vs pure=#{dp[3].inspect[0, 120]})" : "Reader diff"
          slot_hint = dp ? "col_#{dp[0][1]}_#{dp[1]}" : "rows"
          return {
            kind: "reader_mismatch",
            well_formed: true,
            signature: normalize_signature(sublayer, "reader_mismatch", slot_hint),
            detail: detail,
            native: native_res,
            pure: pure_res,
          }
        end
      else
        wf = !native_res["had_error"]
        wf_tag = wf ? "wf" : "malformed"
        if native_res["events"] != pure_res["events"]
          dp = first_diff_path(native_res["events"], pure_res["events"])
          ev_n = dp && dp[2].is_a?(Array) ? dp[2][0] : dp&.dig(2).class
          ev_p = dp && dp[3].is_a?(Array) ? dp[3][0] : dp&.dig(3).class
          detail = dp ? "SAX diff at #{dp[0].inspect}: #{dp[1]} (native=#{dp[2].inspect[0, 120]} vs pure=#{dp[3].inspect[0, 120]})" : "SAX diff"
          return {
            kind: "sax_events_mismatch",
            well_formed: wf,
            signature: normalize_signature(sublayer, "sax_events_mismatch", "#{dp&.dig(0)&.dig(1)}_#{ev_n}_#{ev_p}_#{dp&.dig(1)}", wf_tag),
            detail: detail,
            native: native_res,
            pure: pure_res,
          }
        end
      end

    when "layer3"
      if native_res["op_errors"] != pure_res["op_errors"]
        return {
          kind: "dom_op_error_mismatch",
          well_formed: true,
          signature: normalize_signature(sublayer, "dom_op_error_mismatch", "#{native_res["op_errors"].map { |x| x[1..2] }}_vs_#{pure_res["op_errors"].map { |x| x[1..2] }}"),
          detail: "op_errors native=#{native_res["op_errors"].inspect} vs pure=#{pure_res["op_errors"].inspect}",
          native: native_res,
          pure: pure_res,
        }
      end
      if native_res["decorator_count"] != pure_res["decorator_count"]
        return {
          kind: "decorator_mismatch",
          well_formed: true,
          signature: normalize_signature(sublayer, "decorator_mismatch", "count"),
          detail: "decorator_count native=#{native_res["decorator_count"]} vs pure=#{pure_res["decorator_count"]}",
          native: native_res,
          pure: pure_res,
        }
      end
      if native_res["dom"] != pure_res["dom"]
        dp = first_diff_path(native_res["dom"], pure_res["dom"])
        detail = dp ? "DOM seq diff at #{dp[0].inspect}: #{dp[1]} (native=#{dp[2].inspect[0, 120]} vs pure=#{dp[3].inspect[0, 120]})" : "DOM seq diff"
        ops_sig = (req["ops"] || []).map { |o| o["op"] }.uniq.sort.first(3).join("+")
        return {
          kind: "dom_seq_mismatch",
          well_formed: true,
          signature: normalize_signature(sublayer, "dom_seq_mismatch", "#{ops_sig}_#{dp&.dig(1)}"),
          detail: detail,
          native: native_res,
          pure: pure_res,
        }
      end
      if native_res["serialized"] != pure_res["serialized"]
        return {
          kind: "dom_seq_serialization_mismatch",
          well_formed: true,
          signature: normalize_signature(sublayer, "dom_seq_serialization_mismatch", first_str_diff_hint(native_res["serialized"], pure_res["serialized"])),
          detail: "native=#{native_res["serialized"].inspect[0, 140]} vs pure=#{pure_res["serialized"].inspect[0, 140]}",
          native: native_res,
          pure: pure_res,
        }
      end

    when "layer4"
      if native_res["kind"] != pure_res["kind"]
        return {
          kind: "query_result_kind_mismatch",
          well_formed: true,
          signature: normalize_signature(sublayer, "query_result_kind_mismatch", "#{native_res["kind"]}_vs_#{pure_res["kind"]}"),
          detail: "native=#{native_res["kind"]} vs pure=#{pure_res["kind"]}",
          native: native_res,
          pure: pure_res,
        }
      end
      if native_res["kind"] == "nodeset"
        # Upstream Nokogiri 1.19.7 XPathVisitor#visit_dash_match emits unparenthesized
        # `@attr='v' or starts-with(@attr,concat('v','-'))`, which has wrong precedence
        # when combined with another condition (`and`) in the same compound selector
        # (e.g. `.empty[lang|='en']` or `[lang|='en']:last-child:not(:last-child)`).
        # Pure-Ruby's CssMatcher evaluates W3C CSS3 semantics correctly here.
        if req["sublayer"] == "css" && req["query"].include?("|=") &&
            req["query"].match?(/(?:\.|#|\[|:)[^\s,>+~]*\[[^\]]*\|=|\[[^\]]*\|=[^\]]*\](?:\.|#|\[|:)/)
          return nil
        end
        if native_res["paths"] != pure_res["paths"]
          # Include query feature hint in signature so distinct CSS/XPath bugs aren't collapsed
          q_hint = query_feature_hint(req["sublayer"], req["query"])
          return {
            kind: "query_nodeset_mismatch",
            well_formed: true,
            signature: normalize_signature(sublayer, "query_nodeset_mismatch", "#{req["doc_kind"]}_#{q_hint}"),
            detail: "query=#{req["query"].inspect} native_len=#{native_res["paths"].length} pure_len=#{pure_res["paths"].length} native=#{native_res["paths"].first(6).inspect} pure=#{pure_res["paths"].first(6).inspect}",
            native: native_res,
            pure: pure_res,
          }
        end
        if req["sublayer"] == "css" && native_res["at_path"] != pure_res["at_path"]
          q_hint = query_feature_hint(req["sublayer"], req["query"])
          return {
            kind: "css_at_path_mismatch",
            well_formed: true,
            signature: normalize_signature(sublayer, "css_at_path_mismatch", "#{req["doc_kind"]}_#{q_hint}"),
            detail: "at_css query=#{req["query"].inspect} native=#{native_res["at_path"].inspect} pure=#{pure_res["at_path"].inspect}",
            native: native_res,
            pure: pure_res,
          }
        end
        if req["sublayer"] == "css" && native_res["matches"] != pure_res["matches"]
          q_hint = query_feature_hint(req["sublayer"], req["query"])
          return {
            kind: "css_matches_mismatch",
            well_formed: true,
            signature: normalize_signature(sublayer, "css_matches_mismatch", "#{req["doc_kind"]}_#{q_hint}"),
            detail: "matches? query=#{req["query"].inspect} native=#{native_res["matches"].inspect} pure=#{pure_res["matches"].inspect}",
            native: native_res,
            pure: pure_res,
          }
        end
      elsif native_res["value"] != pure_res["value"]
        q_hint = query_feature_hint(req["sublayer"], req["query"])
        return {
          kind: "query_scalar_mismatch",
          well_formed: true,
          signature: normalize_signature(sublayer, "query_scalar_mismatch", q_hint),
          detail: "query=#{req["query"].inspect} native=#{native_res["value"].inspect} vs pure=#{pure_res["value"].inspect}",
          native: native_res,
          pure: pure_res,
        }
      end

    when "layer6"
      api_tag = "#{req["api"]}_#{req["input_enc"]}#{req["as_io"] ? "_io" : ""}"
      if native_res["doc_encoding"] != pure_res["doc_encoding"]
        return {
          kind: "ruby_api_doc_encoding_mismatch",
          well_formed: true,
          signature: normalize_signature(sublayer, "doc_encoding", "#{api_tag}_#{native_res["doc_encoding"]}_vs_#{pure_res["doc_encoding"]}"),
          detail: "api=#{req["api"]} enc=#{req["input_enc"]} parse_enc=#{req["parse_enc"].inspect} doc.encoding native=#{native_res["doc_encoding"].inspect} vs pure=#{pure_res["doc_encoding"].inspect}",
          native: native_res,
          pure: pure_res,
        }
      end
      if native_res["meta_encoding"] != pure_res["meta_encoding"]
        return {
          kind: "ruby_api_meta_encoding_mismatch",
          well_formed: true,
          signature: normalize_signature(sublayer, "meta_encoding", "#{api_tag}_#{native_res["meta_encoding"]}_vs_#{pure_res["meta_encoding"]}"),
          detail: "api=#{req["api"]} meta_encoding native=#{native_res["meta_encoding"].inspect} vs pure=#{pure_res["meta_encoding"].inspect}",
          native: native_res,
          pure: pure_res,
        }
      end
      if native_res["dom"] != pure_res["dom"]
        dp = first_diff_path(native_res["dom"], pure_res["dom"])
        detail = dp ? "DOM diff at #{dp[0].inspect}: #{dp[1]} (native=#{dp[2].inspect[0, 120]} vs pure=#{dp[3].inspect[0, 120]})" : "DOM diff"
        return {
          kind: "ruby_api_dom_mismatch",
          well_formed: true,
          signature: normalize_signature(sublayer, "dom_mismatch", "#{api_tag}_#{dp&.dig(1)}"),
          detail: "api=#{req["api"]} enc=#{req["input_enc"]} parse_enc=#{req["parse_enc"].inspect} #{detail}",
          native: native_res,
          pure: pure_res,
        }
      end
      if native_res["out_default"] != pure_res["out_default"]
        n_str = Base64.strict_decode64(native_res["out_default"]["b64"])
        p_str = Base64.strict_decode64(pure_res["out_default"]["b64"])
        return {
          kind: "ruby_api_out_default_mismatch",
          well_formed: true,
          signature: normalize_signature(sublayer, "out_default", "#{api_tag}_#{native_res["out_default"]["enc"]}_#{native_res["out_default"]["valid"]}_vs_#{pure_res["out_default"]["enc"]}_#{pure_res["out_default"]["valid"]}"),
          detail: "api=#{req["api"]} out_default native=(enc=#{native_res["out_default"]["enc"]} valid=#{native_res["out_default"]["valid"]} #{n_str.inspect[0, 120]}) vs pure=(enc=#{pure_res["out_default"]["enc"]} valid=#{pure_res["out_default"]["valid"]} #{p_str.inspect[0, 120]})",
          native: native_res,
          pure: pure_res,
        }
      end
      if native_res["out_enc"] != pure_res["out_enc"]
        return {
          kind: "ruby_api_out_enc_mismatch",
          well_formed: true,
          signature: normalize_signature(sublayer, "out_enc", "#{api_tag}_ser_#{req["ser_enc"]}"),
          detail: "api=#{req["api"]} ser_enc=#{req["ser_enc"].inspect} native=#{native_res["out_enc"].inspect[0, 160]} vs pure=#{pure_res["out_enc"].inspect[0, 160]}",
          native: native_res,
          pure: pure_res,
        }
      end
      if native_res["node_htmls"] != pure_res["node_htmls"]
        dp = first_diff_path(native_res["node_htmls"], pure_res["node_htmls"])
        return {
          kind: "ruby_api_node_html_mismatch",
          well_formed: true,
          signature: normalize_signature(sublayer, "node_html", "#{api_tag}_#{dp&.dig(0)&.inspect}"),
          detail: "api=#{req["api"]} node_htmls diff native=#{native_res["node_htmls"].inspect[0, 160]} vs pure=#{pure_res["node_htmls"].inspect[0, 160]}",
          native: native_res,
          pure: pure_res,
        }
      end
    end

    nil
  end

  def first_str_diff_hint(a, b)
    return "#{a.class}_vs_#{b.class}" unless a.is_a?(String) && b.is_a?(String)

    min_len = [a.length, b.length].min
    idx = 0
    idx += 1 while idx < min_len && a[idx] == b[idx]
    na = a[idx, 12].to_s
    nb = b[idx, 12].to_s
    return "hex_charref_vs_utf8" if na.start_with?("&#x") && !nb.start_with?("&#x")
    return "utf8_vs_hex_charref" if nb.start_with?("&#x") && !na.start_with?("&#x")
    return "empty_pi_space" if (a[[idx - 4, 0].max, 8].to_s.include?(" ?>") && b[[idx - 4, 0].max, 8].to_s.include?("?>"))
    return "xml_decl_on_html" if nb.start_with?("<?xml ") && !na.start_with?("<?xml ")
    return "meta_charset" if na.include?("meta charset") || nb.include?("meta charset")

    sa = a[[idx - 4, 0].max, 12].to_s.gsub(/[a-zA-Z0-9]+/, "W").gsub(/\s+/, "_")
    sb = b[[idx - 4, 0].max, 12].to_s.gsub(/[a-zA-Z0-9]+/, "W").gsub(/\s+/, "_")
    "#{sa}_vs_#{sb}"
  end

  def query_feature_hint(sublayer, q)
    return "empty" if q.nil? || q.empty?

    if sublayer == "css"
      feats = []
      feats << "not" if q.include?(":not(")
      feats << "has" if q.include?(":has(")
      feats << "nth" if q.include?(":nth-")
      feats << "ns" if q.include?("|") && !q.include?("|=")
      feats << "attr" if q.include?("[")
      feats << "comb" if q =~ /[>+~]/
      feats << "pseudo" if q.include?(":")
      feats.empty? ? "basic" : feats.join("_")
    else
      feats = []
      %w[substring-before substring-after substring string-length normalize-space translate concat
         local-name namespace-uri name count boolean not lang number sum floor ceiling round
         following-sibling preceding-sibling following preceding ancestor descendant parent self attribute namespace].each do |tok|
        feats << tok if q.include?(tok)
      end
      feats << "union" if q.include?("|")
      feats << "div" if q.include?(" div ")
      feats << "mod" if q.include?(" mod ")
      feats << "cmp" if q =~ /[<>!=]/
      feats.empty? ? "path" : feats.first(3).join("_")
    end
  end
end

class Shrinker
  MAX_STEPS = 140

  def initialize(eval_proc)
    @eval_proc = eval_proc
    @steps = 0
  end

  def shrink(req, target_kind)
    @steps = 0
    best = deep_dup(req)

    case best["layer"]
    when "layer1"
      best = simplify_layer1_opts(best, target_kind)
      best = shrink_bytes_field(best, "input_b64", target_kind)
    when "layer2"
      best = shrink_chunk_sizes(best, target_kind)
      best = shrink_bytes_field(best, "input_b64", target_kind)
      best = shrink_chunk_sizes(best, target_kind)
    when "layer3"
      best = shrink_dom_seq(best, target_kind)
    when "layer4"
      best = shrink_query_case(best, target_kind)
    when "layer6"
      best = shrink_ruby_api(best, target_kind)
    end

    best
  end

  private

  def deep_dup(obj)
    JSON.parse(JSON.generate(obj))
  end

  def reproduces?(candidate, target_kind)
    return false if @steps >= MAX_STEPS

    @steps += 1
    diff = @eval_proc.call(candidate)
    diff && diff[:kind] == target_kind
  end

  def simplify_layer1_opts(req, target_kind)
    best = req
    %w[parse_opts save_opts save_method].each do |field|
      next if best[field].nil?

      cand = deep_dup(best)
      cand[field] = nil
      best = cand if reproduces?(cand, target_kind)
    end
    best
  end

  def shrink_bytes_field(req, field, target_kind)
    raw = Base64.strict_decode64(req[field])
    return req if raw.bytesize <= 1

    best_raw = ddmin_bytes(raw) do |cand_raw|
      cand = deep_dup(req)
      cand[field] = Base64.strict_encode64(cand_raw)
      reproduces?(cand, target_kind)
    end

    out = deep_dup(req)
    out[field] = Base64.strict_encode64(best_raw)
    out
  end

  def ddmin_bytes(bytes, &pred)
    cur = bytes
    n = 2
    while cur.bytesize > 1 && @steps < MAX_STEPS
      chunk_len = (cur.bytesize.to_f / n).ceil
      reduced = false

      # Try taking single chunks first (fast dramatic reduction!)
      if n >= 2
        i = 0
        while i < cur.bytesize && @steps < MAX_STEPS
          sub = cur.byteslice(i, chunk_len)
          if sub && sub.bytesize < cur.bytesize && sub.bytesize > 0 && pred.call(sub)
            cur = sub
            n = 2
            reduced = true
            break
          end
          i += chunk_len
        end
        next if reduced
      end

      # Try removing single chunks (complement)
      i = 0
      while i < cur.bytesize && @steps < MAX_STEPS
        complement = cur.byteslice(0, i) + (cur.byteslice(i + chunk_len, cur.bytesize - i - chunk_len) || "".b)
        if complement.bytesize > 0 && complement.bytesize < cur.bytesize && pred.call(complement)
          cur = complement
          n = [n - 1, 2].max
          reduced = true
          break
        end
        i += chunk_len
      end
      next if reduced

      break if n >= cur.bytesize

      n = [n * 2, cur.bytesize].min
    end
    cur
  end

  def shrink_chunk_sizes(req, target_kind)
    best = req
    # First try simpler single constant chunk sizes
    [[1], [2], [3], [5], [1000]].each do |cs|
      next if best["chunk_sizes"] == cs

      cand = deep_dup(best)
      cand["chunk_sizes"] = cs
      if reproduces?(cand, target_kind)
        best = cand
        break
      end
    end
    best
  end

  def shrink_dom_seq(req, target_kind)
    best = req
    if best["use_decorator"]
      cand = deep_dup(best)
      cand["use_decorator"] = false
      best = cand if reproduces?(cand, target_kind)
    end

    # ddmin over ops array
    ops = best["ops"]
    if ops.length > 1
      n = 2
      while ops.length > 1 && @steps < MAX_STEPS
        chunk_len = (ops.length.to_f / n).ceil
        reduced = false
        i = 0
        while i < ops.length && @steps < MAX_STEPS
          comp = ops[0, i] + (ops[(i + chunk_len)..] || [])
          if !comp.empty? && comp.length < ops.length
            cand = deep_dup(best)
            cand["ops"] = comp
            if reproduces?(cand, target_kind)
              best = cand
              ops = comp
              n = [n - 1, 2].max
              reduced = true
              break
            end
          end
          i += chunk_len
        end
        next if reduced
        break if n >= ops.length

        n = [n * 2, ops.length].min
      end
    end

    # Try simplifying base doc to minimal xml/html
    minimal_base = best["doc_kind"] == "html4" ? "<html><body><div><p>a</p></div></body></html>" : "<root><a id=\"1\">x</a><b/></root>"
    cand = deep_dup(best)
    cand["base_b64"] = Base64.strict_encode64(minimal_base.b)
    best = cand if reproduces?(cand, target_kind)

    minimal_donor = best["doc_kind"] == "html4" ? "<html><body><span>d</span></body></html>" : "<donor><d>y</d></donor>"
    cand = deep_dup(best)
    cand["donor_b64"] = Base64.strict_encode64(minimal_donor.b)
    best = cand if reproduces?(cand, target_kind)

    best
  end

  def shrink_query_case(req, target_kind)
    best = req
    if best["context_idx"].to_i != 0
      cand = deep_dup(best)
      cand["context_idx"] = 0
      best = cand if reproduces?(cand, target_kind)
    end
    if best["ns_map"]
      cand = deep_dup(best)
      cand["ns_map"] = nil
      best = cand if reproduces?(cand, target_kind)
    end

    # Try shrinking document by removing lines
    doc_lines = Base64.strict_decode64(best["doc_b64"]).lines
    if doc_lines.length > 3
      changed = true
      while changed && @steps < MAX_STEPS
        changed = false
        (1...(doc_lines.length - 1)).each do |i|
          break if @steps >= MAX_STEPS

          cand_lines = doc_lines[0, i] + doc_lines[(i + 1)..]
          cand = deep_dup(best)
          cand["doc_b64"] = Base64.strict_encode64(cand_lines.join.b)
          if reproduces?(cand, target_kind)
            best = cand
            doc_lines = cand_lines
            changed = true
            break
          end
        end
      end
    end

    # Try simplifying comma-separated CSS or union XPath
    q = best["query"]
    sep = best["sublayer"] == "css" ? ", " : " | "
    if q.include?(sep)
      q.split(sep).each do |part|
        cand = deep_dup(best)
        cand["query"] = part.strip
        if reproduces?(cand, target_kind)
          best = cand
          break
        end
      end
    end

    best
  end

  def shrink_ruby_api(req, target_kind)
    best = req
    if best["as_io"]
      cand = deep_dup(best)
      cand["as_io"] = false
      best = cand if reproduces?(cand, target_kind)
    end
    %w[ser_enc parse_enc].each do |field|
      next if best[field].nil?

      cand = deep_dup(best)
      cand[field] = nil
      best = cand if reproduces?(cand, target_kind)
    end
    shrink_bytes_field(best, "input_b64", target_kind)
  end
end

# ---------------- CLI & Main Runner ----------------

options = {
  seed: Random.new_seed & 0xFFFFFFFF,
  iterations: nil,
  seconds: 60.0,
  seconds_explicit: false,
  layers: ALL_SUBLAYERS.dup,
  layers_explicit: false,
  corpus_dirs: [],
  shrink: true,
  max_findings: 300,
  timeout: 5.0,
  jit: "zjit",
  ruby: DEFAULT_RUBY,
  report: nil,
  record: false,
  record_path: DEFAULT_RECORD_PATH,
  verbose: false,
}

OptionParser.new do |opts|
  opts.banner = "Usage: ruby scripts/diff_fuzz.rb [options]"

  opts.on("--seed INT", Integer, "Deterministic PRNG seed") { |v| options[:seed] = v }
  opts.on("--iterations N", Integer, "Total number of test cases to execute (overrides --seconds when set without --seconds)") do |v|
    options[:iterations] = [v, 1].max
  end
  opts.on("--seconds SEC", Float, "Wall-time budget in seconds (default: #{options[:seconds]})") do |v|
    options[:seconds] = [v, 1.0].max
    options[:seconds_explicit] = true
  end
  opts.on("--layers LIST", String, "Comma-separated sublayers or aliases (layer1..layer5, verify, all, #{ALL_SUBLAYERS.join(",")})") do |v|
    chosen = []
    v.split(",").map(&:strip).reject(&:empty?).each do |tok|
      if LAYER_ALIASES.key?(tok)
        chosen.concat(LAYER_ALIASES[tok])
      elsif ALL_SUBLAYERS.include?(tok)
        chosen << tok
      else
        raise OptionParser::InvalidArgument, "Unknown layer: #{tok}"
      end
    end
    options[:layers] = chosen.uniq
    options[:layers_explicit] = true
  end
  opts.on("--corpus DIRS", String, "Comma-separated corpus directories (repeatable)") do |v|
    options[:corpus_dirs].concat(v.split(",").map(&:strip).reject(&:empty?))
  end
  opts.on("--[no-]shrink", "Automatically delta-minimize failing inputs (default: true)") { |v| options[:shrink] = v }
  opts.on("--max-findings N", Integer, "Stop collecting new unique findings after N (default: #{options[:max_findings]})") { |v| options[:max_findings] = v }
  opts.on("--timeout SEC", Float, "Per-case worker timeout seconds (default: #{options[:timeout]})") { |v| options[:timeout] = v }
  opts.on("--jit MODE", %w[zjit yjit none], "JIT mode for workers: zjit (default), yjit, none") { |v| options[:jit] = v }
  opts.on("--ruby PATH", String, "Ruby binary path (default: #{DEFAULT_RUBY})") { |v| options[:ruby] = v }
  opts.on("--report PATH", String, "Write JSON report of all findings and stats to PATH") { |v| options[:report] = v }
  opts.on("--record", "Record summary metrics to metrics/fuzzing.json") { options[:record] = true }
  opts.on("--record-path PATH", String, "Override --record output path (default: #{DEFAULT_RECORD_PATH})") do |v|
    options[:record] = true
    options[:record_path] = v
  end
  opts.on("-v", "--verbose", "Print every new finding immediately") { options[:verbose] = true }
end.parse!

if options[:record]
  options[:layers] = VERIFICATION_LAYERS.dup unless options[:layers_explicit]
  options[:iterations] = 3000 if options[:iterations].nil? && !options[:seconds_explicit]
end

jit_flags = case options[:jit]
when "zjit" then ["--zjit"]
when "yjit" then ["--yjit"]
else []
end

external_corpus = FuzzCorpus.load_external(options[:corpus_dirs])
rng = Random.new(options[:seed])
gen = FuzzGenerator.new(rng: rng, external_corpus: external_corpus)

need_native = (options[:layers] - ["self_diff"]).any?
need_self = options[:layers].include?("self_diff")

puts "=== Nokogiri Pure-Ruby Differential Fuzzer ==="
puts "  Seed:        #{options[:seed]}"
puts "  Ruby:        #{options[:ruby]} (#{jit_flags.empty? ? "interpreter" : jit_flags.join(" ")})"
puts "  Layers:      #{options[:layers].join(", ")}"
puts "  Budget:      #{options[:iterations] ? "#{options[:iterations]} iterations" : "#{options[:seconds]}s"} (shrink=#{options[:shrink]})"
puts "  Corpus:      #{external_corpus[:xml].length} external XML + #{external_corpus[:html].length} external HTML files"

workers = {}
begin
  workers[:pure] = PersistentWorker.new(ruby_bin: options[:ruby], jit_flags: jit_flags, mode: "pure", timeout: options[:timeout])
  puts "  Pure worker:   Nokogiri #{workers[:pure].handshake["version"]} (pure_ruby=#{workers[:pure].handshake["pure_ruby"]}, uses_libxml=#{workers[:pure].handshake["uses_libxml"]})"

  if need_native
    workers[:native] = PersistentWorker.new(ruby_bin: options[:ruby], jit_flags: jit_flags, mode: "native", timeout: options[:timeout])
    puts "  Native worker: Nokogiri #{workers[:native].handshake["version"]} (pure_ruby=#{workers[:native].handshake["pure_ruby"]})"
  end

  if need_self
    workers[:pure_interp] = PersistentWorker.new(ruby_bin: options[:ruby], jit_flags: [], mode: "pure", timeout: options[:timeout])
    workers[:pure_fallback] = PersistentWorker.new(ruby_bin: options[:ruby], jit_flags: jit_flags, mode: "pure_fallback", timeout: options[:timeout])
    workers[:pure_ractor] = PersistentWorker.new(ruby_bin: options[:ruby], jit_flags: jit_flags, mode: "pure_ractor", timeout: options[:timeout])
    puts "  Self-diff:     interp + BinaryBuffer::Fallback (fallback=#{workers[:pure_fallback].handshake["fallback"]}) + Ractor workers ready"
  end
  puts

  counts_by_layer = Hash.new(0)
  crashes_by_layer = Hash.new(0)
  timeouts_by_layer = Hash.new(0)
  findings_by_sig = {}
  total_cases = 0
  total_diffs = 0
  total_crashes = 0
  total_timeouts = 0
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  last_progress = t0

  def format_req_preview(req)
    case req["layer"]
    when "layer1", "layer2"
      raw = Base64.strict_decode64(req["input_b64"])
      extra = []
      extra << "parse_opts=#{req["parse_opts"]}" if req["parse_opts"]
      extra << "save_opts=#{req["save_opts"]}" if req["save_opts"]
      extra << "save_method=#{req["save_method"]}" if req["save_method"]
      extra << "c14n=#{req["c14n_opts"]}" if req["c14n_opts"]
      extra << "chunks=#{req["chunk_sizes"].inspect}" if req["chunk_sizes"]
      "input=#{raw.inspect[0, 180]}#{extra.empty? ? "" : " (#{extra.join(", ")})"}"
    when "layer3"
      "kind=#{req["doc_kind"]} dec=#{req["use_decorator"]} ops=#{req["ops"].map { |o| o["op"] }.inspect}"
    when "layer4"
      "kind=#{req["doc_kind"]} ctx=#{req["context_idx"]} ns=#{req["ns_map"].inspect} query=#{req["query"].inspect}"
    when "layer6"
      raw = Base64.strict_decode64(req["input_b64"])
      "api=#{req["api"]} enc=#{req["input_enc"]} io=#{req["as_io"]} parse_enc=#{req["parse_enc"].inspect} ser_enc=#{req["ser_enc"].inspect} input=#{raw.inspect[0, 140]}"
    else
      req.inspect[0, 180]
    end
  end

  # Weighted round-robin schedule across selected layers
  schedule = options[:layers]
  sched_idx = 0

  loop do
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
    break if options[:iterations] && total_cases >= options[:iterations]
    break if !options[:iterations] && elapsed >= options[:seconds]
    break if options[:iterations] && options[:seconds] && elapsed >= options[:seconds] && ARGV.include?("--seconds")

    sublayer = schedule[sched_idx % schedule.length]
    sched_idx += 1

    if sublayer == "self_diff"
      # Pick a representative case from layers 1-4 & 6
      sub_pick = gen.pick(%w[xml html4 html5 xml_frag html4_frag html5_frag c14n xml_push html4_push xml_reader_io dom_seq css xpath ruby_api])
      req = case sub_pick
      when "xml", "html4", "html5", "xml_frag", "html4_frag", "html5_frag", "c14n" then gen.gen_layer1(sub_pick)
      when "xml_push", "html4_push", "xml_reader_io" then gen.gen_layer2(sub_pick)
      when "dom_seq" then gen.gen_layer3
      when "ruby_api" then gen.gen_ruby_api
      else gen.gen_layer4(sub_pick)
      end

      pure_zjit = workers[:pure].call(req)
      mode_pairs = [
        ["self_zjit_vs_interp", :pure_interp],
        ["self_binary_buffer_fallback", :pure_fallback],
      ]
      # Run Ractor check on every 2nd self_diff case to keep throughput high
      mode_pairs << ["self_ractor", :pure_ractor] if (counts_by_layer["self_diff"] % 2) == 0

      mode_pairs.each do |mode_label, wkey|
        other_res = workers[wkey].call(req)
        if pure_zjit["status"] == "crash" || other_res["status"] == "crash"
          total_crashes += 1
          crashes_by_layer["self_diff"] += 1
        end
        if pure_zjit["status"] == "timeout" || other_res["status"] == "timeout"
          total_timeouts += 1
          timeouts_by_layer["self_diff"] += 1
        end
        next if pure_zjit == other_res

        diff = DiffOracle.compare(req, pure_zjit, other_res, label: "#{mode_label}:#{req["sublayer"]}")
        if diff.nil?
          # Exact responses differed in some secondary field (e.g. error_count)
          diff = {
            kind: "self_diff_mismatch",
            well_formed: true,
            signature: "#{mode_label}|#{req["sublayer"]}|mismatch",
            detail: "zjit=#{pure_zjit.inspect[0, 140]} vs #{wkey}=#{other_res.inspect[0, 140]}",
            native: pure_zjit,
            pure: other_res,
          }
        end

        total_diffs += 1
        sig = diff[:signature]
        if !findings_by_sig.key?(sig) && findings_by_sig.length < options[:max_findings]
          shrunk_req = req
          shrunk_diff = diff
          if options[:shrink]
            shrinker = Shrinker.new(lambda do |cand|
              rz = workers[:pure].call(cand)
              ro = workers[wkey].call(cand)
              return nil if rz == ro

              DiffOracle.compare(cand, rz, ro, label: "#{mode_label}:#{cand["sublayer"]}") || { kind: diff[:kind] }
            end)
            shrunk_req = shrinker.shrink(req, diff[:kind])
            rz2 = workers[:pure].call(shrunk_req)
            ro2 = workers[wkey].call(shrunk_req)
            shrunk_diff = DiffOracle.compare(shrunk_req, rz2, ro2, label: "#{mode_label}:#{shrunk_req["sublayer"]}") || diff
          end
          findings_by_sig[sig] = {
            "signature" => sig,
            "layer" => "self_diff",
            "sublayer" => "#{mode_label}:#{shrunk_req["sublayer"]}",
            "kind" => shrunk_diff[:kind],
            "well_formed" => shrunk_diff[:well_formed],
            "count" => 1,
            "detail" => shrunk_diff[:detail],
            "request" => shrunk_req,
            "native" => shrunk_diff[:native],
            "pure" => shrunk_diff[:pure],
          }
          if options[:verbose]
            puts "  [NEW #{findings_by_sig.length}] #{sig} :: #{format_req_preview(shrunk_req)}"
            puts "        #{shrunk_diff[:detail]}"
          end
        elsif findings_by_sig.key?(sig)
          findings_by_sig[sig]["count"] += 1
        end
      end

      counts_by_layer["self_diff"] += 1
      total_cases += 1
    else
      req = case sublayer
      when "xml", "html4", "html5", "xml_frag", "html4_frag", "html5_frag", "c14n"
        gen.gen_layer1(sublayer)
      when "xml_push", "html4_push", "xml_reader_io"
        gen.gen_layer2(sublayer)
      when "dom_seq"
        gen.gen_layer3
      when "css", "xpath"
        gen.gen_layer4(sublayer)
      when "ruby_api"
        gen.gen_ruby_api
      end

      native_res = workers[:native].call(req)
      pure_res = workers[:pure].call(req)
      if pure_res["status"] == "crash"
        total_crashes += 1
        crashes_by_layer[sublayer] += 1
      elsif pure_res["status"] == "timeout"
        total_timeouts += 1
        timeouts_by_layer[sublayer] += 1
      end
      diff = DiffOracle.compare(req, native_res, pure_res)

      if diff
        total_diffs += 1
        sig = diff[:signature]
        if !findings_by_sig.key?(sig) && findings_by_sig.length < options[:max_findings]
          shrunk_req = req
          shrunk_diff = diff
          if options[:shrink]
            shrinker = Shrinker.new(lambda do |cand|
              rn = workers[:native].call(cand)
              rp = workers[:pure].call(cand)
              DiffOracle.compare(cand, rn, rp)
            end)
            shrunk_req = shrinker.shrink(req, diff[:kind])
            rn2 = workers[:native].call(shrunk_req)
            rp2 = workers[:pure].call(shrunk_req)
            shrunk_diff = DiffOracle.compare(shrunk_req, rn2, rp2) || diff
          end

          # Deduplicate again under shrunk signature too
          final_sig = shrunk_diff[:signature]
          if findings_by_sig.key?(final_sig)
            findings_by_sig[final_sig]["count"] += 1
          else
            findings_by_sig[final_sig] = {
              "signature" => final_sig,
              "layer" => shrunk_req["layer"],
              "sublayer" => shrunk_req["sublayer"],
              "kind" => shrunk_diff[:kind],
              "well_formed" => shrunk_diff[:well_formed],
              "count" => 1,
              "detail" => shrunk_diff[:detail],
              "request" => shrunk_req,
              "native" => shrunk_diff[:native],
              "pure" => shrunk_diff[:pure],
            }
            if options[:verbose]
              wf_str = shrunk_diff[:well_formed] ? "WF" : "MALFORMED"
              puts "  [NEW #{findings_by_sig.length}] [#{wf_str}] #{final_sig} :: #{format_req_preview(shrunk_req)}"
              puts "        #{shrunk_diff[:detail]}"
            end
          end
        elsif findings_by_sig.key?(sig)
          findings_by_sig[sig]["count"] += 1
        end
      end

      counts_by_layer[sublayer] += 1
      total_cases += 1
    end

    now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    if (now - last_progress) >= 10.0
      rate = (total_cases / (now - t0)).round(1)
      wf_n = findings_by_sig.values.count { |f| f["well_formed"] }
      mf_n = findings_by_sig.length - wf_n
      puts format("  [%5.1fs] %6d cases (%6.1f/s) | unique findings: %d (well-formed/spec: %d, malformed-recovery: %d) | total diffs: %d",
                  now - t0, total_cases, rate, findings_by_sig.length, wf_n, mf_n, total_diffs)
      $stdout.flush
      last_progress = now
    end
  end

  total_elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
  rate = total_elapsed > 0 ? (total_cases / total_elapsed).round(1) : 0.0

  wf_findings = findings_by_sig.values.select { |f| f["well_formed"] }.sort_by { |f| [f["layer"], f["sublayer"], -f["count"]] }
  mf_findings = findings_by_sig.values.reject { |f| f["well_formed"] }.sort_by { |f| [f["layer"], f["sublayer"], -f["count"]] }

  puts
  puts "=== Differential Fuzzing Summary ==="
  puts format("  Seed: %d | Cases: %d | Elapsed: %.2fs (%.1f cases/s)", options[:seed], total_cases, total_elapsed, rate)
  puts "  Per-layer counts: #{counts_by_layer.sort.map { |k, v| "#{k}=#{v}" }.join(", ")}"
  puts "  Total raw divergences: #{total_diffs}"
  puts "  Unique findings: #{findings_by_sig.length} (well-formed/spec/query/DOM/self: #{wf_findings.length}, malformed-recovery: #{mf_findings.length})"

  unless wf_findings.empty?
    puts
    puts "--- High-Priority Findings (Well-Formed / HTML5 / Streaming / DOM / Query / Self-Diff) ---"
    wf_findings.each_with_index do |f, i|
      puts format("  %2d. [x%d] %s (%s)", i + 1, f["count"], f["signature"], f["kind"])
      puts "      #{format_req_preview(f["request"])}"
      puts "      #{f["detail"]}"
    end
  end

  unless mf_findings.empty?
    puts
    puts "--- Malformed-Input Recovery Divergences ---"
    mf_findings.each_with_index do |f, i|
      puts format("  %2d. [x%d] %s (%s)", i + 1, f["count"], f["signature"], f["kind"])
      puts "      #{format_req_preview(f["request"])}"
      puts "      #{f["detail"]}"
    end
  end

  if options[:report]
    report_data = {
      "timestamp" => Time.now.utc.iso8601,
      "seed" => options[:seed],
      "elapsed_s" => total_elapsed.round(3),
      "total_cases" => total_cases,
      "cases_per_sec" => rate,
      "counts_by_layer" => counts_by_layer,
      "total_diffs" => total_diffs,
      "unique_findings" => findings_by_sig.length,
      "well_formed_findings" => wf_findings,
      "malformed_findings" => mf_findings,
    }
    File.write(options[:report], "#{JSON.pretty_generate(report_data)}\n")
    puts
    puts "  Report written to #{options[:report]}"
  end

  if options[:record]
    commit_out = IO.popen(["git", "-C", ROOT, "rev-parse", "--short", "HEAD"], err: File::NULL, &:read)
    commit_sha = $?.success? && !commit_out.strip.empty? ? commit_out.strip : "unknown"
    ruby_desc_out = IO.popen([options[:ruby], *jit_flags, "-e", "print RUBY_DESCRIPTION"], err: File::NULL, &:read)
    ruby_desc = $?.success? && !ruby_desc_out.strip.empty? ? ruby_desc_out.strip : RUBY_DESCRIPTION
    native_ver = workers[:native]&.handshake&.dig("version") || "unknown"

    prev_campaign_cases = CAMPAIGN_BASE_CASES
    prev_record_path = if File.exist?(options[:record_path])
      options[:record_path]
    else
      tracked = File.join(TRACKED_METRICS_DIR, "fuzzing.json")
      File.exist?(tracked) ? tracked : nil
    end
    if prev_record_path
      begin
        prev = JSON.parse(File.read(prev_record_path))
        prev_total = prev.dig("campaign", "total_cases_run").to_i
        prev_campaign_cases = [prev_total, CAMPAIGN_BASE_CASES].max
      rescue StandardError
        prev_campaign_cases = CAMPAIGN_BASE_CASES
      end
    end

    wf_by_layer = Hash.new(0)
    mf_by_layer = Hash.new(0)
    wf_findings.each do |f|
      key = f["layer"] == "self_diff" ? "self_diff" : f["sublayer"]
      wf_by_layer[key] += f["count"].to_i
    end
    mf_findings.each do |f|
      key = f["layer"] == "self_diff" ? "self_diff" : f["sublayer"]
      mf_by_layer[key] += f["count"].to_i
    end

    layer_rows = options[:layers].map do |id|
      meta = LAYER_METADATA.fetch(id, { name: id, notes: "" })
      {
        "id" => id,
        "name" => meta[:name],
        "cases" => counts_by_layer[id],
        "divergences" => wf_by_layer[id],
        "malformed_diffs" => mf_by_layer[id],
        "crashes" => crashes_by_layer[id],
        "timeouts" => timeouts_by_layer[id],
        "notes" => meta[:notes],
      }
    end

    wf_total = wf_by_layer.values.sum
    mf_total = mf_by_layer.values.sum

    record_payload = {
      "updated_at" => Time.now.utc.iso8601,
      "commit" => commit_sha,
      "ruby_version" => ruby_desc,
      "native_nokogiri_version" => native_ver,
      "campaign" => {
        "total_cases_run" => prev_campaign_cases + total_cases,
        "bugs_found_and_fixed" => CAMPAIGN_BUGS_FIXED,
        "files_fixed" => CAMPAIGN_FILES_FIXED,
      },
      "latest_run" => {
        "seed" => options[:seed],
        "duration_s" => total_elapsed.round(2),
        "total_cases" => total_cases,
        "cases_per_sec" => rate,
        "divergences" => wf_total,
        "malformed_diffs" => mf_total,
        "unique_findings" => wf_findings.length,
        "crashes" => total_crashes,
        "timeouts" => total_timeouts,
        "layers" => layer_rows,
      },
    }

    FileUtils.mkdir_p(File.dirname(options[:record_path]))
    tmp_path = "#{options[:record_path]}.tmp.#{Process.pid}"
    File.write(tmp_path, "#{JSON.pretty_generate(record_payload)}\n")
    File.rename(tmp_path, options[:record_path])
    puts
    puts "  Metrics recorded to #{options[:record_path]}"
  end

  exit(wf_findings.empty? ? 0 : 1)
ensure
  workers.each_value do |w|
    w&.close
  rescue StandardError
    nil
  end
end
