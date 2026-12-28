# frozen_string_literal: true

require "json"
require "pathname"
require "fileutils"
require "cgi/escape"
require "etc"
require "ripper"
require "stringio"
require "tempfile"
require "tessel"

require_relative "glaze/version"

module Glaze
  class Error < StandardError; end
  BUILT_INS = %i[time frame mouse resolution frag_coord u].freeze
  FEEDBACK_FPS = 60
  TYPE_SIZES = { float: [4, 4], int: [4, 4], bool: [4, 4], vec2: [8, 8], vec3: [12, 16], vec4: [16, 16] }.freeze

  Param = Struct.new(:name, :type, :default, :range, :step, :file, :color, :buffer, keyword_init: true) do
    def maximum
      return range.exclude_end? ? range.end.ceil - 1 : range.end.floor if type == :int

      range.exclude_end? ? range.end.to_f.prev_float : range.end
    end

    def feedback?
      type == :sampler2D && file.nil? && buffer.nil?
    end
  end

  class ParamsContext
    attr_reader :params

    def initialize
      @params = []
    end

    TYPE_SIZES.keys.each do |type|
      define_method(type) do |name, default: nil, range: nil, step: nil|
        name = name.to_sym
        raise ArgumentError, "uniform name is reserved: #{name}" if BUILT_INS.include?(name)
        raise ArgumentError, "duplicate uniform: #{name}" if @params.any? { |param| param.name == name }
        default = default_for(type, default)
        validate(type, default, range, step)
        @params << Param.new(name: name, type: type, default: default, range: range, step: step)
      end
    end

    # Declares a vec3 that panels edit with a color picker. The default is a hex code or three numbers from 0.0 to 1.0.
    def color(name, default: "#ffffff")
      vec3(name, default: Glaze.parse_color(default))
      @params.last.color = true
    end

    def texture(name, file:)
      raise ArgumentError, "texture file is required" if file.to_s.empty?
      sampler(name, file.to_s)
    end

    # Declares a texture that holds the previous frame.
    def feedback(name)
      sampler(name, nil)
    end

    def uniforms(&block)
      params(&block)
    end

    private

    def sampler(name, file, buffer = nil)
      name = name.to_sym
      raise ArgumentError, "uniform name is reserved: #{name}" if BUILT_INS.include?(name)
      raise ArgumentError, "duplicate uniform: #{name}" if @params.any? { |param| param.name == name }
      @params << Param.new(name: name, type: :sampler2D, file: file, buffer: buffer)
    end

    def default_for(type, value)
      return value unless value.nil?
      type == :bool ? false : type == :int ? 0 : type.to_s.start_with?("vec") ? Array.new(type.to_s.delete_prefix("vec").to_i, 0.0) : 0.0
    end

    def validate(type, default, range, step)
      case type
      when :float
        raise TypeError, "float uniform default must be numeric" unless default.is_a?(Numeric)
        raise ArgumentError, "float uniform default must be finite" unless default.real? && default.to_f.finite?
      when :int
        raise TypeError, "int uniform default must be an integer" unless default.is_a?(Integer)
      when :bool
        raise TypeError, "bool uniform default must be true or false" unless [true, false].include?(default)
      else
        size = type.to_s.delete_prefix("vec").to_i
        raise TypeError, "vector uniform default must be an array" unless default.is_a?(Array)
        raise ArgumentError, "vector uniform default has the wrong length" unless default.length == size
        raise TypeError, "vector uniform default must be numeric" unless default.all? { |value| value.is_a?(Numeric) }
        raise ArgumentError, "vector uniform default must be finite" unless default.all? { |value| value.real? && value.to_f.finite? }
      end
      if range
        raise ArgumentError, "uniform range is only valid for numeric uniforms" unless %i[float int].include?(type)
        raise TypeError, "uniform range must be a Range" unless range.is_a?(Range)
        raise TypeError, "uniform range endpoints must be numeric" unless range.begin.is_a?(Numeric) && range.end.is_a?(Numeric)
        raise ArgumentError, "uniform range must increase" unless range.begin < range.end
        raise ArgumentError, "uniform range must be finite" unless range.begin.to_f.finite? && range.end.to_f.finite?
        raise ArgumentError, "uniform default #{default} is outside its range #{range}; set default: to a value inside" unless range.cover?(default)
      end
      if step
        raise ArgumentError, "uniform step is only valid for numeric uniforms" unless %i[float int].include?(type)
        raise TypeError, "uniform step must be numeric" unless step.is_a?(Numeric)
        raise ArgumentError, "uniform step must be positive and finite" unless step.positive? && step.to_f.finite?
        raise TypeError, "int uniform step must be an integer" if type == :int && !step.is_a?(Integer)
      end
    end
  end

  class Definition
    attr_reader :name, :fragment_block, :helper_blocks, :function_blocks, :source

    def initialize(name)
      @name = name.to_sym
      @params = []
      @helper_blocks = []
      @function_blocks = []
    end

    def params(&block)
      return @params unless block

      context = ParamsContext.new
      context.instance_eval(&block)
      duplicate = context.params.find { |param| @params.any? { |existing| existing.name == param.name } }
      raise ArgumentError, "duplicate uniform: #{duplicate.name}" if duplicate
      @params.concat(context.params)
    end

    alias uniforms params

    def fragment(mode = :ruby, &block)
      check_mode(:fragment, mode)
      @fragment_block = block
      @source = block&.source_location
    end

    # Declares an image that the block draws before the fragment. Every block can read it as a texture.
    def buffer(name, mode = :ruby, &block)
      check_mode(:buffer, mode)
      raise ArgumentError, "buffer #{name} has no block" unless block

      params { sampler(name, nil, block) }
    end

    def helpers(mode = :ruby, &block)
      check_mode(:helpers, mode)
      @helper_blocks << block
    end

    def functions(&block) = @function_blocks << block

    def param(name)
      @params.find { |param| param.name == name.to_sym }
    end

    def feedback? = @params.any?(&:feedback?)

    def buffers = @params.select(&:buffer)

    # Whether a frame depends on earlier ones. A buffer reads the previous frame of itself and of later buffers.
    def history?
      return true if feedback?
      return false if buffers.empty?

      extractor = RLSL::Prism::SourceExtractor.new
      source = @helper_blocks.map { |block| extractor.extract_unit(block).body }.join("\n")
      buffers.any? do |param|
        source += "\n#{extractor.extract_unit(param.buffer).body}"
        drawn = buffers.take_while { |other| other != param }
        (buffers - drawn).any? { |other| source.match?(/\b#{other.name}\b/) }
      end
    end

    # Checks values against the declared types and ranges, and returns them keyed by symbol.
    def param_values(values)
      values.to_h do |name, value|
        declared = param(name)
        raise ArgumentError, "unknown uniform#{"; the shader has #{@params.map(&:name).join(", ")}" if @params.any?}" unless declared
        raise ArgumentError, "texture uniforms cannot be set" if declared.type == :sampler2D

        value = Glaze.parse_color(value) if declared.color
        ParamsContext.new.public_send(declared.type, declared.name, default: value, range: declared.range)
        [declared.name, value]
      rescue TypeError, ArgumentError => e
        raise e.class, "#{name}: #{e.message.sub("default", "value").sub(/; set default: .*/, "")}"
      end
    end

    # Reads the images of the texture params, whose paths are relative to the shader file.
    def texture_images
      # Phones store many photos sideways.
      texture_files.transform_values { |file| Tessel.read(file).then { |image| image.respond_to?(:upright) ? image.upright : image } }
    end

    def texture_files
      @params.select(&:file).to_h { |param| [param.name, File.expand_path(param.file, texture_directory)] }
    end

    # Relative to the current directory, so that a shared screenshot does not reveal where the user keeps files.
    def texture_directory
      directory = @directory || (@file ? File.dirname(@file) : ".")
      Pathname(File.expand_path(directory)).relative_path_from(Dir.pwd).to_s
    end

    def rlsl_builder(fragment = @fragment_block)
      require "rlsl"
      definition = self
      builder = RLSL::ShaderBuilder.new(@name)
      builder.uniforms do
        float :time
        int :frame
        vec4 :mouse
        definition.params.each { |param| public_send(param.type, param.name) }
      end
      function_blocks = @function_blocks
      begin
        builder.functions { function_blocks.each { |block| instance_eval(&block) } }
      rescue ArgumentError => e
        raise unless @file

        raise Error, Glaze.located_message(e, @file)
      end
      if @helper_blocks.length > 1
        builder.helpers_source(combined_helpers)
      elsif @helper_blocks.any?
        builder.helpers(&@helper_blocks.first)
      end
      raise Error, "shader #{@name} has no fragment" unless fragment
      builder.fragment(:ruby, &fragment)
      builder
    end

    private

    # RLSL also accepts a mode, so shaders copied from its documentation pass one.
    def check_mode(name, mode)
      raise ArgumentError, "#{name} must be written in Ruby" unless mode == :ruby
    end

    # RLSL keeps only the last helpers block, so several blocks are passed as one source.
    # The blank lines keep the line numbers in RLSL errors equal to those in the shader file.
    def combined_helpers
      extractor = RLSL::Prism::SourceExtractor.new
      @helper_blocks.map { |block| extractor.extract_unit(block) }.reduce(+"") do |source, unit|
        source << "\n" * [unit.line_offset - source.count("\n"), 1].max << unit.body
      end
    end
  end

  class Loader
    Result = Struct.new(:definition, :error, :location, keyword_init: true) do
      def ok? = !definition.nil? && error.nil?
    end

    def load(path, directory: nil)
      Result.new(definition: Glaze.load_file(path, directory: directory))
    rescue StandardError => e
      Result.new(error: e, location: e.backtrace&.first)
    end
  end

  module Runners
    class ParamPanel
      attr_reader :ui

      def initialize(definition)
        require "twiddle"
        @definition = definition
        @ui = Twiddle::Context.new
      end

      def render(image, events:, values:)
        @ui.frame(events: events) do |ui|
          ui.window("Parameters") do
            @definition.params.each do |param|
              next if param.type == :sampler2D

              if param.range && %i[float int].include?(param.type)
                values[param.name] = ui.slider(param.name.to_s, values[param.name], param.range.begin..param.maximum)
              elsif param.color
                levels = values[param.name].map { |channel| (channel * 255).round }
                edited = ui.color_edit(param.name.to_s, levels)
                values[param.name] = edited.map { |level| level.round / 255.0 } unless edited == levels
              else
                ui.label("#{param.name}: #{values[param.name].inspect}")
              end
            end
          end
        end
        @ui.render(image)
      end
    end

    # Holds what the feedback params and the buffers of a runner read, by the name of the buffer. The visible frame is :frame.
    module Feedback
      BLACK = Tessel::Image.new(1, 1, fill: [0, 0, 0, 255])
      private_constant :BLACK

      private

      # Rendering the same time again, as a paused window does, reads the same frame again.
      # Going back in time starts over.
      def previous_frames(time)
        @previous = @latest.nil? || time < @time ? Hash.new(BLACK) : @latest unless time == @time
        @time = time
        @previous
      end

      # Texture rows start at v = 0, which is the bottom of the frame.
      def flip(image)
        row = image.width * 4
        bytes = (image.height - 1).downto(0).map { |y| image.bytes.byteslice(y * row, row) }.join
        Tessel::Image.from_rgba(image.width, image.height, bytes)
      end

      # Draws the buffers and then the frame. The block draws one of them with the given images.
      def draw_passes(time)
        frames = previous_frames(time).dup
        previous = frames[:frame]
        [*@definition.buffers.map(&:name), :frame].each do |name|
          images = @definition.params.select { |param| param.feedback? || param.buffer }.to_h do |param|
            [param.name, param.feedback? ? previous : frames[param.name]]
          end
          image = yield name, images
          frames[name] = flip(image) if image
        end
        @latest = frames
      end
    end

    class CPU
      include Feedback

      # The places inside of a pixel, around its own, whose colors antialiasing mixes. No two share a row or a column,
      # which smooths level and upright edges best.
      SAMPLES = [[-0.375, -0.125], [0.125, -0.375], [0.375, 0.125], [-0.125, 0.375]].freeze
      private_constant :SAMPLES

      attr_reader :definition

      def initialize(definition, antialias: false)
        require "rlsl"
        raise Error, "antialiasing would blur the previous frame that feedback params read" if antialias && definition.feedback?

        if definition.params.any? { |param| param.type == :sampler2D } && !RLSL::UniformTypes.compiled_types.include?(:sampler2D)
          raise Error, "feedback params require rlsl newer than 1.0.1" if definition.feedback?
          raise Error, "texture params require the Metal renderer or rlsl newer than 1.0.1"
        end
        @definition = definition
        @textures = definition.texture_images
        @shader = rgba_builder(definition, definition.rlsl_builder, antialias, definition.feedback?).compile_and_load
        @buffer_shaders = definition.buffers.to_h do |param|
          [param.name, rgba_builder(definition, definition.rlsl_builder(param.buffer), false, true).compile_and_load]
        end
      end

      def render(width:, height:, time: 0.0, frame: 0, mouse: [0.0, 0.0, 0.0, 0.0], params: {})
        uniforms = @definition.params.to_h { |param| [param.name, params.fetch(param.name, param.default)] }
        uniforms = uniforms.merge(time: time, frame: frame, mouse: mouse, **@textures)
        visible = nil
        draw_passes(time) do |name, images|
          buffer = "\0".b * (width * height * 4)
          (name == :frame ? @shader : @buffer_shaders[name]).render(buffer, width, height, uniforms.merge(images))
          image = Tessel::Image.from_rgba(width, height, buffer)
          next image unless name == :frame

          visible = image
          image if @definition.feedback?
        end
        visible
      end

      private

      # rlsl's C renderer writes BGRA, while Tessel and RBGL use RGBA.
      # Swapping red and blue in the shader is much cheaper than converting each frame.
      def rgba_builder(definition, source, antialias, reread)
        fragment = source.transpile_fragment(:c)
        helpers = source.transpile_helpers(:c)
        builder = RLSL::ShaderBuilder.new(definition.name)
        builder.uniforms { source.uniform_types.each { |name, type| public_send(type, name) } }
        builder.helpers(:c) do
          "#{helpers}\nstatic inline vec3 glaze_fragment(vec2 frag_coord, vec2 resolution, Uniforms u) {\n#{fragment}\n}\n"
        end
        # rlsl drops the fraction of a color level, which would darken what is read again in each frame. GPUs round it.
        rounding = reread ? " + 0.5f / 255.0f" : ""
        builder.fragment(:c) do
          "#{antialias ? mixed_color : "vec3 color = glaze_fragment(frag_coord, resolution, u);\n"}" \
            "return vec3_new(color.z#{rounding}, color.y#{rounding}, color.x#{rounding});"
        end
        builder
      end

      # Limits each color first, so a very bright side of an edge does not hide the other one.
      def mixed_color
        samples = SAMPLES.map do |x, y|
          "sample = glaze_fragment(vec2_new(frag_coord.x + #{x}f, frag_coord.y + #{y}f), resolution, u);\n" +
            %w[x y z].map { |channel| "color.#{channel} += fminf(fmaxf(sample.#{channel}, 0.0f), 1.0f) * #{1.0 / SAMPLES.length}f;\n" }.join
        end
        "vec3 color = vec3_new(0.0f, 0.0f, 0.0f), sample;\n#{samples.join}"
      end
    end

    class Metal
      include Feedback

      attr_reader :definition

      # metaco has textures since version 0.3.0.
      def self.supports?(definition)
        return false if definition.buffers.any? && !hidden_passes?

        definition.params.none? { |param| param.type == :sampler2D } || Metaco.respond_to?(:texture_create)
      end

      # Older versions of rlsl show each buffer in the window for a moment.
      def self.hidden_passes?
        require "rlsl"
        RLSL::MSL::Shader.instance_method(:render_metal).parameters.include?(%i[key present])
      end

      def initialize(definition, handle)
        raise Error, "buffers in the Metal renderer require rlsl 1.4.0 or newer" if definition.buffers.any? && !self.class.hidden_passes?
        raise Error, "texture and feedback params require metaco 0.3.0 or newer" unless self.class.supports?(definition)
        @definition = definition
        @handle = handle
        @textures = {}
        @uploaded = {}
        begin
          definition.texture_images.each do |name, image|
            @textures[name] = Metaco.texture_create(handle, image.width, image.height, image.bytes)
          end
          @shader = definition.rlsl_builder.build_metal_shader
          @shader.prepare(handle)
          @buffer_shaders = definition.buffers.to_h { |param| [param.name, definition.rlsl_builder(param.buffer).build_metal_shader] }
          @buffer_shaders.each_value { |shader| shader.prepare(handle) }
        rescue Exception
          close
          raise
        end
      end

      def render(width:, height:, time: 0.0, frame: 0, mouse: [0.0, 0.0, 0.0, 0.0], params: {})
        uniforms = @definition.params.reject { |param| param.type == :sampler2D }.to_h { |param| [param.name, params.fetch(param.name, param.default)] }
        uniforms = uniforms.merge(time: time, frame: frame, mouse: mouse)
        result = nil
        draw_passes(time) do |name, images|
          textures = @textures.merge(images.to_h { |param, image| [param, upload(param, image)] })
          if name == :frame
            result = @shader.render_metal(@handle, width, height, uniforms, textures: textures)
            read_image(width, height) if @definition.feedback?
          else
            @buffer_shaders[name].render_metal(@handle, width, height, uniforms, textures: textures, present: false)
            read_image(width, height)
          end
        end
        result
      end

      def read_image(width, height)
        Tessel::Image.from_rgba(width, height, Metaco.read_pixels(@handle))
      end

      def close
        [*@textures.values, *@uploaded.values.map(&:last)].each { |texture| Metaco.texture_destroy(texture) }
        @textures.clear
        @uploaded.clear
      end

      private

      def upload(name, image)
        current, texture = @uploaded[name]
        return texture if image.equal?(current)

        if current && [image.width, image.height] == [current.width, current.height]
          Metaco.texture_update(texture, image.bytes)
        else
          Metaco.texture_destroy(@uploaded.delete(name).last) if texture
          texture = Metaco.texture_create(@handle, image.width, image.height, image.bytes)
        end
        @uploaded[name] = [image, texture]
        texture
      end
    end

    class Window
      def initialize(path, width:, height:, backend: :auto, renderer: :auto, fps: 60, frames: nil, output_dir: ".", panel: false, params: {}, directory: nil)
        requested_backend = backend.to_sym
        @renderer = renderer.to_sym
        if @renderer == :auto && %i[cpu metal].include?(requested_backend)
          @renderer = requested_backend
          requested_backend = requested_backend == :metal ? :cocoa : :auto
        end
        @path, @width, @height, @backend, @fps, @frames, @output_dir, @panel = path, width, height, requested_backend, fps, frames, output_dir, panel
        @params = params
        @directory = directory
        raise ArgumentError, "unknown RBGL backend: #{@backend}; use auto, cocoa, x11, wayland, terminal, or file" unless %i[auto file cocoa x11 wayland terminal].include?(@backend)
        raise ArgumentError, "renderer must be :auto, :cpu, or :metal" unless %i[auto cpu metal].include?(@renderer)
        raise ArgumentError, "the parameter panel requires the CPU renderer" if @panel && @renderer == :metal
        @renderer = :cpu if @panel
        raise ArgumentError, "fps must be positive" unless @fps.positive?
      end

      def run
        require "rbgl"
        watcher = Watcher.new(@path)
        watcher.changed?
        loaded = Loader.new.load(@path, directory: @directory)
        raise loaded.error unless loaded.ok?
        textures = loaded.definition.texture_files.values
        params = ParamState.new(loaded.definition, loaded.definition.param_values(@params))
        options = @backend == :file ? { format: :ppm, output_dir: @output_dir, max_frames: @frames || 1 } : {}
        window = RBGL::GUI::Window.new(width: @width, height: @height, title: "glaze: #{loaded.definition.name}", backend: @backend, **options)
        metal = @renderer == :metal || (@renderer == :auto && window.metal_available? && Metal.supports?(loaded.definition))
        raise LoadError, "Metal backend is unavailable" if metal && !window.metal_available?
        renderer = metal ? Metal : CPU
        runner = renderer == Metal ? Metal.new(loaded.definition, window.native_handle) : CPU.new(loaded.definition)
        panel = @panel ? ParamPanel.new(loaded.definition) : nil
        input = InputState.new(width: @width, height: @height)
        clock = Clock.new
        show_hud = true
        reload_error = nil
        printed_status = nil
        until window.should_close?
          started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          save_shot = false
          events = Array(window.poll_events_raw)
          events.each do |event|
            case event[:type]
            when :mouse_move then input.mouse_move(event[:x], event[:y])
            when :mouse_press then input.mouse_press(event[:x], event[:y])
            when :mouse_release then input.mouse_release(event[:x], event[:y])
            when :key_press
              key = event[:key]
              key = key.to_sym if key.respond_to?(:to_sym)
              save_shot = true if key == :s || event[:char] == "s"
              clock.paused? ? clock.resume : clock.pause if key == :space || event[:char] == " "
              clock.reset if key == :r
              show_hud = !show_hud if key == :h || event[:char] == "h"
              params.select(params.selected + 1) if %i[tab down].include?(key)
              params.select(params.selected - 1) if key == :up
              params.adjust(1) if key == :right
              params.adjust(-1) if key == :left
            when :resize
              @width, @height = event[:width], event[:height]
              input = InputState.new(width: @width, height: @height)
            end
          end
          if watcher.changed?(textures)
            candidate = Loader.new.load(@path, directory: @directory)
            begin
              raise candidate.error unless candidate.ok?
              textures = candidate.definition.texture_files.values
              next_runner = renderer == Metal ? Metal.new(candidate.definition, window.native_handle) : CPU.new(candidate.definition)
              previous_runner = runner
              runner = next_runner
              previous_runner.close if previous_runner.is_a?(Metal)
              params = params.carry_over(candidate.definition)
              panel = ParamPanel.new(candidate.definition) if panel
              reload_error = nil
              # The picture of the terminal backend covers all messages.
              warn "reloaded #{@path}" unless @backend == :terminal
            rescue ScriptError, StandardError => e
              reload_error = e.message.gsub(File.expand_path(@path)) { @path }
              warn "reload failed: #{reload_error}" unless @backend == :terminal
            end
          end
          clock.tick
          image = runner.render(width: @width, height: @height, time: clock.time, frame: clock.frame - 1, mouse: input.mouse, params: params.values)
          save_screenshot(runner, image, params) if save_shot
          if image
            draw_hud(image, runner.definition, params, reload_error) if show_hud
          elsif show_hud
            # The Metal renderer draws straight to the window, so the parameter goes to the terminal.
            status = param_status(runner.definition, params)
            warn status if status && status != printed_status
            printed_status = status
          end
          panel&.render(image, events: events, values: params.values)
          window.set_pixels(image.bytes) if image
          delay = 1.0 / @fps - (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
          sleep(delay) if delay.positive? && @backend != :file
        end
      ensure
        runner.close if runner.is_a?(Metal)
        window&.close
      end

      private

      def save_screenshot(runner, image, params)
        image = runner.read_image(@width, @height) if runner.is_a?(Metal)
        FileUtils.mkdir_p("shots")
        destination = File.join("shots", "#{runner.definition.name}-#{Time.now.strftime('%Y%m%d-%H%M%S')}.png")
        Glaze.save_capture(image, runner.definition, destination, params: params.values)
      rescue StandardError => e
        warn "screenshot failed: #{e.message}"
      end

      def param_status(definition, params)
        parameter = definition.params[params.selected]
        return if parameter.nil? || parameter.type == :sampler2D

        value = params.values[parameter.name]
        "#{parameter.name}: #{value.is_a?(Float) ? value.round(6) : value.inspect}"
      end

      def draw_hud(image, definition, params, reload_error)
        require "glyphic"
        columns = [image.width / 6, 1].max
        text = reload_error ? wrap("reload failed: #{reload_error}", columns) : param_status(definition, params)&.slice(0, columns)
        return unless text

        font = Glyphic.default
        height = 20 + text.count("\n") * font.line_height
        image.fill_rect(0, 0, image.width, [height, image.height].min, [0, 0, 0, 190], blend: :alpha)
        font.draw(image, 4, 3, text, color: [255, 255, 255, 255])
      rescue LoadError
        nil
      end

      # Breaks lines at a space if there is one.
      def wrap(text, columns)
        text.scrub.lines(chomp: true).flat_map { |line| line.scan(/.{1,#{columns}}(?:\s|\z)|.{1,#{columns}}/) }.join("\n")
      end
    end
  end

  # Parameters that change during a recording, evenly from each of their values to the next.
  class Sweep
    def initialize(definition, stops)
      @stops = stops.to_h do |name, values|
        type = definition.param_values(name => values.first).then { definition.param(name).type }
        raise ArgumentError, "#{name}: only numbers can change during a recording" if type == :bool

        [name.to_sym, [type, values.map { |value| definition.param_values(name => value).values.first }]]
      end
    end

    # position runs from 0.0 for the first frame to 1.0 for the last one.
    def at(position)
      @stops.transform_values do |type, values|
        index = [(position * (values.length - 1)).floor, values.length - 2].min
        part = position * (values.length - 1) - index
        from, to = values[index, 2].map { |value| Array(value) }
        blended = from.zip(to).map { |first, last| first * (1 - part) + last * part }
        blended = blended.map(&:round) if type == :int
        values.first.is_a?(Array) ? blended : blended.first
      end
    end
  end

  class Clock
    attr_reader :time, :frame

    def initialize(clock: Process.method(:clock_gettime))
      @clock = clock
      @started = now
      @time = 0.0
      @frame = 0
      @paused = false
    end

    def tick
      @time = now - @started unless @paused
      @frame += 1
      self
    end

    def pause = (@paused = true)
    def resume = (@started = now - @time; @paused = false)
    def paused? = @paused
    def reset = (@started = now; @time = 0.0; @frame = 0)
    def seek(seconds) = (@started = now - seconds.to_f; @time = seconds.to_f)

    private

    def now
      @clock.call(Process::CLOCK_MONOTONIC)
    end
  end

  class InputState
    attr_reader :mouse, :keys

    def initialize(width: 1, height: 1)
      @width = width
      @height = height
      @mouse = [0.0, 0.0, 0.0, 0.0]
      @keys = {}
    end

    def mouse_move(x, y)
      @mouse[0] = x
      @mouse[1] = @height - 1 - y
    end

    def mouse_press(x, y)
      mouse_move(x, y)
      @mouse[2] = @mouse[0]
      @mouse[3] = @mouse[1]
    end

    def mouse_release(x, y)
      mouse_move(x, y)
      @mouse[2] = -@mouse[2].abs
      @mouse[3] = -@mouse[3].abs
    end

    def key(key, down: true)
      @keys[key.to_sym] = down
    end
  end

  class ParamState
    attr_reader :values, :selected

    def initialize(definition, values = {})
      @values = definition.params.to_h { |param| [param.name, values.fetch(param.name, param.default)] }
      @params = definition.params
      @selected = 0
    end

    # Keeps the tuned values and the selection that still fit an edited definition.
    # An edited default replaces the tuned value.
    def carry_over(definition)
      kept = definition.params.select do |param|
        previous = @params.find { |candidate| candidate.name == param.name }
        previous && previous.type == param.type && previous.default == param.default &&
          (param.range.nil? || param.range.cover?(@values[param.name]))
      end
      state = self.class.new(definition, @values.slice(*kept.map(&:name)))
      state.select(definition.params.index { |param| param.name == @params[@selected]&.name })
      state
    end

    def select(index)
      @selected = @params.empty? ? 0 : [[index.to_i, 0].max, @params.length - 1].min
    end

    def adjust(amount)
      param = @params[@selected]
      return unless param && %i[float int].include?(param.type)
      step = param.step || (param.type == :int ? 1 : 0.01)
      value = @values[param.name] + amount.to_f * step
      value = [[value, param.range.begin].max, param.maximum].min if param.range
      @values[param.name] = param.type == :int ? value.round : value
    end
  end

  class Watcher
    def initialize(path)
      @path = path
      @source = nil
      @signature = nil
      @textures = {}
    end

    # The textures of the shader count too. A new one does not, because it came with a change of the source.
    def changed?(textures = [])
      times = textures.to_h { |file| [file, File.exist?(file) && File.mtime(file)] }
      saved = times.any? { |file, time| @textures.fetch(file, time) != time }
      @textures = times
      source_changed? || saved
    end

    private

    def source_changed?
      source = File.read(@path)
      # Many editors empty a file before they write it.
      return false if source.empty? || source == @source

      @source = source
      signature = normalized_signature(source)
      changed = signature != @signature
      @signature = signature
      changed
    rescue Errno::ENOENT
      false
    end

    # The parse tree without token positions ignores comments and layout, but not line breaks that end a statement.
    def normalized_signature(source)
      tree = Ripper.sexp_raw(source)
      tree ? tree.inspect.gsub(/", \[\d+, \d+\]\]/, '"]') : source
    end
  end

  module Export
    module UniformLayout
      module_function

      def build(params)
        offset = 0
        result = {}
        params.each do |param|
          size, alignment = TYPE_SIZES.fetch(param.type)
          offset = align(offset, alignment)
          result[param.name] = { offset: offset, type: param.type }
          offset += size
        end
        { fields: result, size: align(offset, 16) }
      end

      def align(value, alignment)
        (value + alignment - 1) / alignment * alignment
      end
      private_class_method :align
    end

    # Encodes a GIF in several processes, because choosing and applying the colors of a frame takes most of the
    # time of a recording and threads would share one core. The file equals the one that a single writer makes.
    module GIF
      LONGEST_CHUNK = 16
      private_constant :LONGEST_CHUNK

      module_function

      # Yields the number of each frame, and expects its image.
      # Calls progress with the number of finished frames.
      def write(path, width:, height:, fps:, frame_count:, progress: proc {}, processes: Etc.nprocessors, &render)
        options = { width: width, height: height, loop: true, palette: :per_frame }
        return write_alone(path, options, fps, frame_count, progress, &render) unless processes > 1 && Process.respond_to?(:fork)

        chunk_length = frame_count.fdiv(processes).ceil.clamp(1, LONGEST_CHUNK)
        chunks = (0...frame_count).each_slice(chunk_length)
        finished = 0
        encoders = []
        before = nil
        replace(path) do |output|
          collect = lambda do
            progress.call(finished)
            output.write(encoders.first.read)
            encoders.shift.close
            raise Error, "a process that encodes the GIF failed" unless $?.success?

            finished += chunk_length
          end
          chunks.each do |frames|
            images = frames.map(&render)
            collect.call if encoders.length == processes
            ending = frames.last == frame_count - 1
            encoders << fork_encoder { encode(images, before, frames.first, ending, fps, options) }
            before = images.last
          end
          collect.call until encoders.empty?
        end
      ensure
        encoders&.each do |encoder|
          Process.kill(:KILL, encoder.pid)
          encoder.close
        end
      end

      def write_alone(path, options, fps, frame_count, progress)
        Flipbook::GIF::Writer.open(path, **options) do |writer|
          frame_count.times do |frame|
            progress.call(frame)
            writer.add(yield(frame), delay: Rational(1, fps))
          end
        end
      end
      private_class_method :write_alone

      # Keeps an existing file until the new one is complete.
      def replace(path)
        mode = File.exist?(path) ? File.stat(path).mode & 0o777 : 0o666 & ~File.umask
        temporary = Tempfile.create(".glaze-", File.dirname(path), binmode: true)
        yield temporary
        temporary.close
        File.chmod(mode, temporary.path)
        File.rename(temporary.path, path)
      rescue Exception
        FileUtils.rm_f(temporary.path) if temporary
        raise
      end
      private_class_method :replace

      # Returns a stream of what the block returns.
      def fork_encoder
        stream = IO.popen("-", "rb")
        return stream if stream

        begin
          trap(:INT, "SYSTEM_DEFAULT")
          $stdout.binmode.write(yield)
          $stdout.flush
        rescue Exception => e
          $stderr.puts(e.message)
          exit!(1)
        end
        exit!(0)
      end
      private_class_method :fork_encoder

      # The part of the file from the first of the images to the last one.
      # The writer stores frames as the difference from the frame before, and rounds delays by their sum.
      # So it gets the frame before the images too, with the delay of all frames until then.
      def encode(images, before, first, ending, fps, options)
        $VERBOSE = nil if before # The first process already warned about short delays.
        io = StringIO.new("".b)
        writer = Flipbook::GIF::Writer.new(io, **options)
        start = 0
        if before
          header_end = io.pos
          # Whole seconds do not change the rounding, and GIF delays have a limit.
          writer.add(before, delay: Rational(first, fps) % 1 + 1)
          # Flipbook stores a frame when the next one arrives, and before version 0.4.0 at once.
          start = io.pos > header_end ? io.pos : nil
        end
        images.each do |image|
          writer.add(image, delay: Rational(1, fps))
          start ||= io.pos
        end
        writer.close
        io.string.byteslice(start..(ending ? -1 : -2))
      end
      private_class_method :encode
    end

    module WebGPU
      module_function

      def write(definition, path, params: {})
        values = definition.param_values(params)
        value_params = definition.params.reject { |param| param.type == :sampler2D }
        files = definition.texture_images
        images = definition.params.select { |param| param.type == :sampler2D }.map do |param|
          next { name: param.name, feedback: true } if param.feedback?
          next { name: param.name, buffer: definition.rlsl_builder(param.buffer).build_wgsl_shader } if param.buffer

          { name: param.name, data: "data:image/png;base64,#{[Tessel::PNG.encode(files[param.name])].pack('m0')}" }
        end
        layout = UniformLayout.build([
          Param.new(name: :resolution, type: :vec2),
          Param.new(name: :time, type: :float),
          Param.new(name: :frame, type: :int),
          Param.new(name: :mouse, type: :vec4),
          *value_params
        ])
        source = definition.rlsl_builder.build_wgsl_shader
        exported_params = value_params.map do |param|
          { name: param.name, type: param.type, color: param.color, default: values.fetch(param.name, param.default),
            range: param.range && [param.range.begin, param.range.end], exclude_end: param.range&.exclude_end?, step: param.step }
        end
        script_json = ->(value) { JSON.generate(value).gsub("</", "<\\/") }
        runner = File.read(File.expand_path("glaze/webgpu_runner.js", __dir__))
        html = <<~HTML
          <!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
          <title>#{CGI.escapeHTML(definition.name.to_s)}</title>
          <style>html,body{margin:0;width:100%;height:100%;background:#111;color:#eee;font:14px sans-serif}canvas{width:100%;height:100%;display:block}#panel{position:fixed;top:12px;left:12px;background:#000a;padding:12px}label{display:block}</style>
          <canvas></canvas><div id="panel"><div id="status"></div><div id="params"></div></div>
          <script>#{runner}
          const shaderSource = #{script_json.call(source)};
          const layout = #{script_json.call(layout)};
          const params = #{script_json.call(exported_params)};
          const images = #{script_json.call(images)};
          GlazeWGSL.run(document.querySelector("canvas"), shaderSource, layout, { params, images });
          </script>
        HTML
        File.write(path, html)
        path
      end
    end

    # Writes GLSL for the editor of shadertoy.com, with one part for each of its tabs.
    module Shadertoy
      BUFFERS = %w[A B C D].map { |letter| "Buffer #{letter}" }.freeze

      module_function

      def write(definition, path, params: {})
        raise Error, "export for Shadertoy requires rlsl 1.7.0 or newer" unless definition.rlsl_builder.respond_to?(:build_glsl_functions)

        textures = definition.params.select { |param| param.type == :sampler2D }
        raise Error, "Shadertoy has four channels, but #{definition.name} has #{textures.length} textures and buffers" if textures.length > 4

        # Shadertoy lets only buffers read their previous image, so with feedback the shader draws into one that the image shows.
        passes = textures.select(&:buffer).map { |param| [param, param.buffer] }
        passes << [textures.find(&:feedback?), definition.fragment_block]

        tabs = passes.each_with_index.to_h { |(param, _), index| [param, param ? BUFFERS.fetch(index) : "Image"] }
        channels = textures.map { |param| tabs[param] || "a texture, in place of #{param.file}" }
        values = definition.param_values(params)
        settings = (definition.params - textures).map { |param| "#{literal(param.type, values.fetch(param.name, param.default))} /* #{param.name} */" }
        parts = passes.map { |param, fragment| part(tabs[param], definition.rlsl_builder(fragment), textures, channels, settings) }
        if passes.last.first
          parts << "// ---- Image ----\n// Set iChannel0 to #{tabs[passes.last.first]}.\n" \
                   "void mainImage(out vec4 fragColor, in vec2 fragCoord) {\n    fragColor = texelFetch(iChannel0, ivec2(fragCoord), 0);\n}\n"
        end
        File.write(path, parts.join("\n"))
        path
      end

      def part(tab, builder, textures, channels, settings)
        code = builder.build_glsl_functions(textures: textures.each_with_index.to_h { |param, index| [param.name, "iChannel#{index}"] })
        uniforms = ["iResolution.xy", "iTime", "iFrame", "iMouse", *settings].join(",\n        ")
        used = channels.each_with_index.filter_map { |channel, index| "// Set iChannel#{index} to #{channel}.\n" if code.include?("iChannel#{index}") }
        "// ---- #{tab} ----\n#{used.join}#{code}\n" \
          "void mainImage(out vec4 fragColor, in vec2 fragCoord) {\n    u = ShaderUniforms(\n        #{uniforms}\n    );\n" \
          "    fragColor = vec4(clamp(shader_fragment(fragCoord - 0.5, iResolution.xy), 0.0, 1.0), 1.0);\n}\n"
      end
      private_class_method :part

      def literal(type, value)
        return "#{type}(#{value.map(&:to_f).join(", ")})" if value.is_a?(Array)

        (type == :float ? value.to_f : value).to_s
      end
      private_class_method :literal
    end
  end

  module_function

  def shader(name, &block)
    definition = Definition.new(name)
    definition.instance_eval(&block) if block
    definitions << definition
    definition
  end

  def definitions
    @definitions ||= []
  end

  # Returns a hex code such as "#ff8800" or "#f80" as three numbers from 0.0 to 1.0, and other values as they are.
  def parse_color(value)
    return value unless value.is_a?(String)

    digits = value[/\A#(\h{3}|\h{6})\z/, 1]
    raise ArgumentError, "color must be a hex code such as \"#ff8800\" or three numbers, got #{value.inspect}" unless digits

    digits.scan(digits.length == 3 ? /./ : /../).map { |channel| (channel.length == 1 ? channel * 2 : channel).hex / 255.0 }
  end

  # Texture params are read from directory, which is the directory of the shader file by default.
  def load_file(path, directory: nil)
    definitions.clear
    File.read(path)
    load(File.expand_path(path), true)
    raise Error, "expected one Glaze.shader in #{path}, found #{definitions.length}" unless definitions.length == 1
    definitions.first.tap do |definition|
      definition.instance_variable_set(:@file, path)
      definition.instance_variable_set(:@directory, directory)
    end
  rescue ScriptError, StandardError => e
    raise Error, located_message(e, path)
  end

  # The message of an error, after the path and the line of the shader file that raised it.
  def located_message(error, path)
    full_path = File.expand_path(path)
    # A SyntaxError already names the file.
    return error.message.gsub(full_path, path) if error.message.start_with?("#{full_path}:")

    # Ruby reports the real path of a file that was loaded through a symlink.
    paths = [full_path, *(File.realpath(path) if File.exist?(path))]
    line = error.backtrace_locations&.find { |location| paths.include?(location.absolute_path) }&.lineno
    # Ruby 3.1 appends the source line and suggestions to the message of a NameError.
    message = error.is_a?(NameError) ? error.message.lines.first.chomp : error.message
    "#{[path, line].compact.join(":")}: #{message}"
  end

  def render(definition, width:, height:, time: 0.0, params: {})
    image = Tessel::Image.new(width, height)
    return image unless definition.fragment_block
    uniforms = definition.params.to_h { |param| [param.name, params.fetch(param.name, param.default)] }
    (0...height).each do |y|
      (0...width).each do |x|
        value = definition.fragment_block.call([x + 0.5, y + 0.5], [width, height], uniforms.merge(time: time, resolution: [width, height], frag_coord: [x + 0.5, y + 0.5]))
        rgba = value.is_a?(Array) ? value : [value, value, value, 1.0]
        rgba = rgba.first(4).map { |channel| [[(channel.to_f <= 1 ? channel.to_f * 255 : channel.to_f).round, 0].max, 255].min }
        rgba << 255 if rgba.length == 3
        image[x, y] = rgba
      end
    end
    image
  end

  def export_webgpu(definition, path, params: {})
    Export::WebGPU.write(definition, path, params: params)
  end

  # Writes GLSL to paste into the editor of shadertoy.com.
  def export_shadertoy(definition, path, params: {})
    Export::Shadertoy.write(definition, path, params: params)
  end

  def run_file(path, **options)
    Runners::Window.new(path, **options).run
  end

  # A shader with feedback or buffers can depend on the frames before the captured one, which are rendered first.
  def capture(definition, path, time: 0.0, params: {}, size: [640, 360], antialias: false)
    raise Error, "capture needs a shader from Glaze.shader or Glaze.load_file, got #{definition.inspect}" unless definition.is_a?(Definition)

    runner = Runners::CPU.new(definition, antialias: antialias)
    frame = definition.history? ? (time * FEEDBACK_FPS).floor : 0
    frame.times do |index|
      runner.render(width: size[0], height: size[1], time: index.fdiv(FEEDBACK_FPS), frame: index, params: params)
    end
    image = runner.render(width: size[0], height: size[1], time: time, frame: frame, params: params)
    save_capture(image, definition, path, params: params)
  end

  def save_capture(image, definition, path, params: {})
    source = definition.instance_variable_get(:@file) && File.read(definition.instance_variable_get(:@file))
    metadata = { "glaze:source" => source.to_s, "glaze:uniforms" => JSON.generate(params), "Software" => "glaze" }
    metadata["glaze:directory"] = definition.texture_directory if definition.params.any? { |param| param.type == :sampler2D }
    image.instance_variable_get(:@metadata).merge!(metadata)
    image.write(path)
  end
end
