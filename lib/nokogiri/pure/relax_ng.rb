# frozen_string_literal: true

require_relative "xsd_datatypes"

module Nokogiri
  module Pure
    # Pure-Ruby RELAX NG (ISO/IEC 19757-2 XML syntax) compiler and Brzozowski
    # derivative validator (James Clark's algorithm).
    # Shape-stable, integer-tagged pattern nodes for ZJIT speed, zero DOM mutation,
    # and re-entrant per-call validation.
    module RelaxNG
      RNG_NS           = XsdDatatypes::RELAXNG_NS
      XSD_DATATYPES_NS = XsdDatatypes::XSD_DATATYPES_NS
      XML_NS           = XsdDatatypes::XML_NS

      XML_FROM_RELAXNGP = 18
      XML_FROM_RELAXNGV = 19
      ERR_LEVEL_ERROR   = 2
      ERR_LEVEL_FATAL   = 3

      # Pattern integer kind tags (monomorphic dispatch for ZJIT)
      P_NOT_ALLOWED = 0
      P_EMPTY       = 1
      P_TEXT        = 2
      P_CHOICE      = 3
      P_GROUP       = 4
      P_INTERLEAVE  = 5
      P_ONE_OR_MORE = 6
      P_ELEMENT     = 7
      P_ATTRIBUTE   = 8
      P_DATA        = 9
      P_VALUE       = 10
      P_LIST        = 11
      P_AFTER       = 12
      P_REF         = 13

      # Name class integer kind tags
      NC_NAME    = 1
      NC_ANY     = 2
      NC_NS      = 3
      NC_CHOICE  = 4

      # Precompiled DFA transition fast-path tags
      T_GENERAL           = 0
      T_TEXT_NO_ATTR      = 1
      T_EMPTY_NO_ATTR     = 2
      T_CONTAINER_NO_ATTR = 3

      class DfaTransition
        attr_reader :ns, :local, :no_ns, :fast_kind, :content_state, :following_state

        def initialize(ns, local, fast_kind, content_state, following_state)
          @ns              = ns
          @local           = local
          @no_ns           = ns.empty?
          @fast_kind       = fast_kind
          @content_state   = content_state
          @following_state = following_state
        end
      end

      class DfaState
        attr_reader :nullable, :t_local, :t_ns, :t_no_ns, :t_fast_kind, :t_content, :t_following, :t_first, :t_more

        def initialize(nullable)
          @nullable    = nullable
          @t_local     = nil
          @t_ns        = ""
          @t_no_ns     = true
          @t_fast_kind = T_GENERAL
          @t_content   = nil
          @t_following = nil
          @t_first     = nil
          @t_more      = nil
        end

        def _set_transitions(first_tr, more_arr)
          if first_tr
            @t_local     = first_tr.local
            @t_ns        = first_tr.ns
            @t_no_ns     = first_tr.no_ns
            @t_fast_kind = first_tr.fast_kind
            @t_content   = first_tr.content_state
            @t_following = first_tr.following_state
            @t_first     = first_tr
          end
          @t_more = more_arr
        end
      end

      class NameClass
        attr_reader :kind, :ns, :local, :a, :b

        def initialize(kind, ns, local, a, b)
          @kind  = kind
          @ns    = ns || ""
          @local = local
          @a     = a # except NameClass for ANY/NS, or left NameClass for CHOICE
          @b     = b # right NameClass for CHOICE
        end

        def matches?(ns, local)
          case @kind
          when NC_NAME
            @local == local && @ns == ns
          when NC_ANY
            @a.nil? || !@a.matches?(ns, local)
          when NC_NS
            @ns == ns && (@a.nil? || !@a.matches?(ns, local))
          when NC_CHOICE
            @a.matches?(ns, local) || @b.matches?(ns, local)
          else
            false
          end
        end

        def describe
          case @kind
          when NC_NAME
            @ns.empty? ? @local : "{#{@ns}}#{@local}"
          when NC_ANY
            "*"
          when NC_NS
            "{#{@ns}}*"
          when NC_CHOICE
            "#{@a.describe}|#{@b.describe}"
          else
            "?"
          end
        end
      end

      # Unified shape-stable Pattern class (all ivars initialized in deterministic order)
      class Pattern
        attr_reader :kind, :p1, :p2, :nc, :data_lib, :data_type, :data_val, :data_facets, :ns_map, :name
        attr_accessor :nullable, :target, :id, :open_exact, :close_next, :end_next

        def initialize(kind, p1 = nil, p2 = nil, nc = nil,
                       data_lib = nil, data_type = nil, data_val = nil,
                       data_facets = nil, ns_map = nil, name = nil, nullable = false)
          @kind        = kind
          @p1          = p1
          @p2          = p2
          @nc          = nc
          @data_lib    = data_lib
          @data_type   = data_type
          @data_val    = data_val
          @data_facets = data_facets
          @ns_map      = ns_map
          @name        = name
          @nullable    = nullable
          @target      = nil
          @id          = 0
          @open_exact  = nil
          @close_next  = nil
          @end_next    = nil
        end
      end

      # Canonical singleton patterns use IDs outside the compiled-state range.
      NOT_ALLOWED = Pattern.new(P_NOT_ALLOWED, nil, nil, nil, nil, nil, nil, nil, nil, nil, false)
      NOT_ALLOWED.id = 3
      NOT_ALLOWED.freeze
      EMPTY = Pattern.new(P_EMPTY, nil, nil, nil, nil, nil, nil, nil, nil, nil, true)
      EMPTY.id = 1
      EMPTY.freeze
      TEXT = Pattern.new(P_TEXT, nil, nil, nil, nil, nil, nil, nil, nil, nil, true)
      TEXT.id = 2
      TEXT.freeze

      # Smart pattern constructors (algebraic simplification)
      module Builders
        def make_choice(p1, p2)
          return p2 if p1.equal?(NOT_ALLOWED)
          return p1 if p2.equal?(NOT_ALLOWED)
          return p1 if p1.equal?(p2)
          return p1 if same_pattern?(p1, p2)

          Pattern.new(P_CHOICE, p1, p2, nil, nil, nil, nil, nil, nil, nil, p1.nullable || p2.nullable)
        end

        def same_pattern?(a, b)
          return true if a.equal?(b)
          return false unless a.kind == b.kind

          case a.kind
          when P_EMPTY, P_TEXT, P_NOT_ALLOWED
            true
          when P_CHOICE, P_GROUP, P_INTERLEAVE, P_AFTER
            a.p1.equal?(b.p1) && a.p2.equal?(b.p2)
          when P_ONE_OR_MORE
            a.p1.equal?(b.p1)
          else
            false
          end
        end

        def make_group(p1, p2)
          return NOT_ALLOWED if p1.equal?(NOT_ALLOWED) || p2.equal?(NOT_ALLOWED)
          return p2 if p1.equal?(EMPTY)
          return p1 if p2.equal?(EMPTY)

          Pattern.new(P_GROUP, p1, p2, nil, nil, nil, nil, nil, nil, nil, p1.nullable && p2.nullable)
        end

        def make_interleave(p1, p2)
          return NOT_ALLOWED if p1.equal?(NOT_ALLOWED) || p2.equal?(NOT_ALLOWED)
          return p2 if p1.equal?(EMPTY)
          return p1 if p2.equal?(EMPTY)

          Pattern.new(P_INTERLEAVE, p1, p2, nil, nil, nil, nil, nil, nil, nil, p1.nullable && p2.nullable)
        end

        def make_one_or_more(p1)
          return NOT_ALLOWED if p1.equal?(NOT_ALLOWED)
          return EMPTY if p1.equal?(EMPTY)

          Pattern.new(P_ONE_OR_MORE, p1, nil, nil, nil, nil, nil, nil, nil, nil, p1.nullable)
        end

        def make_after(p1, p2)
          return NOT_ALLOWED if p1.equal?(NOT_ALLOWED) || p2.equal?(NOT_ALLOWED)

          Pattern.new(P_AFTER, p1, p2, nil, nil, nil, nil, nil, nil, nil, false)
        end
      end

      class CompiledRelaxNG
        MAX_CACHE_SIZE = 4096

        attr_reader :start, :errors, :state_id_start, :dfa_start

        def initialize(start, errors, state_id_start, dfa_start = nil)
          @start          = start
          @errors         = errors
          @state_id_start = state_id_start
          @dfa_start      = dfa_start
        end

        def validate_document(doc)
          if @dfa_start
            root = doc.root
            if root && validate_dfa(root, @dfa_start)
              return []
            end
          end
          Validator.new(self, doc).validate
        end

        def validate_file(filename)
          doc = Nokogiri::XML::Document.parse(File.read(filename), filename)
          if !doc.errors.empty? || doc.root.nil?
            msg = doc.errors.first ? doc.errors.first.message : "The document has no document element."
            return [Nokogiri::XML::SyntaxError.new(
              msg,
              domain: XML_FROM_RELAXNGV,
              code: 22,
              level: ERR_LEVEL_ERROR,
              file: filename,
              line: doc.errors.first ? doc.errors.first.line : -1,
              column: 0,
              path: nil,
            )]
          end
          validate_document(doc)
        rescue SystemCallError => e
          [Nokogiri::XML::SyntaxError.new(e.message, domain: XML_FROM_RELAXNGV, level: ERR_LEVEL_ERROR, file: filename, line: 0, column: 0, path: nil)]
        end

        private

        def lookup_dfa_transition(state, ns_obj, local)
          first = state.t_first
          if first
            if local.equal?(first.local) || local == first.local
              if ns_obj
                href = ns_obj.href
                if href && !href.empty?
                  return first if !first.no_ns && (href.equal?(first.ns) || href == first.ns)
                elsif first.no_ns
                  return first
                end
              elsif first.no_ns
                return first
              end
            end
          end
          more = state.t_more
          return nil unless more

          i = 0
          len = more.length
          while i < len
            tr = more[i]
            if local.equal?(tr.local) || local == tr.local
              if ns_obj
                href = ns_obj.href
                if href && !href.empty?
                  return tr if !tr.no_ns && (href.equal?(tr.ns) || href == tr.ns)
                elsif tr.no_ns
                  return tr
                end
              elsif tr.no_ns
                return tr
              end
            end
            i += 1
          end
          nil
        end

        def validate_dfa(root, start_state)
          return false if root._attrs

          r_local = root._name
          r_ns = root._namespace
          if r_local.equal?(start_state.t_local) &&
              (r_ns ? (!start_state.t_no_ns && (r_href = r_ns.href) && (r_href.equal?(start_state.t_ns) || r_href == start_state.t_ns)) : start_state.t_no_ns)
            fk = start_state.t_fast_kind
            following = start_state.t_following
            content = start_state.t_content
          else
            tr = lookup_dfa_transition(start_state, r_ns, r_local)
            return false unless tr

            fk = tr.fast_kind
            following = tr.following_state
            content = tr.content_state
          end

          return false unless following && following.nullable

          if fk == T_TEXT_NO_ATTR
            fc = root._first_child
            return true if fc.nil?

            return fc._node_type == 3 && fc._next_sibling.nil?
          elsif fk == T_EMPTY_NO_ATTR
            return root._first_child.nil?
          elsif fk != T_CONTAINER_NO_ATTR
            return false
          end

          stack = Thread.current[:nokogiri_pure_relaxng_dfa_stack]
          unless stack
            stack = [[], []]
            Thread.current[:nokogiri_pure_relaxng_dfa_stack] = stack
          end
          stack_next = stack[0]
          stack_state = stack[1]
          sp = 0
          max_sp = 0
          cur = content
          c = root._first_child
          last_ws = nil
          valid = true

          while true
            while c
              nt = c._node_type
              if nt == 1 # ELEMENT_NODE
                if c._attrs
                  valid = false
                  break
                end

                local = c._name
                ns_obj = c._namespace
                if local.equal?(cur.t_local) &&
                    (ns_obj ? (!cur.t_no_ns && (href = ns_obj.href) && (href.equal?(cur.t_ns) || href == cur.t_ns)) : cur.t_no_ns)
                  efk = cur.t_fast_kind
                  if efk == T_TEXT_NO_ATTR
                    fc = c._first_child
                    if fc
                      unless fc._node_type == 3 && !fc._next_sibling
                        valid = false
                        break
                      end
                    end
                    cur = cur.t_following
                    c = c._next_sibling
                    next
                  elsif efk == T_CONTAINER_NO_ATTR
                    stack_next[sp] = c._next_sibling
                    stack_state[sp] = cur.t_following
                    sp += 1
                    max_sp = sp if sp > max_sp
                    cur = cur.t_content
                    c = c._first_child
                    next
                  elsif efk == T_EMPTY_NO_ATTR
                    if c._first_child
                      valid = false
                      break
                    end
                    cur = cur.t_following
                    c = c._next_sibling
                    next
                  else
                    valid = false
                    break
                  end
                else
                  etr = lookup_dfa_transition(cur, ns_obj, local)
                  unless etr
                    valid = false
                    break
                  end

                  efk = etr.fast_kind
                  if efk == T_TEXT_NO_ATTR
                    fc = c._first_child
                    if fc
                      unless fc._node_type == 3 && !fc._next_sibling
                        valid = false
                        break
                      end
                    end
                    cur = etr.following_state
                    c = c._next_sibling
                    next
                  elsif efk == T_CONTAINER_NO_ATTR
                    stack_next[sp] = c._next_sibling
                    stack_state[sp] = etr.following_state
                    sp += 1
                    max_sp = sp if sp > max_sp
                    cur = etr.content_state
                    c = c._first_child
                    next
                  elsif efk == T_EMPTY_NO_ATTR
                    if c._first_child
                      valid = false
                      break
                    end
                    cur = etr.following_state
                    c = c._next_sibling
                    next
                  else
                    valid = false
                    break
                  end
                end
              elsif nt == 3 # TEXT_NODE
                txt = c._content
                if txt && !txt.equal?(last_ws)
                  i = 0
                  len = txt.bytesize
                  while i < len
                    b = txt.getbyte(i)
                    unless b == 32 || b == 10 || b == 9 || b == 13
                      valid = false
                      break
                    end
                    i += 1
                  end
                  break unless valid

                  last_ws = txt
                end
                c = c._next_sibling
              elsif nt == 8 || nt == 7 # COMMENT_NODE || PI_NODE
                c = c._next_sibling
              else
                valid = false
                break
              end
            end

            break unless valid

            unless cur.nullable
              valid = false
              break
            end

            break if sp == 0

            sp -= 1
            c = stack_next[sp]
            cur = stack_state[sp]
          end

          # Clear stack slots so DOM nodes are never retained on the Thread.
          k = 0
          while k < max_sp
            stack_next[k] = nil
            stack_state[k] = nil
            k += 1
          end

          valid
        end
      end

      # Bounded compile-time DFA precompiler for immutable, Ractor-shareable fast validation.
      class DfaCompiler
        MAX_STATES = 256
        MAX_TRANSITIONS_PER_STATE = 32
        MAX_DERIV_DEPTH = 64

        def initialize(start_pat, next_id)
          @start_pat      = start_pat
          @next_id        = next_id
          @hc_choice      = {}
          @hc_group       = {}
          @hc_interleave  = {}
          @hc_one_or_more = {}
          @hc_after       = {}
          @states_by_id   = {}
          @all_states     = []
          @queue          = []
          @aborted        = false
        end

        def compile
          start_state = state_for(@start_pat)
          return [nil, @next_id] unless start_state

          qi = 0
          while qi < @queue.length
            entry = @queue[qi]
            compile_state(entry[0], entry[1])
            return [nil, @next_id] if @aborted

            qi += 1
          end

          i = 0
          while i < @all_states.length
            @all_states[i].freeze
            i += 1
          end

          [start_state, @next_id]
        end

        private

        def state_for(pat)
          if pat.id == 0
            pat.id = @next_id
            @next_id += 1
          end
          st = @states_by_id[pat.id]
          return st if st
          return nil if @all_states.length >= MAX_STATES

          st = DfaState.new(pat.nullable)
          @states_by_id[pat.id] = st
          @all_states << st
          @queue << [st, pat]
          st
        end

        def compile_state(st, pat)
          pairs = []
          collect_exact_elements(pat, pairs, {}, {})
          return if pairs.empty?

          first_tr = nil
          more = nil
          i = 0
          while i < pairs.length
            ns = pairs[i][0]
            local = pairs[i][1]
            open_pat = start_tag_open_deriv(pat, ns, local, 0)
            return if @aborted

            close_pat = start_tag_close_deriv(open_pat, 0)
            return if @aborted

            fk = T_GENERAL
            content_state = nil
            following_state = nil

            if close_pat.kind == P_AFTER
              cpat = close_pat.p1
              fpat = close_pat.p2
              following_state = state_for(fpat)
              if following_state
                if cpat.kind == P_TEXT
                  fk = T_TEXT_NO_ATTR
                elsif cpat.kind == P_EMPTY
                  fk = T_EMPTY_NO_ATTR
                else
                  content_state = state_for(cpat)
                  fk = T_CONTAINER_NO_ATTR if content_state
                end
              end
            end

            tr = DfaTransition.new(ns, local, fk, content_state, following_state).freeze
            if first_tr.nil?
              first_tr = tr
            else
              more ||= []
              more << tr
            end
            i += 1
          end

          more&.freeze
          st._set_transitions(first_tr, more)
        end

        def collect_exact_elements(p, out, seen_pat, seen_pair)
          return if p.nil? || seen_pat[p.object_id] || out.length >= MAX_TRANSITIONS_PER_STATE

          seen_pat[p.object_id] = true
          case p.kind
          when P_ELEMENT
            collect_nc_names(p.nc, out, seen_pair)
          when P_CHOICE, P_INTERLEAVE
            collect_exact_elements(p.p1, out, seen_pat, seen_pair)
            collect_exact_elements(p.p2, out, seen_pat, seen_pair)
          when P_GROUP
            collect_exact_elements(p.p1, out, seen_pat, seen_pair)
            collect_exact_elements(p.p2, out, seen_pat, seen_pair) if p.p1.nullable
          when P_ONE_OR_MORE, P_AFTER
            collect_exact_elements(p.p1, out, seen_pat, seen_pair)
          when P_REF
            collect_exact_elements(p.target, out, seen_pat, seen_pair) if p.target
          end
        end

        def collect_nc_names(nc, out, seen_pair)
          return if nc.nil? || out.length >= MAX_TRANSITIONS_PER_STATE

          case nc.kind
          when NC_NAME
            ns = nc.ns.empty? ? "" : -nc.ns
            local = -nc.local
            key = ns.empty? ? local : "#{ns}\0#{local}"
            unless seen_pair[key]
              seen_pair[key] = true
              out << [ns, local]
            end
          when NC_CHOICE
            collect_nc_names(nc.a, out, seen_pair)
            collect_nc_names(nc.b, out, seen_pair)
          end
        end

        def ensure_id(p)
          if p.id == 0
            p.id = @next_id
            @next_id += 1
          end
          p.id
        end

        def hc_choice(p1, p2)
          return p2 if p1.equal?(NOT_ALLOWED)
          return p1 if p2.equal?(NOT_ALLOWED)
          return p1 if p1.equal?(p2)

          if p1.kind == P_CHOICE
            return hc_choice(p1.p1, hc_choice(p1.p2, p2))
          end

          id1 = ensure_id(p1)
          id2 = ensure_id(p2)
          if p2.kind == P_CHOICE
            id2_1 = ensure_id(p2.p1)
            if id1 == id2_1
              return p2
            elsif id1 > id2_1
              return hc_choice(p2.p1, hc_choice(p1, p2.p2))
            end
          elsif id1 == id2
            return p1
          elsif id1 > id2
            tmp = p1; p1 = p2; p2 = tmp
            tmp_id = id1; id1 = id2; id2 = tmp_id
          end

          key = (id1 << 30) | id2
          existing = @hc_choice[key]
          return existing if existing

          pat = Pattern.new(P_CHOICE, p1, p2, nil, nil, nil, nil, nil, nil, nil, p1.nullable || p2.nullable)
          pat.id = @next_id
          @next_id += 1
          @hc_choice[key] = pat
        end

        def hc_group(p1, p2)
          return NOT_ALLOWED if p1.equal?(NOT_ALLOWED) || p2.equal?(NOT_ALLOWED)
          return p2 if p1.equal?(EMPTY)
          return p1 if p2.equal?(EMPTY)

          if p1.kind == P_GROUP
            return hc_group(p1.p1, hc_group(p1.p2, p2))
          end

          key = (ensure_id(p1) << 30) | ensure_id(p2)
          existing = @hc_group[key]
          return existing if existing

          pat = Pattern.new(P_GROUP, p1, p2, nil, nil, nil, nil, nil, nil, nil, p1.nullable && p2.nullable)
          pat.id = @next_id
          @next_id += 1
          @hc_group[key] = pat
        end

        def hc_interleave(p1, p2)
          return NOT_ALLOWED if p1.equal?(NOT_ALLOWED) || p2.equal?(NOT_ALLOWED)
          return p2 if p1.equal?(EMPTY)
          return p1 if p2.equal?(EMPTY)

          if p1.kind == P_INTERLEAVE
            return hc_interleave(p1.p1, hc_interleave(p1.p2, p2))
          end

          id1 = ensure_id(p1)
          id2 = ensure_id(p2)
          if p2.kind == P_INTERLEAVE
            if id1 > ensure_id(p2.p1)
              return hc_interleave(p2.p1, hc_interleave(p1, p2.p2))
            end
          elsif id1 > id2
            tmp = p1; p1 = p2; p2 = tmp
            tmp_id = id1; id1 = id2; id2 = tmp_id
          end

          key = (id1 << 30) | id2
          existing = @hc_interleave[key]
          return existing if existing

          pat = Pattern.new(P_INTERLEAVE, p1, p2, nil, nil, nil, nil, nil, nil, nil, p1.nullable && p2.nullable)
          pat.id = @next_id
          @next_id += 1
          @hc_interleave[key] = pat
        end

        def hc_one_or_more(p1)
          return NOT_ALLOWED if p1.equal?(NOT_ALLOWED)
          return EMPTY if p1.equal?(EMPTY)

          id1 = ensure_id(p1)
          existing = @hc_one_or_more[id1]
          return existing if existing

          pat = Pattern.new(P_ONE_OR_MORE, p1, nil, nil, nil, nil, nil, nil, nil, nil, p1.nullable)
          pat.id = @next_id
          @next_id += 1
          @hc_one_or_more[id1] = pat
        end

        def hc_after(p1, p2)
          return NOT_ALLOWED if p1.equal?(NOT_ALLOWED) || p2.equal?(NOT_ALLOWED)

          key = (ensure_id(p1) << 30) | ensure_id(p2)
          existing = @hc_after[key]
          return existing if existing

          pat = Pattern.new(P_AFTER, p1, p2, nil, nil, nil, nil, nil, nil, nil, false)
          pat.id = @next_id
          @next_id += 1
          @hc_after[key] = pat
        end

        def start_tag_open_deriv(p, ns, local, depth)
          if depth >= MAX_DERIV_DEPTH
            @aborted = true
            return NOT_ALLOWED
          end

          case p.kind
          when P_ELEMENT
            p.nc.matches?(ns, local) ? hc_after(p.p1, EMPTY) : NOT_ALLOWED
          when P_CHOICE
            hc_choice(start_tag_open_deriv(p.p1, ns, local, depth + 1), start_tag_open_deriv(p.p2, ns, local, depth + 1))
          when P_GROUP
            d1 = apply_after_group(start_tag_open_deriv(p.p1, ns, local, depth + 1), p.p2)
            p.p1.nullable ? hc_choice(d1, start_tag_open_deriv(p.p2, ns, local, depth + 1)) : d1
          when P_INTERLEAVE
            d1 = apply_after_interleave_left(start_tag_open_deriv(p.p1, ns, local, depth + 1), p.p2)
            d2 = apply_after_interleave_right(start_tag_open_deriv(p.p2, ns, local, depth + 1), p.p1)
            hc_choice(d1, d2)
          when P_ONE_OR_MORE
            opt_self = hc_choice(p, EMPTY)
            apply_after_group(start_tag_open_deriv(p.p1, ns, local, depth + 1), opt_self)
          when P_AFTER
            apply_after_after(start_tag_open_deriv(p.p1, ns, local, depth + 1), p.p2)
          when P_REF
            start_tag_open_deriv(p.target, ns, local, depth + 1)
          else
            NOT_ALLOWED
          end
        end

        def apply_after_group(p, following)
          case p.kind
          when P_AFTER
            hc_after(p.p1, hc_group(p.p2, following))
          when P_CHOICE
            hc_choice(apply_after_group(p.p1, following), apply_after_group(p.p2, following))
          else
            NOT_ALLOWED
          end
        end

        def apply_after_interleave_left(p, right)
          case p.kind
          when P_AFTER
            hc_after(p.p1, hc_interleave(p.p2, right))
          when P_CHOICE
            hc_choice(apply_after_interleave_left(p.p1, right), apply_after_interleave_left(p.p2, right))
          else
            NOT_ALLOWED
          end
        end

        def apply_after_interleave_right(p, left)
          case p.kind
          when P_AFTER
            hc_after(p.p1, hc_interleave(left, p.p2))
          when P_CHOICE
            hc_choice(apply_after_interleave_right(p.p1, left), apply_after_interleave_right(p.p2, left))
          else
            NOT_ALLOWED
          end
        end

        def apply_after_after(p, outer_following)
          case p.kind
          when P_AFTER
            hc_after(p.p1, hc_after(p.p2, outer_following))
          when P_CHOICE
            hc_choice(apply_after_after(p.p1, outer_following), apply_after_after(p.p2, outer_following))
          else
            NOT_ALLOWED
          end
        end

        def start_tag_close_deriv(p, depth)
          if depth >= MAX_DERIV_DEPTH
            @aborted = true
            return NOT_ALLOWED
          end

          case p.kind
          when P_ATTRIBUTE
            NOT_ALLOWED
          when P_CHOICE
            hc_choice(start_tag_close_deriv(p.p1, depth + 1), start_tag_close_deriv(p.p2, depth + 1))
          when P_GROUP
            hc_group(start_tag_close_deriv(p.p1, depth + 1), start_tag_close_deriv(p.p2, depth + 1))
          when P_INTERLEAVE
            hc_interleave(start_tag_close_deriv(p.p1, depth + 1), start_tag_close_deriv(p.p2, depth + 1))
          when P_ONE_OR_MORE
            hc_one_or_more(start_tag_close_deriv(p.p1, depth + 1))
          when P_AFTER
            hc_after(start_tag_close_deriv(p.p1, depth + 1), p.p2)
          when P_REF
            start_tag_close_deriv(p.target, depth + 1)
          else
            p
          end
        end
      end

      # Lexical grammar scope for <grammar>, <start>, <define>, <ref>, <parentRef>
      class GrammarScope
        attr_reader :parent, :defs, :refs
        attr_accessor :start_entries

        def initialize(parent = nil)
          @parent        = parent
          @start_entries = [] # Array of [pattern, combine_str]
          @defs          = {} # name => Array of [pattern, combine_str]
          @refs          = {} # name => Pattern(P_REF)
        end

        def ref_for(name)
          @refs[name] ||= Pattern.new(P_REF, nil, nil, nil, nil, nil, nil, nil, nil, name, false)
        end
      end

      # --- RELAX NG XML Syntax Compiler ---

      class Compiler
        include Builders

        def self.compile(doc, parse_options)
          new(doc, parse_options).compile
        end

        def initialize(doc, parse_options)
          @doc           = doc
          @parse_options = parse_options.to_i
          @errors        = []
          @all_refs      = []
          @all_patterns  = []
          @include_stack = {}
        end

        def compile
          if @doc.errors && !@doc.errors.empty?
            err = Nokogiri::XML::SyntaxError.aggregate(@doc.errors)
            raise err if err
          end

          root = @doc.root
          if root.nil?
            raise syntax_error("The RELAX NG schema document has no root element.", 0)
          end

          unless rng_elem?(root)
            raise syntax_error("The root element '#{root._name}' is not in the RELAX NG namespace.", root._line)
          end

          start_pat = compile_pattern(root, "", "", nil, @doc.url)
          resolve_refs!
          validate_ref_cycles!(start_pat)
          compute_nullable_fixpoint!
          validate_static_restrictions!(start_pat)
          next_id = 10
          i = 0
          while i < @all_patterns.length
            pat = @all_patterns[i]
            if pat.id == 0
              pat.id = next_id
              next_id += 1
            end
            i += 1
          end
          if start_pat.id == 0
            start_pat.id = next_id
            next_id += 1
          end
          dfa_start, next_id = DfaCompiler.new(start_pat, next_id).compile
          CompiledRelaxNG.new(start_pat, @errors, next_id, dfa_start)
        end

        private

        def syntax_error(msg, line)
          Nokogiri::XML::SyntaxError.new(
            msg,
            domain: XML_FROM_RELAXNGP,
            level: ERR_LEVEL_FATAL,
            file: @doc.url,
            line: line || 0,
            column: 0,
          )
        end

        def rng_elem?(node, local_name = nil)
          return false unless node._node_type == Nokogiri::XML::Node::ELEMENT_NODE

          ns = node._namespace
          return false unless ns && ns.href == RNG_NS

          local_name.nil? || node._name == local_name
        end

        def rng_children(elem)
          out = []
          c = elem._first_child
          while c
            out << c if rng_elem?(c)
            c = c._next_sibling
          end
          out
        end

        def attr_val(elem, name)
          attrs = elem._attrs
          return nil unless attrs

          i = 0
          len = attrs.length
          while i < len
            if attrs[i] == name && attrs[i + 2].nil?
              return attrs[i + 1]
            end
            i += 4
          end
          nil
        end

        def effective_ns(elem, inherited_ns)
          ns_attr = attr_val(elem, "ns")
          ns_attr.nil? ? inherited_ns : ns_attr
        end

        def effective_dtlib(elem, inherited_dtlib)
          dt_attr = attr_val(elem, "datatypeLibrary")
          dt_attr.nil? ? inherited_dtlib : dt_attr
        end

        def collect_ns_map(elem)
          map = {}
          cur = elem
          while cur && cur._node_type == Nokogiri::XML::Node::ELEMENT_NODE
            if (defs = cur._ns_defs)
              i = 0
              len = defs.length
              while i < len
                ns = defs[i]
                p = (ns.prefix.nil? || ns.prefix.empty?) ? nil : ns.prefix
                map[p] = ns.href unless map.key?(p)
                i += 1
              end
            end
            cur = cur._parent
          end
          map
        end

        def track(pat)
          @all_patterns << pat
          pat
        end

        def compile_pattern(elem, ns, dtlib, scope, base_uri)
          ns    = effective_ns(elem, ns)
          dtlib = effective_dtlib(elem, dtlib)

          case elem._name
          when "element"
            compile_element(elem, ns, dtlib, scope, base_uri)
          when "attribute"
            compile_attribute(elem, ns, dtlib, scope, base_uri)
          when "group"
            compile_group_children(rng_children(elem), ns, dtlib, scope, base_uri)
          when "interleave"
            compile_interleave_children(rng_children(elem), ns, dtlib, scope, base_uri)
          when "choice"
            compile_choice_children(rng_children(elem), ns, dtlib, scope, base_uri)
          when "optional"
            inner = compile_group_children(rng_children(elem), ns, dtlib, scope, base_uri)
            track(make_choice(inner, EMPTY))
          when "zeroOrMore"
            inner = compile_group_children(rng_children(elem), ns, dtlib, scope, base_uri)
            track(make_choice(track(make_one_or_more(inner)), EMPTY))
          when "oneOrMore"
            inner = compile_group_children(rng_children(elem), ns, dtlib, scope, base_uri)
            track(make_one_or_more(inner))
          when "mixed"
            inner = compile_group_children(rng_children(elem), ns, dtlib, scope, base_uri)
            track(make_interleave(inner, TEXT))
          when "list"
            inner = compile_group_children(rng_children(elem), ns, dtlib, scope, base_uri)
            track(Pattern.new(P_LIST, inner))
          when "empty"
            EMPTY
          when "text"
            TEXT
          when "notAllowed"
            NOT_ALLOWED
          when "value"
            type_attr = attr_val(elem, "type")
            if type_attr
              v_lib  = dtlib
              v_type = type_attr.strip
            else
              v_lib  = ""
              v_type = "token"
            end
            track(Pattern.new(P_VALUE, nil, nil, nil, v_lib, v_type, elem.content, nil, collect_ns_map(elem)))
          when "data"
            compile_data(elem, ns, dtlib, scope, base_uri)
          when "grammar"
            compile_grammar(elem, ns, dtlib, scope, base_uri)
          when "ref"
            rname = attr_val(elem, "name")&.strip
            raise syntax_error("<ref> outside <grammar> or missing name", elem._line) unless scope && rname

            ref = scope.ref_for(rname)
            @all_refs << [ref, scope, rname, elem._line]
            ref
          when "parentRef"
            rname = attr_val(elem, "name")&.strip
            raise syntax_error("<parentRef> without parent <grammar> or missing name", elem._line) unless scope && scope.parent && rname

            ref = scope.parent.ref_for(rname)
            @all_refs << [ref, scope.parent, rname, elem._line]
            ref
          when "externalRef"
            compile_external_ref(elem, ns, dtlib, scope, base_uri)
          else
            raise syntax_error("Unexpected RELAX NG element '#{elem._name}'", elem._line)
          end
        end

        def resolve_qname_nc(elem, raw_name, default_ns)
          str = raw_name.strip
          if (colon = str.byteindex(":"))
            prefix = str.byteslice(0, colon)
            local  = str.byteslice(colon + 1, str.bytesize - colon - 1)
            uri = prefix == "xml" ? XML_NS : lookup_ns_prefix(elem, prefix)
            raise syntax_error("Undeclared namespace prefix '#{prefix}' in '#{str}'", elem._line) unless uri

            NameClass.new(NC_NAME, uri, local, nil, nil)
          else
            NameClass.new(NC_NAME, default_ns, str, nil, nil)
          end
        end

        def lookup_ns_prefix(elem, prefix)
          cur = elem
          while cur && cur._node_type == Nokogiri::XML::Node::ELEMENT_NODE
            if (defs = cur._ns_defs)
              i = 0
              len = defs.length
              while i < len
                ns = defs[i]
                return ns.href if ns.prefix == prefix

                i += 1
              end
            end
            cur = cur._parent
          end
          nil
        end

        def compile_element(elem, ns, dtlib, scope, base_uri)
          name_attr = attr_val(elem, "name")
          children = rng_children(elem)

          if name_attr
            nc = resolve_qname_nc(elem, name_attr, ns)
            body_children = children
          else
            raise syntax_error("<element> missing name attribute or name class child", elem._line) if children.empty?

            nc = compile_name_class(children[0], ns)
            body_children = children[1..]
          end

          raise syntax_error("<element> must have a content pattern", elem._line) if body_children.empty?

          body = compile_group_children(body_children, ns, dtlib, scope, base_uri)
          track(Pattern.new(P_ELEMENT, body, nil, nc))
        end

        def compile_attribute(elem, ns, dtlib, scope, base_uri)
          # Per RELAX NG 4.8: shorthand <attribute name="..."> uses explicit ns attr if present,
          # otherwise "" (NOT inherited ns). Explicit child name classes inherit ns normally.
          explicit_ns = attr_val(elem, "ns")
          attr_ns = explicit_ns.nil? ? "" : explicit_ns
          name_attr = attr_val(elem, "name")
          children = rng_children(elem)

          if name_attr
            nc = resolve_qname_nc(elem, name_attr, attr_ns)
            body_children = children
          else
            raise syntax_error("<attribute> missing name attribute or name class child", elem._line) if children.empty?

            nc = compile_name_class(children[0], ns)
            body_children = children[1..]
          end

          body = body_children.empty? ? TEXT : compile_group_children(body_children, ns, dtlib, scope, base_uri)
          track(Pattern.new(P_ATTRIBUTE, body, nil, nc))
        end

        def compile_name_class(elem, inherited_ns)
          ns = effective_ns(elem, inherited_ns)
          case elem._name
          when "name"
            resolve_qname_nc(elem, elem.content, ns)
          when "anyName"
            exc = compile_name_class_except(elem, ns)
            NameClass.new(NC_ANY, "", nil, exc, nil)
          when "nsName"
            exc = compile_name_class_except(elem, ns)
            NameClass.new(NC_NS, ns, nil, exc, nil)
          when "choice"
            children = rng_children(elem)
            raise syntax_error("Empty <choice> in name class", elem._line) if children.empty?

            acc = compile_name_class(children[0], ns)
            i = 1
            while i < children.length
              acc = NameClass.new(NC_CHOICE, "", nil, acc, compile_name_class(children[i], ns))
              i += 1
            end
            acc
          else
            raise syntax_error("Invalid name class element '#{elem._name}'", elem._line)
          end
        end

        def compile_name_class_except(elem, ns)
          children = rng_children(elem)
          return nil if children.empty?

          exc_elem = children.find { |c| c._name == "except" }
          return nil unless exc_elem

          exc_ns = effective_ns(exc_elem, ns)
          ec = rng_children(exc_elem)
          return nil if ec.empty?

          acc = compile_name_class(ec[0], exc_ns)
          i = 1
          while i < ec.length
            acc = NameClass.new(NC_CHOICE, "", nil, acc, compile_name_class(ec[i], exc_ns))
            i += 1
          end
          acc
        end

        def compile_data(elem, ns, dtlib, scope, base_uri)
          dtype = attr_val(elem, "type")&.strip
          raise syntax_error("<data> missing type attribute", elem._line) unless dtype

          facets = {}
          patterns = []
          except_pat = nil

          rng_children(elem).each do |ch|
            case ch._name
            when "param"
              pname = attr_val(ch, "name")&.strip
              pval  = ch.content
              next unless pname

              case pname
              when "pattern"
                patterns << XsdDatatypes.compile_xsd_regex(pval)
              when "minLength", "maxLength", "length", "totalDigits", "fractionDigits"
                facets[pname.to_sym] = pval.strip.to_i
              when "minInclusive", "maxInclusive", "minExclusive", "maxExclusive"
                facets[pname.to_sym] = pval.strip
              when "whiteSpace"
                facets[:whiteSpace] = pval.strip
              end
            when "except"
              ec = rng_children(ch)
              except_pat = compile_choice_children(ec, ns, dtlib, scope, base_uri) unless ec.empty?
            end
          end

          facets[:patterns] = patterns unless patterns.empty?
          track(Pattern.new(P_DATA, except_pat, nil, nil, dtlib, dtype, nil, facets, collect_ns_map(elem)))
        end

        def compile_grammar(elem, ns, dtlib, parent_scope, base_uri)
          scope = GrammarScope.new(parent_scope)
          load_grammar_content(elem, ns, dtlib, scope, base_uri, nil, nil)

          if scope.start_entries.empty?
            raise syntax_error("<grammar> has no <start> element", elem._line)
          end

          combine_entries(scope.start_entries, elem._line)
        end

        def load_grammar_content(container, ns, dtlib, scope, base_uri, skip_start, skip_defs)
          rng_children(container).each do |ch|
            ch_ns    = effective_ns(ch, ns)
            ch_dtlib = effective_dtlib(ch, dtlib)
            case ch._name
            when "start"
              next if skip_start

              comb = attr_val(ch, "combine")&.strip
              pat = compile_group_children(rng_children(ch), ch_ns, ch_dtlib, scope, base_uri)
              scope.start_entries << [pat, comb]
            when "define"
              dname = attr_val(ch, "name")&.strip
              raise syntax_error("<define> missing name attribute", ch._line) unless dname
              next if skip_defs && skip_defs[dname]

              comb = attr_val(ch, "combine")&.strip
              pat = compile_group_children(rng_children(ch), ch_ns, ch_dtlib, scope, base_uri)
              (scope.defs[dname] ||= []) << [pat, comb]
            when "div"
              load_grammar_content(ch, ch_ns, ch_dtlib, scope, base_uri, skip_start, skip_defs)
            when "include"
              handle_include(ch, ch_ns, ch_dtlib, scope, base_uri)
            else
              raise syntax_error("Unexpected element '#{ch._name}' in <grammar>", ch._line)
            end
          end
        end

        def handle_include(elem, ns, dtlib, scope, base_uri)
          href = attr_val(elem, "href")&.strip
          raise syntax_error("<include> missing href attribute", elem._line) unless href

          # Collect overrides defined inside <include>
          overridden_start = false
          overridden_defs = {}
          collect_include_overrides(elem, overridden_defs) { overridden_start = true }

          # Compile overrides first into scope
          load_grammar_content(elem, ns, dtlib, scope, base_uri, nil, nil)

          # Resolve & load external grammar (local only)
          path = XsdDatatypes.resolve_local_path(href, base_uri)
          raise syntax_error("Cannot resolve <include href='#{href}'>", elem._line) unless path

          canon = File.realpath(path) rescue File.expand_path(path)
          raise syntax_error("Recursive <include> detected for '#{href}'", elem._line) if @include_stack[canon]

          @include_stack[canon] = true
          begin
            ext_doc = Nokogiri::XML::Document.parse(File.read(path), path)
            raise syntax_error("Included grammar '#{href}' has syntax errors", elem._line) unless ext_doc.errors.empty?
            raise syntax_error("Included document '#{href}' root must be <grammar>", elem._line) unless ext_doc.root && rng_elem?(ext_doc.root, "grammar")

            ext_ns    = effective_ns(ext_doc.root, ns)
            ext_dtlib = effective_dtlib(ext_doc.root, dtlib)
            load_grammar_content(ext_doc.root, ext_ns, ext_dtlib, scope, path, overridden_start, overridden_defs)
          ensure
            @include_stack.delete(canon)
          end
        end

        def collect_include_overrides(container, overridden_defs, &on_start)
          rng_children(container).each do |ch|
            case ch._name
            when "start"
              on_start.call
            when "define"
              dname = attr_val(ch, "name")&.strip
              overridden_defs[dname] = true if dname
            when "div"
              collect_include_overrides(ch, overridden_defs, &on_start)
            end
          end
        end

        def compile_external_ref(elem, ns, dtlib, _scope, base_uri)
          href = attr_val(elem, "href")&.strip
          raise syntax_error("<externalRef> missing href attribute", elem._line) unless href

          path = XsdDatatypes.resolve_local_path(href, base_uri)
          raise syntax_error("Cannot resolve <externalRef href='#{href}'>", elem._line) unless path

          canon = File.realpath(path) rescue File.expand_path(path)
          raise syntax_error("Recursive <externalRef> detected for '#{href}'", elem._line) if @include_stack[canon]

          @include_stack[canon] = true
          begin
            ext_doc = Nokogiri::XML::Document.parse(File.read(path), path)
            raise syntax_error("External RELAX NG '#{href}' has syntax errors", elem._line) unless ext_doc.errors.empty?
            raise syntax_error("External RELAX NG '#{href}' has no root", elem._line) unless ext_doc.root && rng_elem?(ext_doc.root)

            compile_pattern(ext_doc.root, ns, dtlib, nil, path)
          ensure
            @include_stack.delete(canon)
          end
        end

        def combine_entries(entries, line)
          return entries[0][0] if entries.length == 1

          comb = nil
          entries.each do |(_pat, c)|
            if c
              if comb && comb != c
                raise syntax_error("Conflicting combine attributes '#{comb}' and '#{c}'", line)
              end
              comb = c
            end
          end
          raise syntax_error("Multiple definitions without combine attribute", line) unless comb

          acc = entries[0][0]
          i = 1
          while i < entries.length
            acc = if comb == "choice"
              track(make_choice(acc, entries[i][0]))
            elsif comb == "interleave"
              track(make_interleave(acc, entries[i][0]))
            else
              raise syntax_error("Invalid combine attribute '#{comb}'", line)
            end
            i += 1
          end
          acc
        end

        def compile_group_children(children, ns, dtlib, scope, base_uri)
          return EMPTY if children.empty?

          acc = compile_pattern(children[0], ns, dtlib, scope, base_uri)
          i = 1
          while i < children.length
            acc = track(make_group(acc, compile_pattern(children[i], ns, dtlib, scope, base_uri)))
            i += 1
          end
          acc
        end

        def compile_interleave_children(children, ns, dtlib, scope, base_uri)
          return EMPTY if children.empty?

          acc = compile_pattern(children[0], ns, dtlib, scope, base_uri)
          i = 1
          while i < children.length
            acc = track(make_interleave(acc, compile_pattern(children[i], ns, dtlib, scope, base_uri)))
            i += 1
          end
          acc
        end

        def compile_choice_children(children, ns, dtlib, scope, base_uri)
          return NOT_ALLOWED if children.empty?

          acc = compile_pattern(children[0], ns, dtlib, scope, base_uri)
          i = 1
          while i < children.length
            acc = track(make_choice(acc, compile_pattern(children[i], ns, dtlib, scope, base_uri)))
            i += 1
          end
          acc
        end

        def resolve_refs!
          resolved_scopes = {}
          @all_refs.each do |ref, scope, name, line|
            next if ref.target

            entries = scope.defs[name]
            if entries.nil? || entries.empty?
              raise syntax_error("Reference to undefined pattern '#{name}'", line)
            end

            key = [scope.object_id, name]
            target = resolved_scopes[key] ||= combine_entries(entries, line)
            ref.target = target
            @all_patterns << ref
          end
        end

        def compute_nullable_fixpoint!
          changed = true
          while changed
            changed = false
            i = 0
            len = @all_patterns.length
            while i < len
              p = @all_patterns[i]
              old_n = p.nullable
              new_n = case p.kind
              when P_EMPTY, P_TEXT then true
              when P_CHOICE then p.p1.nullable || p.p2.nullable
              when P_GROUP, P_INTERLEAVE then p.p1.nullable && p.p2.nullable
              when P_ONE_OR_MORE then p.p1.nullable
              when P_REF then p.target ? p.target.nullable : false
              else false
              end
              if new_n != old_n
                p.nullable = new_n
                changed = true
              end
              i += 1
            end
          end
        end

        def validate_ref_cycles!(start_pat)
          active_refs = {}.compare_by_identity
          completed_refs = {}.compare_by_identity
          stack = [[start_pat, 0, false]]
          until stack.empty?
            pat, depth, leaving_ref = stack.pop
            if leaving_ref
              active_refs.delete(pat)
              completed_refs[pat] = true
              next
            end

            if pat.kind == P_REF
              if active_refs.key?(pat)
                if active_refs[pat] == depth
                  raise syntax_error("Detected a cycle in #{pat.name} references", @doc.root._line)
                end
                next
              end
              next if completed_refs.key?(pat)

              active_refs[pat] = depth
              stack << [pat, depth, true]
              stack << [pat.target, depth, false] if pat.target
            elsif pat.kind == P_ELEMENT
              stack << [pat.p1, depth + 1, false] if pat.p1
            else
              stack << [pat.p1, depth, false] if pat.p1
              stack << [pat.p2, depth, false] if pat.p2
            end
          end
        end

        def validate_static_restrictions!(start_pat)
          seen = {}.compare_by_identity
          stack = [start_pat]
          while (pat = stack.pop)
            next if seen.key?(pat)

            seen[pat] = true
            if pat.kind == P_ELEMENT &&
                content_type(pat.p1, {}.compare_by_identity) == :error
              raise syntax_error("Element content type error", @doc.root._line)
            elsif pat.kind == P_GROUP || pat.kind == P_INTERLEAVE
              left = top_level_attribute_name_classes(pat.p1)
              right = top_level_attribute_name_classes(pat.p2)
              left.each do |left_nc|
                right.each do |right_nc|
                  if name_classes_overlap?(left_nc, right_nc)
                    raise syntax_error("Attributes conflict in group", @doc.root._line)
                  end
                end
              end
            end

            stack << pat.p1 if pat.p1
            stack << pat.p2 if pat.p2
            stack << pat.target if pat.kind == P_REF && pat.target
          end
        end

        def top_level_attribute_name_classes(root)
          out = []
          seen = {}.compare_by_identity
          stack = [root]
          while (pat = stack.pop)
            next if seen.key?(pat)

            seen[pat] = true
            case pat.kind
            when P_ATTRIBUTE
              out << pat.nc
            when P_CHOICE, P_GROUP, P_INTERLEAVE
              stack << pat.p1 if pat.p1
              stack << pat.p2 if pat.p2
            when P_ONE_OR_MORE
              stack << pat.p1 if pat.p1
            when P_REF
              stack << pat.target if pat.target
            end
          end
          out
        end

        def name_classes_overlap?(left, right)
          namespaces = []
          locals = []
          stack = [left, right]
          until stack.empty?
            nc = stack.pop
            case nc.kind
            when NC_NAME
              namespaces << nc.ns
              locals << nc.local
            when NC_NS
              namespaces << nc.ns
              stack << nc.a if nc.a
            when NC_ANY
              stack << nc.a if nc.a
            when NC_CHOICE
              stack << nc.a
              stack << nc.b
            end
          end
          namespaces << nil
          locals << nil
          namespaces.each do |ns|
            locals.each do |local|
              return true if left.matches?(ns, local) && right.matches?(ns, local)
            end
          end
          false
        end

        def content_type(pat, active_refs)
          case pat.kind
          when P_NOT_ALLOWED, P_EMPTY, P_ATTRIBUTE
            :empty
          when P_TEXT, P_ELEMENT
            :complex
          when P_DATA, P_VALUE
            :simple
          when P_REF
            return :complex if active_refs.key?(pat)

            active_refs[pat] = true
            result = content_type(pat.target, active_refs)
            active_refs.delete(pat)
            result
          when P_CHOICE
            max_content_type(content_type(pat.p1, active_refs), content_type(pat.p2, active_refs))
          when P_GROUP, P_INTERLEAVE
            left = content_type(pat.p1, active_refs)
            right = content_type(pat.p2, active_refs)
            group_content_type(left, right)
          when P_ONE_OR_MORE
            child = content_type(pat.p1, active_refs)
            group_content_type(child, child)
          when P_LIST
            :simple
          else
            :empty
          end
        end

        def group_content_type(left, right)
          return :error if left == :error || right == :error
          return right if left == :empty
          return left if right == :empty
          return :complex if left == :complex && right == :complex

          :error
        end

        def max_content_type(left, right)
          return :error if left == :error || right == :error
          return :simple if left == :simple || right == :simple
          return :complex if left == :complex || right == :complex

          :empty
        end
      end

      # --- Brzozowski Derivative Validator ---

      class Validator
        include Builders

        def initialize(schema, doc)
          @schema = schema
          @doc    = doc
          @file   = doc.url
          @errors = []

          cache = Thread.current[:nokogiri_pure_relaxng_cache]
          unless cache && cache[0].equal?(schema)
            cache = [schema, schema.state_id_start, {}, {}, {}]
            Thread.current[:nokogiri_pure_relaxng_cache] = cache
          end
          @cache       = cache
          @open_cache  = cache[2]
          @close_cache = cache[3]
          @end_cache   = cache[4]
        end

        def validate
          root = @doc.root
          if root.nil?
            add_error("The document has no document element.", -1)
            return @errors
          end

          res = validate_element(@schema.start, root)
          if res.equal?(NOT_ALLOWED)
            if @errors.empty?
              add_error("Document failed to validate against RELAX NG schema.", root._line)
            end
          elsif !res.nullable
            if @errors.empty?
              add_error("Document failed to validate against RELAX NG schema.", root._line)
            end
          end
          @errors
        end

        private

        def add_error(msg, line)
          @errors << Nokogiri::XML::SyntaxError.new(
            msg,
            domain: XML_FROM_RELAXNGV,
            code: 22,
            level: ERR_LEVEL_ERROR,
            file: @file,
            line: line || 0,
            column: 0,
            path: nil,
          )
        end

        def validate_element(p, elem)
          ns_obj = elem._namespace
          ns = ns_obj ? (ns_obj.href || "") : ""
          local = elem._name

          # 1. Start tag open derivative (direct per-state transition, then general fallback)
          d = nil
          transitions = p.open_exact
          if transitions
            i = 0
            len = transitions.length
            while i < len
              transition = transitions[i]
              if (ns.equal?(transition[0]) || ns == transition[0]) &&
                  (local.equal?(transition[1]) || local == transition[1])
                d = transition[2]
                break
              end
              i += 1
            end
          end
          d = memo_start_tag_open_deriv(p, ns, local) unless d
          if d.equal?(NOT_ALLOWED)
            expected = expected_elements(p)
            if expected.empty?
              add_error("Did not expect element #{local} there", elem._line)
            else
              add_error("Expecting element #{expected.join(" or ")}, got #{local}", elem._line)
            end
            return NOT_ALLOWED
          end

          # 2. Attribute derivatives (all attributes on this element)
          attrs = elem._attrs
          if attrs && !attrs.empty?
            i = 0
            len = attrs.length
            while i < len
              aname   = attrs[i]
              aval    = attrs[i + 1]
              ans_obj = attrs[i + 2]
              ans     = ans_obj ? (ans_obj.href || "") : ""

              ad = att_deriv(d, ans, aname, aval, elem)
              if ad.equal?(NOT_ALLOWED)
                add_error("Invalid attribute #{aname} for element #{local}", elem._line)
                return NOT_ALLOWED
              end
              d = ad
              i += 4
            end
          end

          # 3. Start tag close derivative
          closed = d.close_next
          d = closed || memo_start_tag_close_deriv(d)
          if d.equal?(NOT_ALLOWED)
            add_error("Element #{local} failed to validate attributes", elem._line)
            return NOT_ALLOWED
          end

          # 4. Children derivative; a single text node after P_TEXT leaves this state unchanged.
          first = elem._first_child
          if first.nil? || first._node_type != Nokogiri::XML::Node::TEXT_NODE ||
              !first._next_sibling.nil? || d.kind != P_AFTER || d.p1.kind != P_TEXT
            d = children_deriv(d, elem)
            return NOT_ALLOWED if d.equal?(NOT_ALLOWED)
          end

          # 5. End tag derivative
          res = d.end_next || memo_end_tag_deriv(d)
          if res.equal?(NOT_ALLOWED)
            expected = expected_in_after(d)
            if expected.empty?
              add_error("Element #{local} failed to validate content", elem._line)
            else
              add_error("Expecting an element #{expected.join(" or ")}, got nothing", elem._line)
            end
            return NOT_ALLOWED
          end

          res
        end

        def memo_start_tag_open_deriv(p, ns, local)
          transitions = p.open_exact
          if transitions
            i = 0
            len = transitions.length
            while i < len
              transition = transitions[i]
              if (ns.equal?(transition[0]) || ns == transition[0]) &&
                  (local.equal?(transition[1]) || local == transition[1])
                return transition[2]
              end
              i += 1
            end
          end

          pid = p.id
          if pid == 0
            pid = @cache[1]
            @cache[1] = pid + 1
            p.id = pid
          end
          tag_key = ns.empty? ? local : "#{ns}\0#{local}"
          by_tag = @open_cache[pid]
          if by_tag
            cached = by_tag[tag_key]
            return cached if cached
          end

          res = start_tag_open_deriv(p, ns, local)
          if pid >= @schema.state_id_start && !p.frozen? && (!transitions || transitions.length < 8)
            transitions ||= []
            p.open_exact = transitions + [[ns, local, res]]
          elsif @open_cache.size < CompiledRelaxNG::MAX_CACHE_SIZE
            rid = res.id
            if rid == 0
              rid = @cache[1]
              @cache[1] = rid + 1
              res.id = rid
            end
            by_tag ||= (@open_cache[pid] = {})
            by_tag[tag_key] = res if by_tag.size < 256
          end
          res
        end

        def memo_start_tag_close_deriv(p)
          cached = p.close_next
          return cached if cached

          pid = p.id
          if pid == 0
            pid = @cache[1]
            @cache[1] = pid + 1
            p.id = pid
          end
          cached = @close_cache[pid]
          return cached if cached

          res = start_tag_close_deriv(p)
          if pid >= @schema.state_id_start && !p.frozen?
            p.close_next = res
          elsif @close_cache.size < CompiledRelaxNG::MAX_CACHE_SIZE
            rid = res.id
            if rid == 0
              rid = @cache[1]
              @cache[1] = rid + 1
              res.id = rid
            end
            @close_cache[pid] = res
          end
          res
        end

        def memo_end_tag_deriv(p)
          cached = p.end_next
          return cached if cached

          pid = p.id
          if pid == 0
            pid = @cache[1]
            @cache[1] = pid + 1
            p.id = pid
          end
          cached = @end_cache[pid]
          return cached if cached

          res = end_tag_deriv(p)
          if pid >= @schema.state_id_start && !p.frozen?
            p.end_next = res
          elsif @end_cache.size < CompiledRelaxNG::MAX_CACHE_SIZE
            rid = res.id
            if rid == 0
              rid = @cache[1]
              @cache[1] = rid + 1
              res.id = rid
            end
            @end_cache[pid] = res
          end
          res
        end

        def children_deriv(p, elem)
          first = elem._first_child
          # Fast path 1: empty element (<foo/> or <foo></foo>)
          if first.nil?
            td = text_deriv(p, "", elem)
            return make_choice(p, td)
          end

          # Fast path 2: single text node child (<name>John Smith</name>)
          if first._node_type == Nokogiri::XML::Node::TEXT_NODE && first._next_sibling.nil?
            s = first._content || ""
            return p if p.kind == P_AFTER && p.p1.kind == P_TEXT

            td = text_deriv(p, s, elem)
            if blank_ws?(s)
              return make_choice(p, td)
            elsif td.equal?(NOT_ALLOWED)
              add_error("Element #{elem._name} failed to validate text content '#{s}'", elem._line)
              return NOT_ALLOWED
            else
              return td
            end
          end

          # Fast path 3: validate element children in one pass while skipping whitespace.
          c = first
          cur = p
          has_elem = false
          while c
            nt = c._node_type
            if nt == Nokogiri::XML::Node::ELEMENT_NODE
              has_elem = true
              cur = validate_element(cur, c)
              return NOT_ALLOWED if cur.equal?(NOT_ALLOWED)
            elsif nt == Nokogiri::XML::Node::TEXT_NODE || nt == Nokogiri::XML::Node::CDATA_SECTION_NODE
              txt = c._content
              return children_deriv_general(p, elem) if txt && !blank_ws?(txt)
            end
            c = c._next_sibling
          end
          return cur if has_elem

          children_deriv_general(p, elem)
        end

        def children_deriv_general(p, elem)
          first = elem._first_child
          # General path: mixed content, adjacent text/CDATA runs, or whitespace-only element
          items = []
          has_element = false
          text_buf = nil

          c = first
          while c
            nt = c._node_type
            if nt == Nokogiri::XML::Node::ELEMENT_NODE
              if text_buf
                items << text_buf
                text_buf = nil
              end
              items << c
              has_element = true
            elsif nt == Nokogiri::XML::Node::TEXT_NODE || nt == Nokogiri::XML::Node::CDATA_SECTION_NODE
              txt = c._content
              if txt && !txt.empty?
                if text_buf
                  text_buf = "#{text_buf}#{txt}"
                else
                  text_buf = txt
                end
              end
            end
            c = c._next_sibling
          end
          items << text_buf if text_buf

          # Case 1: Empty element (only comments/PIs)
          if items.empty?
            td = text_deriv(p, "", elem)
            return make_choice(p, td)
          end

          # Case 2: Single text run (no element children)
          if !has_element && items.length == 1
            s = items[0]
            td = text_deriv(p, s, elem)
            if blank_ws?(s)
              return make_choice(p, td)
            elsif td.equal?(NOT_ALLOWED)
              add_error("Element #{elem._name} failed to validate text content '#{s}'", elem._line)
              return NOT_ALLOWED
            else
              return td
            end
          end

          # Case 3: Element children mixed with non-whitespace text
          cur = p
          i = 0
          len = items.length
          while i < len
            item = items[i]
            if item.is_a?(String)
              unless blank_ws?(item)
                nxt = text_deriv(cur, item, elem)
                if nxt.equal?(NOT_ALLOWED)
                  add_error("Did not expect text in element #{elem._name} content", elem._line)
                  return NOT_ALLOWED
                end
                cur = nxt
              end
            else
              cur = validate_element(cur, item)
              return NOT_ALLOWED if cur.equal?(NOT_ALLOWED)
            end
            i += 1
          end
          cur
        end

        def start_tag_open_deriv(p, ns, local, memo = nil)
          root = memo.nil?
          memo ||= {}.compare_by_identity
          result = case p.kind
          when P_ELEMENT
            p.nc.matches?(ns, local) ? make_after(p.p1, EMPTY) : NOT_ALLOWED
          when P_CHOICE
            make_choice(start_tag_open_deriv(p.p1, ns, local, memo), start_tag_open_deriv(p.p2, ns, local, memo))
          when P_GROUP
            d1 = apply_after_group(start_tag_open_deriv(p.p1, ns, local, memo), p.p2)
            p.p1.nullable ? make_choice(d1, start_tag_open_deriv(p.p2, ns, local, memo)) : d1
          when P_INTERLEAVE
            d1 = apply_after_interleave_left(start_tag_open_deriv(p.p1, ns, local, memo), p.p2)
            d2 = apply_after_interleave_right(start_tag_open_deriv(p.p2, ns, local, memo), p.p1)
            make_choice(d1, d2)
          when P_ONE_OR_MORE
            opt_self = make_choice(p, EMPTY)
            apply_after_group(start_tag_open_deriv(p.p1, ns, local, memo), opt_self)
          when P_AFTER
            apply_after_after(start_tag_open_deriv(p.p1, ns, local, memo), p.p2)
          when P_REF
            derivative_ref(p, memo) { start_tag_open_deriv(p.target, ns, local, memo) }
          else
            NOT_ALLOWED
          end
          refresh_derivative_nullability(result) if root && memo[:cycle]
          result
        end

        def apply_after_group(p, following, memo = nil)
          root = memo.nil?
          memo ||= {}.compare_by_identity
          result = case p.kind
          when P_AFTER
            make_after(p.p1, make_group(p.p2, following))
          when P_CHOICE
            make_choice(apply_after_group(p.p1, following, memo), apply_after_group(p.p2, following, memo))
          when P_REF
            derivative_ref(p, memo) { apply_after_group(p.target, following, memo) }
          else
            NOT_ALLOWED
          end
          refresh_derivative_nullability(result) if root && memo[:cycle]
          result
        end

        def apply_after_interleave_left(p, right, memo = nil)
          root = memo.nil?
          memo ||= {}.compare_by_identity
          result = case p.kind
          when P_AFTER
            make_after(p.p1, make_interleave(p.p2, right))
          when P_CHOICE
            make_choice(apply_after_interleave_left(p.p1, right, memo), apply_after_interleave_left(p.p2, right, memo))
          when P_REF
            derivative_ref(p, memo) { apply_after_interleave_left(p.target, right, memo) }
          else
            NOT_ALLOWED
          end
          refresh_derivative_nullability(result) if root && memo[:cycle]
          result
        end

        def apply_after_interleave_right(p, left, memo = nil)
          root = memo.nil?
          memo ||= {}.compare_by_identity
          result = case p.kind
          when P_AFTER
            make_after(p.p1, make_interleave(left, p.p2))
          when P_CHOICE
            make_choice(apply_after_interleave_right(p.p1, left, memo), apply_after_interleave_right(p.p2, left, memo))
          when P_REF
            derivative_ref(p, memo) { apply_after_interleave_right(p.target, left, memo) }
          else
            NOT_ALLOWED
          end
          refresh_derivative_nullability(result) if root && memo[:cycle]
          result
        end

        def apply_after_after(p, outer_following, memo = nil)
          root = memo.nil?
          memo ||= {}.compare_by_identity
          result = case p.kind
          when P_AFTER
            make_after(p.p1, make_after(p.p2, outer_following))
          when P_CHOICE
            make_choice(apply_after_after(p.p1, outer_following, memo), apply_after_after(p.p2, outer_following, memo))
          when P_REF
            derivative_ref(p, memo) { apply_after_after(p.target, outer_following, memo) }
          else
            NOT_ALLOWED
          end
          refresh_derivative_nullability(result) if root && memo[:cycle]
          result
        end

        def att_deriv(p, ns, local, value, elem, memo = nil)
          root = memo.nil?
          memo ||= {}.compare_by_identity
          result = case p.kind
          when P_ATTRIBUTE
            if p.nc.matches?(ns, local) && value_match?(p.p1, value, elem)
              EMPTY
            else
              NOT_ALLOWED
            end
          when P_CHOICE
            make_choice(att_deriv(p.p1, ns, local, value, elem, memo), att_deriv(p.p2, ns, local, value, elem, memo))
          when P_GROUP
            make_choice(
              make_group(att_deriv(p.p1, ns, local, value, elem, memo), p.p2),
              make_group(p.p1, att_deriv(p.p2, ns, local, value, elem, memo)),
            )
          when P_INTERLEAVE
            make_choice(
              make_interleave(att_deriv(p.p1, ns, local, value, elem, memo), p.p2),
              make_interleave(p.p1, att_deriv(p.p2, ns, local, value, elem, memo)),
            )
          when P_ONE_OR_MORE
            make_group(att_deriv(p.p1, ns, local, value, elem, memo), make_choice(p, EMPTY))
          when P_AFTER
            make_after(att_deriv(p.p1, ns, local, value, elem, memo), p.p2)
          when P_REF
            derivative_ref(p, memo) { att_deriv(p.target, ns, local, value, elem, memo) }
          else
            NOT_ALLOWED
          end
          refresh_derivative_nullability(result) if root && memo[:cycle]
          result
        end

        def start_tag_close_deriv(p, memo = nil)
          root = memo.nil?
          memo ||= {}.compare_by_identity
          result = case p.kind
          when P_ATTRIBUTE
            NOT_ALLOWED
          when P_CHOICE
            make_choice(start_tag_close_deriv(p.p1, memo), start_tag_close_deriv(p.p2, memo))
          when P_GROUP
            make_group(start_tag_close_deriv(p.p1, memo), start_tag_close_deriv(p.p2, memo))
          when P_INTERLEAVE
            make_interleave(start_tag_close_deriv(p.p1, memo), start_tag_close_deriv(p.p2, memo))
          when P_ONE_OR_MORE
            make_one_or_more(start_tag_close_deriv(p.p1, memo))
          when P_AFTER
            make_after(start_tag_close_deriv(p.p1, memo), p.p2)
          when P_REF
            derivative_ref(p, memo) { start_tag_close_deriv(p.target, memo) }
          else
            p
          end
          refresh_derivative_nullability(result) if root && memo[:cycle]
          result
        end

        def text_deriv(p, str, elem, memo = nil)
          root = memo.nil?
          memo ||= {}.compare_by_identity
          result = case p.kind
          when P_TEXT
            p
          when P_DATA
            if datatype_allows?(p, str, elem)
              (p.p1 && value_match?(p.p1, str, elem)) ? NOT_ALLOWED : EMPTY
            else
              NOT_ALLOWED
            end
          when P_VALUE
            datatype_equals?(p, str, elem) ? EMPTY : NOT_ALLOWED
          when P_LIST
            tokens = str.strip.empty? ? [] : str.strip.split(/[ \t\r\n]+/)
            list_deriv(p.p1, tokens, elem).nullable ? EMPTY : NOT_ALLOWED
          when P_CHOICE
            make_choice(text_deriv(p.p1, str, elem, memo), text_deriv(p.p2, str, elem, memo))
          when P_GROUP
            d1 = make_group(text_deriv(p.p1, str, elem, memo), p.p2)
            p.p1.nullable ? make_choice(d1, text_deriv(p.p2, str, elem, memo)) : d1
          when P_INTERLEAVE
            make_choice(
              make_interleave(text_deriv(p.p1, str, elem, memo), p.p2),
              make_interleave(p.p1, text_deriv(p.p2, str, elem, memo)),
            )
          when P_ONE_OR_MORE
            make_group(text_deriv(p.p1, str, elem, memo), make_choice(p, EMPTY))
          when P_AFTER
            make_after(text_deriv(p.p1, str, elem, memo), p.p2)
          when P_REF
            derivative_ref(p, memo) { text_deriv(p.target, str, elem, memo) }
          else
            NOT_ALLOWED
          end
          refresh_derivative_nullability(result) if root && memo[:cycle]
          result
        end

        def list_deriv(p, tokens, elem)
          cur = p
          i = 0
          len = tokens.length
          while i < len
            cur = text_deriv(cur, tokens[i], elem)
            return NOT_ALLOWED if cur.equal?(NOT_ALLOWED)

            i += 1
          end
          cur
        end

        def value_match?(p, str, elem)
          return true if p.nullable && blank_ws?(str)

          text_deriv(p, str, elem).nullable
        end

        def end_tag_deriv(p, memo = nil)
          root = memo.nil?
          memo ||= {}.compare_by_identity
          result = case p.kind
          when P_AFTER
            p.p1.nullable ? p.p2 : NOT_ALLOWED
          when P_CHOICE
            make_choice(end_tag_deriv(p.p1, memo), end_tag_deriv(p.p2, memo))
          when P_REF
            derivative_ref(p, memo) { end_tag_deriv(p.target, memo) }
          else
            NOT_ALLOWED
          end
          refresh_derivative_nullability(result) if root && memo[:cycle]
          result
        end

        def derivative_ref(p, memo)
          entry = memo[p]
          if entry
            if entry[0]
              entry[3] = true
              memo[:cycle] = true
              return entry[1]
            end
            return entry[2]
          end

          proxy = Pattern.new(P_REF, nil, nil, nil, nil, nil, nil, nil, nil, p.name, false)
          entry = [true, proxy, nil, false]
          memo[p] = entry
          result = yield
          proxy.target = result
          entry[0] = false
          entry[2] = result
          entry[3] ? proxy : result
        end

        def refresh_derivative_nullability(root)
          seen = {}.compare_by_identity
          nodes = []
          stack = [root]
          until stack.empty?
            pat = stack.pop
            next if pat.nil? || seen.key?(pat)

            seen[pat] = true
            nodes << pat if pat.id == 0 && !pat.frozen?
            stack << pat.p1
            stack << pat.p2
            stack << pat.target
          end

          nodes.each { |pat| pat.nullable = false }
          changed = true
          while changed
            changed = false
            nodes.each do |pat|
              nullable = case pat.kind
              when P_EMPTY, P_TEXT then true
              when P_CHOICE then pat.p1.nullable || pat.p2.nullable
              when P_GROUP, P_INTERLEAVE then pat.p1.nullable && pat.p2.nullable
              when P_ONE_OR_MORE then pat.p1.nullable
              when P_REF then pat.target ? pat.target.nullable : false
              else false
              end
              if nullable != pat.nullable
                pat.nullable = nullable
                changed = true
              end
            end
          end
        end

        # --- RELAX NG Datatype Library Support (built-in + XSD datatypes) ---

        def datatype_allows?(pat, str, elem)
          lib = pat.data_lib
          dtype = pat.data_type
          if lib.nil? || lib.empty?
            dtype == "string" || dtype == "token"
          elsif lib == XSD_DATATYPES_NS || lib == XsdDatatypes::XSD_NS
            return false unless XsdDatatypes.builtin?(dtype)

            ns_res = (dtype == "QName" || dtype == "NOTATION") ? ->(pr) { resolve_elem_ns(elem, pr) } : nil
            ws = pat.data_facets ? pat.data_facets[:whiteSpace] : nil
            pv = XsdDatatypes.parse_builtin(dtype, str, ws, ns_res)
            return false unless pv.valid

            XsdDatatypes.check_facets(pv, pat.data_facets, dtype).nil?
          else
            false
          end
        end

        def datatype_equals?(pat, str, elem)
          lib = pat.data_lib
          dtype = pat.data_type
          expected = pat.data_val

          if lib.nil? || lib.empty?
            if dtype == "string"
              str == expected
            else
              # "token": collapse whitespace on both sides
              XsdDatatypes.normalize_whitespace(str, "collapse") ==
                XsdDatatypes.normalize_whitespace(expected, "collapse")
            end
          elsif lib == XSD_DATATYPES_NS || lib == XsdDatatypes::XSD_NS
            return false unless XsdDatatypes.builtin?(dtype)

            ns_res_doc = (dtype == "QName" || dtype == "NOTATION") ? ->(pr) { resolve_elem_ns(elem, pr) } : nil
            ns_res_sch = (dtype == "QName" || dtype == "NOTATION") ? ->(pr) { pr == "xml" ? XML_NS : pat.ns_map[pr] } : nil
            p1 = XsdDatatypes.parse_builtin(dtype, str, nil, ns_res_doc)
            p2 = XsdDatatypes.parse_builtin(dtype, expected, nil, ns_res_sch)
            return false unless p1.valid && p2.valid

            XsdDatatypes.values_equal?(p1.value, p2.value)
          else
            false
          end
        end

        def resolve_elem_ns(elem, prefix)
          return XML_NS if prefix == "xml"

          cur = elem
          while cur && cur._node_type == Nokogiri::XML::Node::ELEMENT_NODE
            if (defs = cur._ns_defs)
              i = 0
              len = defs.length
              while i < len
                ns = defs[i]
                if prefix.nil?
                  return ns.href.empty? ? nil : ns.href if ns.prefix.nil? || ns.prefix.empty?
                elsif ns.prefix == prefix
                  return ns.href.empty? ? nil : ns.href
                end
                i += 1
              end
            end
            cur = cur._parent
          end
          nil
        end

        def blank_ws?(str)
          i = 0
          len = str.bytesize
          while i < len
            b = str.getbyte(i)
            return false unless b == 32 || b == 9 || b == 10 || b == 13

            i += 1
          end
          true
        end

        # Diagnostic helper: collect expected element names from a pattern
        def expected_elements(p, acc = [], seen = {})
          return acc if p.nil? || seen[p.object_id]

          seen[p.object_id] = true
          case p.kind
          when P_ELEMENT
            desc = p.nc.describe
            acc << desc unless acc.include?(desc)
          when P_CHOICE, P_INTERLEAVE
            expected_elements(p.p1, acc, seen)
            expected_elements(p.p2, acc, seen)
          when P_GROUP
            expected_elements(p.p1, acc, seen)
            expected_elements(p.p2, acc, seen) if p.p1.nullable
          when P_ONE_OR_MORE, P_AFTER
            expected_elements(p.p1, acc, seen)
          when P_REF
            expected_elements(p.target, acc, seen) if p.target
          end
          acc
        end

        def expected_in_after(p, acc = [], seen = {})
          return acc if p.nil? || seen[p.object_id]

          seen[p.object_id] = true
          case p.kind
          when P_AFTER
            expected_elements(p.p1, acc, {})
          when P_CHOICE
            expected_in_after(p.p1, acc, seen)
            expected_in_after(p.p2, acc, seen)
          end
          acc
        end
      end

      def self.compile(doc, parse_options)
        Compiler.compile(doc, parse_options)
      end
    end
  end
end
