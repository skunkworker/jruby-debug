# frozen_string_literal: true

module DEBUGGER__
  FrameInfo = Struct.new(:location, :self, :binding, :iseq, :class, :frame_depth,
                          :has_return_value,     :return_value,
                          :has_raised_exception, :raised_exception,
                          :show_line,
                          :_local_variables, :_callee, # for recorder
                          :dupped_binding,
                        )

  # extend FrameInfo with a native backend.
  #
  # On CRuby this is the `debug.so` C extension. On JRuby (which cannot load
  # MRI C extensions) we load a JRuby-specific backend that provides the same
  # surface (DEBUGGER__.capture_frames / .frame_depth / SO_VERSION) using a
  # Java extension when available, falling back to pure Ruby otherwise.
  if RUBY_ENGINE == 'jruby'
    require_relative 'jruby/native'
  else
    begin
      require_relative 'debug.so'
    rescue LoadError
      require 'debug/debug.so'
    end
  end

  class FrameInfo
    HOME = ENV['HOME'] ? (ENV['HOME'] + '/') : nil

    def path
      location.path
    end

    def realpath
      location.absolute_path
    end

    def self.pretty_path path
      return '#<none>' unless path
      use_short_path = CONFIG[:use_short_path]

      case
      when use_short_path && path.start_with?(dir = RbConfig::CONFIG["rubylibdir"] + '/')
        path.sub(dir, '$(rubylibdir)/')
      when use_short_path && Gem.path.any? do |gp|
          path.start_with?(dir = gp + '/gems/')
        end
        path.sub(dir, '$(Gem)/')
      when HOME && path.start_with?(HOME)
        path.sub(HOME, '~/')
      else
        path
      end
    end

    def pretty_path
      FrameInfo.pretty_path path
    end

    def name
      # p frame_type: frame_type, self: self

      # Without an iseq (e.g. JRuby) we have no binding/self to derive a precise
      # identifier, so use the backtrace location's label directly.
      return location.label.to_s if iseq.nil? && location

      case frame_type
      when :block
        level, block_loc = block_identifier
        "block in #{block_loc}#{level}"
      when :method
        method_identifier
      when :c
        c_identifier
      when :other
        other_identifier
      end
    end

    def file_lines
      if iseq
        SESSION.source(self.iseq)
      else
        # JRuby / iseq-less frames: read source by path.
        SESSION.source_by_path(realpath || path)
      end
    end

    def frame_type
      if iseq.nil? && location
        # No iseq (e.g. JRuby): classify from the backtrace location label
        # instead of collapsing every frame to :c.
        label = location.label.to_s
        if BLOCK_LABL_REGEXP =~ label
          :block
        elsif location.respond_to?(:base_label) && label != location.base_label.to_s
          # qualified label like "Foo#bar" / "Foo.bar" => a method frame
          :method
        elsif label == 'block' || label.start_with?('block ')
          :block
        else
          :method
        end
      elsif self.local_variables && iseq
        if iseq.type == :block
          :block
        elsif callee
          :method
        else
          :other
        end
      else
        :c
      end
    end

    BLOCK_LABL_REGEXP = /\Ablock( \(\d+ levels\))* in (.+)\z/

    def block_identifier
      return unless frame_type == :block
      re_match = location.label.match(BLOCK_LABL_REGEXP)
      _, level, block_loc = re_match ? re_match.to_a : [nil, nil, location.label]

      [level || "", block_loc]
    end

    def method_identifier
      return unless frame_type == :method
      "#{klass_sig}#{callee}"
    end

    def c_identifier
      return unless frame_type == :c
      "[C] #{klass_sig}#{location.base_label}"
    end

    def other_identifier
      return unless frame_type == :other
      location.label
    end

    def callee
      self._callee ||= begin
                         self.binding&.eval('__callee__')
                       rescue NameError # BasicObject
                         nil
                       end
    end

    def return_str
      if self.binding && iseq && has_return_value
        DEBUGGER__.safe_inspect(return_value, short: true)
      end
    end

    def matchable_location
      # realpath can sometimes be nil so we can't use it here
      "#{path}:#{location.lineno}"
    end

    def location_str
      "#{pretty_path}:#{location.lineno}"
    end

    def eval_binding
      if b = self.dupped_binding
        b
      else
        b = self.binding || TOPLEVEL_BINDING
        self.dupped_binding = b.dup
      end
    end

    def local_variables
      if lvars = self._local_variables
        lvars
      elsif b = self.binding
        b.local_variables.map{|var|
          [var, b.local_variable_get(var)]
        }.to_h
      end
    end

    def iseq_parameters_info
      unless iseq
        # Iseq-less frame: JVMTI frames can still reflect parameters; other
        # iseq-less frames (e.g. CRuby C frames) keep the old nil result.
        info = jvmti_parameters_info
        return info.empty? ? nil : info
      end

      case frame_type
      when :block, :method
        parameters_info
      else
        nil
      end
    end

    def parameters_info
      # No iseq (e.g. JRuby): derive parameters from the receiver's method
      # signature matched against the JVMTI-captured locals.
      return jvmti_parameters_info if iseq.nil?

      vars = iseq.parameters_symbols
      vars.map{|var|
        begin
          { name: var, value: DEBUGGER__.safe_inspect(local_variable_get(var), short: true) }
        rescue NameError, TypeError
          nil
        end
      }.compact
    end

    # JRuby JVMTI tier: there is no iseq, but a method frame carries its receiver
    # (self), method name (_callee) and the captured locals. Reflect the method's
    # parameter names and pair each with its captured value so backtraces show
    # `Klass#meth(arg=val)` like CRuby. Best-effort: returns [] if the method
    # can't be reflected (e.g. top-level <main>, BasicObject receivers).
    def jvmti_parameters_info
      lvars = self._local_variables
      return [] unless lvars && !lvars.empty?
      recv = self.self
      name = self._callee
      return [] unless name && /\A[A-Za-z_]\w*[?!=]?\z/ =~ name.to_s

      m = begin
        recv.method(name.to_sym)
      rescue NameError, TypeError
        return []
      end

      m.parameters.filter_map do |kind, pname|
        next if pname.nil? || kind == :block # &blk isn't a positional value
        next unless lvars.key?(pname)
        { name: pname, value: DEBUGGER__.safe_inspect(lvars[pname], short: true) }
      end
    rescue StandardError
      []
    end

    private def get_singleton_class obj
      obj.singleton_class # TODO: don't use it
    rescue Exception
      nil
    end

    private def local_variable_get var
      local_variables[var]
    end

    private def klass_sig
      if self.class == get_singleton_class(self.self)
        "#{self.self}."
      else
        "#{self.class}#"
      end
    end
  end
end
