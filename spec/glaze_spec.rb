# frozen_string_literal: true

require "tmpdir"
require "open3"
require "rbconfig"
require "flipbook"

RSpec.describe Glaze do
  # Each step is the event list of one frame, or a callable that runs before the frame and may return events.
  def run_session(path, *steps, **options)
    require "rbgl"
    frames = []
    window = double("window", metal_available?: false, close: nil)
    allow(RBGL::GUI::Window).to receive(:new).and_return(window)
    allow(window).to receive(:should_close?) { frames.length == steps.length }
    allow(window).to receive(:poll_events_raw) do
      step = steps[frames.length]
      events = step.respond_to?(:call) ? step.call : step
      events.is_a?(Array) ? events : []
    end
    allow(window).to receive(:set_pixels) { |bytes| frames << bytes }
    Glaze.run_file(path, width: 2, height: 2, fps: 1000, **options)
    frames
  end

  def glaze(*arguments)
    root = File.expand_path("..", __dir__)
    Open3.capture3(ENV.to_h, RbConfig.ruby, "-I#{root}/lib", File.join(root, "exe/glaze"), *arguments)
  end

  def stub_metaco
    Object.send(:remove_const, :Metaco) if Object.autoload?(:Metaco)
    stub_const("Metaco", Module.new)
  end

  it "has a version number" do
    expect(Glaze::VERSION).not_to be nil
  end

  it "writes a shot to the standard output" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "red.rb")
      File.write(path, "Glaze.shader(:red) { fragment { |_p, _res, _u| vec3(1.0, 0.0, 0.0) } }\n")
      stdout, stderr, status = Dir.chdir(directory) { glaze("shot", path, "--size", "3x2", "-o", "-") }
      expect(status).to be_success, stderr
      image = Tessel::PNG.decode(stdout.b)
      expect([image.width, image.height, image[0, 0], Dir.children(directory)]).to eq([3, 2, [255, 0, 0, 255], ["red.rb"]])
    end
  end

  it "captures a shader that the program itself defines" do
    definition = Glaze.shader(:inline) do
      fragment { |position, resolution, _u| vec3(position / resolution, 1.0) }
    end
    Dir.mktmpdir do |directory|
      path = File.join(directory, "inline.png")
      Glaze.capture(definition, path, size: [2, 2])

      expect(Tessel.read(path)[1, 0]).to eq([127, 127, 255, 255])
    end
  ensure
    Glaze.definitions.clear
  end

  it "smooths edges without moving them or changing even colors" do
    Dir.mktmpdir do |directory|
      Dir.chdir(directory) do
        File.write("edge.rb", <<~SHADER)
          Glaze.shader(:edge) do
            fragment { |p, _r, _u| vec3(step(1.0, p.x) * 50.0 - step(2.5, p.x) * 60.0, step(1.0, p.y), 0.4) }
          end
        SHADER
        channels = lambda do |*options|
          _, error, status = glaze("shot", "edge.rb", "--size", "4x3", *options)
          raise error unless status.success?

          image = Tessel.read("shot.png")
          [(0..3).map { |x| image[x, 0][0] }, (0..2).map { |y| image[0, y][1] }.minmax, image[0, 0][2]]
        end

        expect(channels.call).to eq([[0, 255, 255, 0], [0, 255], 102])
        expect(channels.call("--antialias")).to eq([[0, 127, 255, 0], [0, 255], 102])
        _, error, status = glaze("record", "edge.rb", "--size", "4x3", "--seconds", "0.1", "--fps", "10", "--antialias")
        expect([error, status.success?]).to eq(["", true])
        expect(Tessel.read("frames/frame_00000.png").bytes).to eq(Tessel.read("shot.png").bytes)

        File.write("trail.rb", "Glaze.shader(:trail) { params { feedback :last }; fragment { |p, r, u| texture(u.last, p / r).rgb } }\n")
        expect(glaze("shot", "trail.rb", "--antialias")[1]).to match(/antialiasing would blur the previous frame/)
      end
    end
  end

  it "points to -o when only a name is given" do
    expect(glaze("shot", "a.rb", "a.png")[1]).to eq("glaze: unexpected argument: a.png; name the output with -o\n")
  end

  it "names a missing shader file" do
    expect(glaze("shot", "missing.rb")[1]).to eq("glaze: missing.rb: No such file or directory - missing.rb\n")
  end

  it "collects params and renders a fragment" do
    definition = Glaze.shader(:solid) do
      params { float :brightness, default: 0.5, range: 0.0..1.0 }
      fragment { |_coord, _resolution, u| [u[:brightness], 0.0, 0.0, 1.0] }
    end
    image = Glaze.render(definition, width: 1, height: 1)

    expect(definition.params.first.name).to eq(:brightness)
    expect(image[0, 0]).to eq([128, 0, 0, 255])
  ensure
    Glaze.definitions.clear
  end

  it "rejects duplicate params across blocks and clamps direct colors" do
    definition = Glaze::Definition.new(:duplicate)
    definition.params { float :gain }
    expect { definition.params { int :gain } }.to raise_error(ArgumentError, /duplicate uniform/)
    definition.fragment { [-0.2, 0.5, 300.0, 1.0] }

    expect(Glaze.render(definition, width: 1, height: 1)[0, 0]).to eq([0, 128, 255, 255])
  ensure
    Glaze.definitions.clear
  end

  it "aligns uniform fields" do
    params = [Glaze::Param.new(name: :a, type: :float), Glaze::Param.new(name: :b, type: :vec3), Glaze::Param.new(name: :c, type: :float)]

    layout = Glaze::Export::UniformLayout.build(params)

    expect(layout[:fields][:a][:offset]).to eq(0)
    expect(layout[:fields][:b][:offset]).to eq(16)
    expect(layout[:size]).to eq(32)
  end

  it "loads a shader file and renders the compiled C path with top-down RGBA pixels" do
    path = File.expand_path("../examples/gradient.rb", __dir__)
    result = Glaze::Loader.new.load(path)
    expect(result).to be_ok
    image = Glaze::Runners::CPU.new(result.definition).render(width: 2, height: 2)
    expect(image[0, 0][1]).to be > image[0, 1][1]
    expect(image[0, 0][0]).to be < image[1, 0][0]
    expect(image[0, 0][3]).to eq(255)
  end

  it "renders each color channel of the compiled C path in RGBA order with opaque alpha" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "channels.rb")
      File.write(path, <<~SHADER)
        Glaze.shader(:channels) do
          fragment do |frag_coord, _resolution, _u|
            vec3(frag_coord.x * 0.2, 0.4, frag_coord.y)
          end
        end
      SHADER
      image = Glaze::Runners::CPU.new(Glaze.load_file(path)).render(width: 3, height: 2)

      expect(image.bytes.unpack("C*").each_slice(4).to_a).to eq([
        [0, 102, 255, 255], [51, 102, 255, 255], [102, 102, 255, 255],
        [0, 102, 0, 255], [51, 102, 0, 255], [102, 102, 0, 255]
      ])
    end
  end

  it "renders the documented shader examples" do
    readme = File.read(File.expand_path("../README.md", __dir__))[/^~~~ruby\n(Glaze\.shader.*?)^~~~/m, 1]
    page = CGI.unescapeHTML(File.read(File.expand_path("../docs/index.html", __dir__))[%r{<pre><code>(.*?)</code></pre>}m, 1])
    Dir.mktmpdir do |directory|
      [readme, page].each do |source|
        path = File.join(directory, "example.rb")
        File.write(path, source)
        image = Glaze::Runners::CPU.new(Glaze.load_file(path)).render(width: 2, height: 1, time: 0.25)

        expect([image[0, 0], image[1, 0]]).to eq([[63, 51, 102, 255], [191, 51, 102, 255]])
      end
    end
  end

  it "renders the documented port of a Shadertoy ray marcher" do
    source = File.read(File.expand_path("../README.md", __dir__))[/^~~~ruby\n(Glaze\.shader\(:spheres\).*?)^~~~/m, 1]
    Dir.mktmpdir do |directory|
      path = File.join(directory, "spheres.rb")
      File.write(path, source)
      image = Glaze::Runners::CPU.new(Glaze.load_file(path)).render(width: 160, height: 90, time: 1.0)

      expect(image[80, 10].sum).to be < 300
      expect(image[80, 80].sum).to be > 500
    end
  end

  it "uses every functions and helpers block" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "helpers.rb")
      File.write(path, <<~SHADER)
        Glaze.shader(:several_helpers) do
          functions { define :half, returns: :float, params: { x: :float } }
          functions { define :fifth, returns: :float, params: { x: :float } }
          helpers do
            def half(x)
              x * 0.5
            end
          end
          helpers do
            def fifth(x)
              half(x) * 0.4
            end
          end
          fragment do |_frag_coord, _resolution, _u|
            vec3(half(1.2), fifth(1.0), 0.0)
          end
        end
      SHADER
      image = Glaze::Runners::CPU.new(Glaze.load_file(path)).render(width: 1, height: 1)

      expect(image[0, 0]).to eq([153, 51, 0, 255])
    end
  end

  it "exports runnable WebGPU setup with the WGSL fragment" do
    path = File.expand_path("../examples/gradient.rb", __dir__)
    output = File.join(Dir.tmpdir, "glaze-gradient.html")
    Glaze.export_webgpu(Glaze.load_file(path), output)
    html = File.read(output)
    expect(html).to include("createComputePipeline", "texture_storage_2d", "requestAnimationFrame")
    # The gradient reads no uniforms, which an automatic bind group layout would leave out.
    expect(html).to include("layout: computeLayout")
  end

  it "runs two frames through rbgl's file backend" do
    path = File.expand_path("../examples/gradient.rb", __dir__)
    Dir.mktmpdir do |dir|
      Glaze.run_file(path, width: 2, height: 2, backend: :file, frames: 2, output_dir: dir)
      expect(Dir[File.join(dir, "*.ppm")].length).to eq(2)
      expect(File.read(File.join(dir, "frame_00000.ppm"))).to start_with("P3\n2 2\n255\n")
    end
  end

  it "records PNG frames in order and reports a frame that cannot be written" do
    source = "Glaze.shader(:clock) { fragment { |_p, _r, u| vec3((u.frame * 4.0 + 0.5) / 255.0) } }\n"
    Dir.mktmpdir do |directory|
      Dir.chdir(directory) do
        File.write("clock.rb", source)
        arguments = ["record", "clock.rb", "--size", "1x1", "--fps", "40", "-o", "frames"]
        _stdout, stderr, status = glaze(*arguments)
        expect(status).to be_success, stderr
        reds = Dir["frames/*.png"].sort.map { |path| Tessel.read(path)[0, 0].first }
        expect(reds).to eq(Array.new(40) { |frame| frame * 4 })

        FileUtils.rm("frames/frame_00007.png")
        FileUtils.mkdir("frames/frame_00007.png")
        _stdout, stderr, status = glaze(*arguments)
        expect(status.exitstatus).to eq(1)
        expect(stderr).to match(/\Aglaze: .*frame_00007.png\n\z/)
      end
    end
  end

  describe "encoding a GIF in several processes" do
    require "flipbook"

    around do |example|
      Dir.mktmpdir { |directory| Dir.chdir(directory) { example.run } }
    end

    def frame_image(frame)
      Tessel::Image.new(8, 4, fill: [40, 60, 90, 255]).tap do |image|
        8.times { |x| image[x, frame % 4] = [x * 30, frame * 5, 200, 255] unless frame % 6 == 5 }
      end
    end

    it "writes the same file as a single writer" do
      skip "no fork" unless Process.respond_to?(:fork)
      [[1, 30], [2, 30], [47, 30], [47, 7]].each do |frame_count, fps|
        Flipbook::GIF::Writer.open("single.gif", width: 8, height: 4, loop: true, palette: :per_frame) do |writer|
          frame_count.times { |frame| writer.add(frame_image(frame), delay: Rational(1, fps)) }
        end
        [1, 3, 50].each do |processes|
          Glaze::Export::GIF.write("several.gif", width: 8, height: 4, fps: fps, frame_count: frame_count, processes: processes) { |frame| frame_image(frame) }
          expect(File.binread("several.gif")).to eq(File.binread("single.gif")), "#{frame_count} frames, #{fps} fps, #{processes} processes"
        end
      end
    end

    it "writes long recordings of slow frames and warns once about frames that are too short" do
      skip "no fork" unless Process.respond_to?(:fork)
      write = ->(fps, processes) { Glaze::Export::GIF.write("#{processes}.gif", width: 8, height: 4, fps:, frame_count: 33, processes:) { |frame| frame_image(frame) } }
      [1, 2].each { |processes| write.call(1/50r, processes) }
      expect(File.binread("2.gif")).to eq(File.binread("1.gif"))
      warnings = [1, 2].map do |processes|
        reader, writer = IO.pipe
        original = $stderr.dup
        $stderr.reopen(writer)
        write.call(100, processes)
        $stderr.reopen(original)
        writer.close
        reader.read
      end
      expect(warnings.last).to eq(warnings.first)
    end

    it "keeps the previous file and leaves nothing behind when a frame fails" do
      File.write("movie.gif", "previous")
      write = lambda do |bad_frame|
        Glaze::Export::GIF.write("movie.gif", width: 8, height: 4, fps: 30, frame_count: 20, processes: 2) { |frame| frame == 15 ? bad_frame.call : frame_image(frame) }
      end

      expect { write.call(-> { raise "no frame" }) }.to raise_error("no frame")
      if Process.respond_to?(:fork)
        expect { expect { write.call(-> { Tessel::Image.new(1, 1) }) }.to raise_error(Glaze::Error, /encodes the GIF/) }
          .to output(/dimensions/).to_stderr_from_any_process
      end
      expect(Dir.children(".")).to eq(["movie.gif"])
      expect(File.read("movie.gif")).to eq("previous")
      expect { Process.wait }.to raise_error(Errno::ECHILD)
    end
  end

  it "records shader frames as GIF or APNG when requested" do
    root = File.expand_path("..", __dir__)
    shader = File.join(root, "examples", "gradient.rb")
    Dir.mktmpdir do |directory|
      [["--gif", "record.gif"], ["--apng", "record.apng"], ["--apng", "record.png"], [nil, "named.GIF"], [nil, "named.apng"]].then do |cases|
        at_once(cases) do |flag, name|
          output = File.join(directory, name)
          [output, *glaze("record", shader, *flag, "--seconds", "0.2", "--fps", "10", "--size", "4x3", "-o", output)]
        end
      end.each do |output, stdout, stderr, status|
        expect(status.success?).to be(true), stderr
        expect(stdout).to eq("#{output}\n")
        if output.downcase.end_with?(".gif")
          expect(Flipbook.read(output).length).to eq(2)
        else
          expect(File.binread(output)).to include("acTL")
        end
      end
    end
  end

  describe "the command line" do
    around do |example|
      Dir.mktmpdir { |directory| Dir.chdir(directory) { example.run } }
    end

    it "does not overwrite an existing shader when creating one" do
      FileUtils.mkdir_p("shaders")
      File.write("shaders/existing.rb", "my shader\n")

      _stdout, stderr, status = glaze("new", "existing")

      expect(status.success?).to be(false)
      expect(stderr).to include("shaders/existing.rb")
      expect(File.read("shaders/existing.rb")).to eq("my shader\n")
    end

    it "copies an example that draws under its new name" do
      skip "uniforms in helpers need rlsl newer than 1.0.1" unless RLSL::UniformTypes.compiled_types.include?(:sampler2D)

      at_once(%w[gradient life plasma scene trails]) { |example| [example, *glaze("new", "my_#{example}", "--from", example)] }.each do |example, stdout, stderr, status|
        expect([stdout, stderr, status.success?]).to eq(["shaders/my_#{example}.rb\n", "", true])
        expect(Glaze.load_file("shaders/my_#{example}.rb").name).to eq(:"my_#{example}")
      end
      expect { Glaze.capture("shaders/my_scene.rb", "scene.png") }.to raise_error(Glaze::Error, 'capture needs a shader from Glaze.shader or Glaze.load_file, got "shaders/my_scene.rb"')
      Glaze.capture(Glaze.load_file("shaders/my_scene.rb"), "scene.png", size: [16, 9])
      image = Tessel.read("scene.png")
      expect(image[8, 4]).not_to eq(image[8, 0])

      _stdout, stderr, status = glaze("new", "other", "--from", "textured")
      expect([stderr, status.success?]).to eq(["glaze: no example named textured; use gradient, life, plasma, scene, trails\n", false])
      expect(File.exist?("shaders/other.rb")).to be(false)
    end

    it "describes its commands and their options" do
      ["help", "--help"].each do |argument|
        stdout, _stderr, status = glaze(argument)
        expect(status.success?).to be(true)
        expect(stdout).to include("glaze shot FILE", "glaze record FILE")
      end
      expect(glaze("--version").first).to eq("#{Glaze::VERSION}\n")
      expect(glaze("shot", "--help").first).to include("--time SECONDS", "--size SIZE")
      _stdout, stderr, status = glaze("shoot")
      expect(stderr).to include("unknown command: shoot", "glaze shot FILE")
      expect(status.success?).to be(false)
    end

    it "accepts options before the shader file" do
      File.write("red.rb", "Glaze.shader(:red) { fragment { |_p, _r, _u| vec3(1.0, 0.0, 0.0) } }\n")

      _stdout, stderr, status = glaze("shot", "--size", "2x1", "red.rb")

      expect(status.success?).to be(true), stderr
      expect(Tessel.read("shot.png")[1, 0]).to eq([255, 0, 0, 255])
    end

    it "reports mistakes on one line that names the file and line" do
      File.write("unknown.rb", "Glaze.shader(:unknown) do\n  fragment do |p, _r, _u|\n    wiggle(p)\n  end\nend\n")
      File.write("ruby_error.rb", "Glaze.shader(:ruby_error) do\n  frogment { 1 }\nend\n")
      File.write("ranged.rb", "Glaze.shader(:ranged) do\n  params { float :speed, default: 1.0, range: 0.0..4.0 }\n  fragment { |_p, _r, u| vec3(u.speed) }\nend\n")
      File.write("undeclared.rb", "Glaze.shader(:undeclared) do\n  functions { define :wave }\n  fragment { |_p, _r, _u| vec3(1.0) }\nend\n")
      {
        ["shot"] => "shader file is required",
        ["export"] => "shader file is required",
        ["shot", "missing.rb"] => "missing.rb: No such file",
        ["shot", "unknown.rb", "--size", "640"] => "--size expected WIDTHxHEIGHT",
        ["shot", "ranged.rb", "--set", "speed=9"] => "speed: uniform value 9 is outside its range 0.0..4.0\n",
        ["shot", "ranged.rb", "--set", "speed=null"] => "--set expected a number",
        ["shot", "ranged.rb", "--time", "1e400"] => "--time must be finite",
        ["record", "ranged.rb", "--seconds", "1e400"] => "fps and seconds must be positive",
        ["record", "unknown.rb", "--size", "0x10"] => "--size expected WIDTHxHEIGHT",
        ["shot", "unknown.rb", "--bogus"] => "invalid option: --bogus",
        ["shot", "unknown.rb"] => /Unknown shader function wiggle at .*unknown\.rb:3:\d+$/,
        ["shot", "undeclared.rb"] => /undeclared\.rb:2: missing keyword: :returns/,
        ["run", "ruby_error.rb"] => /\Aglaze: ruby_error\.rb:2: undefined method 'frogment'|\Aglaze: ruby_error\.rb:2: undefined method `frogment'/
      }.then { |cases| at_once(cases) { |arguments, message| [message, *glaze(*arguments)] } }.each do |message, _stdout, stderr, status|
        expect(status.exitstatus).to eq(1)
        expect(stderr).to match(message).and match(/\Aglaze: .*\n\z/)
      end
    end
  end

  it "names a file with a syntax error once" do
    Dir.mktmpdir do |directory|
      path = File.join(File.realpath(directory), "unclosed.rb")
      File.write(path, "Glaze.shader(:unclosed) do\n  fragment { vec3(1.0 }\nend\n")

      Dir.chdir(directory) do
        expect { Glaze.load_file("unclosed.rb") }.to raise_error(Glaze::Error) { |error|
          expect(error.message).to match(/\Aunclosed\.rb:2: /)
          expect(error.message).not_to include(directory)
        }
      end
    end
  end

  it "accepts the :ruby mode of RLSL for fragments and helpers, and no other" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "modes.rb")
      File.write(path, <<~SHADER)
        Glaze.shader(:modes) do
          functions { define :half, returns: :float, params: { x: :float } }
          helpers(:ruby) do
            def half(x)
              x * 0.4
            end
          end
          fragment(:ruby) { |_p, _r, _u| vec3(half(1.0), half(0.5), 0.0) }
        end
      SHADER
      output = File.join(directory, "modes.png")
      Glaze.capture(Glaze.load_file(path), output, size: [1, 1])
      expect(Tessel.read(output)[0, 0]).to eq([102, 51, 0, 255])

      File.write(path, "Glaze.shader(:modes) { fragment(:c) { 'return vec3_new(1, 0, 0);' } }\n")
      expect { Glaze.load_file(path) }.to raise_error(Glaze::Error, /modes\.rb:1: fragment must be written in Ruby/)
    end
  end

  it "keeps the shader while an editor has emptied the file" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "shader.rb")
      File.write(path, "Glaze.shader(:a) {}")
      watcher = Glaze::Watcher.new(path)
      expect(watcher.changed?).to be(true)
      File.write(path, "")
      expect(watcher.changed?).to be(false)
      File.write(path, "Glaze.shader(:b) {}")
      expect(watcher.changed?).to be(true)
    end
  end

  describe "parameter values from the command line" do
    let(:shader) do
      <<~SHADER
        Glaze.shader(:settable) do
          params do
            float :gain, default: 0.0, range: 0.0..1.0
            vec2 :offset
          end
          fragment { |_p, _r, u| vec3(u.gain, u.offset.x, u.offset.y) }
        end
      SHADER
    end

    around do |example|
      Dir.mktmpdir { |directory| Dir.chdir(directory) { example.run } }
    end

    before { File.write("settable.rb", shader) }

    it "applies them to screenshots and restores them from the PNG" do
      _stdout, stderr, status = glaze("shot", "settable.rb", "--set", "gain=0.4", "--set", "offset=0.2,0.6", "--size", "1x1", "-o", "shot.png")
      expect(status.success?).to be(true), stderr
      expect(Tessel.read("shot.png")[0, 0]).to eq([102, 51, 153, 255])

      # A one-pixel frame is covered by the parameter display, so sample a row below it.
      _stdout, stderr, status = glaze("run", "--from-png", "shot.png", "--set", "gain=0.8", "--backend", "file", "--size", "1x30")
      expect(status.success?).to be(true), stderr
      expect(File.read("frame_00000.ppm").split.last(3)).to eq(%w[204 51 153])
    end

    it "finds the textures of a screenshot again" do
      require "rlsl"
      skip "texture params need rlsl newer than 1.0.1" unless RLSL::UniformTypes.compiled_types.include?(:sampler2D)
      FileUtils.mkdir_p("shaders")
      Tessel::Image.new(1, 1, fill: [204, 51, 153, 255]).write("shaders/color.png")
      File.write("shaders/textured.rb", <<~SHADER)
        Glaze.shader(:textured) do
          params { texture :color, file: "color.png" }
          fragment { |point, resolution, u| texture(u.color, point / resolution).rgb }
        end
      SHADER
      _stdout, stderr, status = glaze("shot", File.expand_path("shaders/textured.rb"), "--size", "1x1", "-o", "shot.png")
      expect(status.success?).to be(true), stderr
      expect(Tessel.read("shot.png").metadata["glaze:directory"]).to eq("shaders")

      _stdout, stderr, status = glaze("run", "--from-png", "shot.png", "--renderer", "cpu", "--backend", "file", "--size", "1x1")
      expect(status.success?).to be(true), stderr
      expect(File.read("frame_00000.ppm").split.last(3)).to eq(%w[204 51 153])
    end

    it "applies them to recorded frames and WebGPU exports" do
      _stdout, stderr, status = glaze("record", "settable.rb", "--set", "gain=0.4", "--seconds", "0.1", "--fps", "10", "--size", "1x1", "-o", "frames")
      expect(status.success?).to be(true), stderr
      expect(Tessel.read("frames/frame_00000.png")[0, 0]).to eq([102, 0, 0, 255])

      _stdout, stderr, status = glaze("export", "settable.rb", "settable.html", "--set", "gain=0.4")
      expect(status.success?).to be(true), stderr
      exported = JSON.parse(File.read("settable.html")[/const params = (\[.*\]);$/, 1])
      expect(exported.to_h { |param| param.values_at("name", "default") }).to eq("gain" => 0.4, "offset" => [0.0, 0.0])

      page, stderr, status = glaze("export", "settable.rb", "-", "--set", "gain=0.4")
      expect([page, stderr, status.success?]).to eq([File.read("settable.html"), "", true])
    end

    it "changes them during a recording" do
      _stdout, stderr, status = glaze("record", "settable.rb", "--sweep", "gain=0..1..0.5", "--sweep", "offset=0.2,1..1,0.2", "--set", "gain=0.3", "--fps", "5", "--size", "1x1")
      expect(status.success?).to be(true), stderr
      recorded = Dir["frames/*.png"].sort.map { |path| Tessel.read(path) }
      expect(recorded.map { |image| image[0, 0].first(3) }).to eq([[0, 51, 255], [127, 102, 204], [255, 153, 153], [191, 204, 102], [127, 255, 51]])
      expect(JSON.parse(recorded[2].metadata["glaze:uniforms"])["gain"]).to eq(1.0)

      ["gain=0", "gain", "gain=0..2", "gain=0..", "gain=0...1", "gain=0..1,1", "missing=0..1"].then { |sweeps| at_once(sweeps) { |sweep| [sweep, *glaze("record", "settable.rb", "--sweep", sweep, "-o", "rejected")] } }.each do |sweep, _stdout, stderr, status|
        expect(status.success?).to be(false), sweep
        expect(stderr).to match(/\Aglaze: .*\n\z/)
        expect(File.exist?("rejected")).to be(false)
      end
    end

    it "keeps int parameters whole and does not change conditions during a recording" do
      definition = Glaze::Definition.new(:whole)
      definition.params do
        int :count, default: 1, range: 1...5
        bool :on
      end

      sweep = Glaze::Sweep.new(definition, "count" => [1, 4])
      expect([0.0, 0.5, 1.0].map { |position| sweep.at(position) }).to eq([{ count: 1 }, { count: 3 }, { count: 4 }])
      expect(Glaze::Sweep.new(definition, {}).at(0.5)).to eq({})
      expect { Glaze::Sweep.new(definition, "on" => [false, true]) }.to raise_error(ArgumentError, "on: only numbers can change during a recording")
    end

    it "rejects values that do not fit the declaration" do
      at_once(%w[gain=2 gain=fast gain missing=1 offset=1]) { |assignment| [assignment, *glaze("shot", "settable.rb", "--set", assignment, "--size", "1x1")] }.each do |assignment, _stdout, stderr, status|
        expect(status.success?).to be(false), assignment
        expect(stderr).to match(/\Aglaze: .*\n\z/)
        expect(File.exist?("shot.png")).to be(false)
      end
    end
  end

  it "prepares Metal shaders before use and passes frame uniforms" do
    definition = Glaze::Definition.new(:metal_test)
    definition.params { float :gain, default: 0.5 }
    shader = double("Metal shader")
    allow(definition).to receive(:rlsl_builder).and_return(double(build_metal_shader: shader))
    expect(shader).to receive(:prepare).with(:handle)
    runner = Glaze::Runners::Metal.new(definition, :handle)
    expect(shader).to receive(:render_metal).with(:handle, 2, 3, hash_including(time: 1.0, frame: 4, gain: 0.5), textures: {})
    runner.render(width: 2, height: 3, time: 1.0, frame: 4)
  end

  it "ignores nonnumeric parameter adjustments" do
    definition = Glaze::Definition.new(:controls)
    definition.params { bool :enabled, default: true }
    state = Glaze::ParamState.new(definition)
    state.adjust(1)
    expect(state.values[:enabled]).to be(true)
  end

  it "builds a Twiddle panel from numeric ranges" do
    definition = Glaze::Definition.new(:panel)
    definition.params { float :gain, default: 0.0, range: 0.0..10.0 }
    values = { gain: 0.0 }
    panel = Glaze::Runners::ParamPanel.new(definition)
    panel.render(Tessel::Image.new(300, 200), events: [{ type: :mouse_press, x: 100, y: 40 }], values: values)

    expect(values[:gain]).to be_between(0.0, 10.0)
    expect(values[:gain]).to be > 0.0
  end

  describe "color params" do
    let(:definition) do
      Glaze::Definition.new(:tinted).tap do |definition|
        definition.params { color :tint, default: "#ff8800" }
        definition.fragment { |_p, _r, u| u.tint }
      end
    end

    it "are vec3 uniforms that take hex codes" do
      expect(definition.param(:tint).type).to eq(:vec3)
      expect(Glaze::Runners::CPU.new(definition).render(width: 1, height: 1)[0, 0]).to eq([255, 136, 0, 255])
      expect(definition.param_values("tint" => "#08f")).to eq(tint: [0.0, 136 / 255.0, 1.0])
      expect(definition.param_values(tint: [0.5, 0, 1])).to eq(tint: [0.5, 0, 1])
      expect(Glaze::Sweep.new(definition, "tint" => ["#000", "#fff"]).at(0.5)).to eq(tint: [0.5, 0.5, 0.5])
    end

    it "reject other text" do
      ["red", "#ff88", "ff8800", "#ff8800\n", ""].each do |text|
        expect { definition.param_values("tint" => text) }.to raise_error(ArgumentError, /tint: color must be a hex code such as "#ff8800"/)
        expect { Glaze::ParamsContext.new.color(:tint, default: text) }.to raise_error(ArgumentError, /hex code/)
      end
      expect { Glaze::ParamsContext.new.color(:tint, default: [1.0]) }.to raise_error(ArgumentError, /wrong length/)
    end

    it "have sliders in the panel, which keeps an untouched color exactly" do
      panel = Glaze::Runners::ParamPanel.new(definition)
      values = { tint: [0.123456, 0.5, 0.0] }
      image = Tessel::Image.new(400, 200)
      panel.render(image, events: [], values: values)
      expect(values[:tint]).to eq([0.123456, 0.5, 0.0])

      panel.render(image, events: [{ type: :mouse_press, x: 100, y: 40 }], values: values)
      expect(values[:tint]).not_to eq([0.123456, 0.5, 0.0])
      expect(values[:tint]).to all(be_between(0.0, 1.0))
    end

    it "are marked for the color picker of WebGPU pages" do
      Dir.mktmpdir do |directory|
        html = File.read(Glaze.export_webgpu(definition, File.join(directory, "tinted.html"), params: { tint: "#fff" }))
        expect(JSON.parse(html[/const params = (\[.*\]);$/, 1])).to match([a_hash_including("name" => "tint", "type" => "vec3", "color" => true, "default" => [1.0, 1.0, 1.0])])
      end
    end

    it "can be set from the command line" do
      Dir.mktmpdir do |directory|
        path = File.join(directory, "tinted.rb")
        File.write(path, "Glaze.shader(:tinted) do\n  params { color :tint }\n  fragment { |_p, _r, u| u.tint }\nend\n")
        output = File.join(directory, "tinted.png")
        _stdout, stderr, status = glaze("shot", path, "--set", "tint=#ff8800", "--size", "1x1", "-o", output)
        expect(status.success?).to be(true), stderr
        expect(Tessel.read(output)[0, 0]).to eq([255, 136, 0, 255])
      end
    end
  end

  it "compiles a fragment without block parameters" do
    definition = Glaze::Definition.new(:plain)
    definition.fragment { vec3(1.0, 0.0, 0.4) }

    expect(Glaze::Runners::CPU.new(definition).render(width: 1, height: 1)[0, 0]).to eq([255, 0, 102, 255])
    expect(definition.rlsl_builder.build_wgsl_shader).to include("vec3<f32>(1.0, 0.0, 0.4)")
  end

  it "validates uniform declarations and honors exclusive ranges" do
    context = Glaze::ParamsContext.new
    expect { context.float(:value, range: 1.0..4.0) }.to raise_error(ArgumentError, /default 0.0 is outside its range 1.0..4.0; set default:/)
    expect { context.float(:value, default: 2, range: 0.0...1.0) }.to raise_error(ArgumentError, /outside/)
    expect { context.int(:value, default: 1, step: 0.5) }.to raise_error(TypeError, /step/)
    expect { context.bool(:value, default: 1) }.to raise_error(TypeError, /default/)

    definition = Glaze::Definition.new(:exclusive)
    definition.params { int :value, default: 0, range: 0...2 }
    state = Glaze::ParamState.new(definition)
    state.adjust(10)
    expect(state.values[:value]).to eq(1)
  end

  it "keeps adjusted values inside the declared range" do
    [[:float, 3.0, 0.0...4.0], [:int, 1, 0..2.5], [:int, 1, 0...2.5]].each do |type, default, range|
      definition = Glaze::Definition.new(:bounded)
      definition.params { public_send(type, :value, default: default, range: range) }
      state = Glaze::ParamState.new(definition)
      state.adjust(1000)

      expect(range).to cover(state.values[:value])
      expect(state.values[:value]).to be > default
    end
  end

  it "rejects non-finite uniform defaults" do
    context = Glaze::ParamsContext.new
    [Float::INFINITY, -Float::INFINITY, Float::NAN].each do |value|
      expect { context.float(:gain, default: value) }.to raise_error(ArgumentError, /finite/)
      expect { context.vec2(:offset, default: [0.0, value]) }.to raise_error(ArgumentError, /finite/)
    end
  end

  it "does not reload a watcher for comment or whitespace changes" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "shader.rb")
      File.write(path, "Glaze.shader(:x) { fragment { 1.0 } }\n")
      watcher = Glaze::Watcher.new(path)
      expect(watcher.changed?).to be(true)
      expect(watcher.changed?).to be(false)
      File.write(path, "# comment\nGlaze.shader(:x) {\n  fragment { 1.0 }\n}\n")
      expect(watcher.changed?).to be(false)
      File.write(path, "Glaze.shader(:x) { fragment { 0.5 } }\n")
      expect(watcher.changed?).to be(true)
    end
  end

  it "reloads when joining two lines turns them into one expression" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "shader.rb")
      File.write(path, "Glaze.shader(:x) do\n  fragment do |p, r, u|\n    v = p.x\n    - r.x\n    vec3(v, v, v)\n  end\nend\n")
      watcher = Glaze::Watcher.new(path)
      watcher.changed?
      File.write(path, File.read(path).sub("p.x\n    - r.x", "p.x - r.x"))

      expect(watcher.changed?).to be(true)
    end
  end

  it "detects a second save that keeps the size and modification time" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "shader.rb")
      watcher = Glaze::Watcher.new(path)
      saved_at = Time.now
      changes = %w[0.1 0.2 0.3].map do |value|
        File.write(path, "Glaze.shader(:x) { fragment { #{value} } }\n")
        File.utime(saved_at, saved_at, path)
        watcher.changed?
      end

      expect(changes).to eq([true, true, true])
    end
  end

  it "keeps running when a backend reports an unmapped numeric key" do
    require "rbgl"
    window = double("window")
    allow(RBGL::GUI::Window).to receive(:new).and_return(window)
    allow(window).to receive(:metal_available?).and_return(false)
    allow(window).to receive(:should_close?).and_return(false, true)
    allow(window).to receive(:poll_events_raw).and_return([{ type: :key_press, key: 999 }])
    allow(window).to receive(:close)
    expect(window).to receive(:set_pixels).once
    Glaze.run_file(File.expand_path("../examples/gradient.rb", __dir__), width: 2, height: 2, backend: :file)
  end

  it "can force the CPU renderer without changing the window backend" do
    require "rbgl"
    window = double("window")
    expect(RBGL::GUI::Window).to receive(:new).with(hash_including(backend: :auto)).and_return(window)
    allow(window).to receive(:metal_available?).and_return(true)
    allow(window).to receive(:should_close?).and_return(false, true)
    allow(window).to receive(:poll_events_raw).and_return([])
    allow(window).to receive(:set_pixels)
    allow(window).to receive(:close)

    Glaze.run_file(File.expand_path("../examples/gradient.rb", __dir__), width: 2, height: 2, backend: :cpu)
  end

  it "saves the running shader and source when s is pressed" do
    require "rbgl"
    path = File.expand_path("../examples/gradient.rb", __dir__)
    window = double("window")
    allow(RBGL::GUI::Window).to receive(:new).and_return(window)
    allow(window).to receive(:metal_available?).and_return(false)
    allow(window).to receive(:should_close?).and_return(false, true)
    allow(window).to receive(:poll_events_raw).and_return([{ type: :key_press, key: :s, char: "s" }])
    allow(window).to receive(:set_pixels)
    allow(window).to receive(:close)

    Dir.mktmpdir do |directory|
      Dir.chdir(directory) do
        Glaze.run_file(path, width: 2, height: 2, backend: :file)
        shot = Dir["shots/*.png"].fetch(0)
        expect(Tessel.read(shot).metadata["glaze:source"]).to eq(File.read(path))
      end
    end
  end

  it "loads a photo upright as a texture" do
    skip "needs Tessel 0.4" unless Tessel::Image.method_defined?(:upright)

    Dir.mktmpdir do |directory|
      # A red and a blue pixel side by side, which the Exif data turns by 90 degrees.
      png = Tessel::PNG.encode(Tessel::Image.from_rgba(2, 1, [255, 0, 0, 255, 0, 0, 255, 255].pack("C*")))
      exif = "MM\0*".b + [8, 1, 0x112, 3, 1, 6, 0].pack("NnnnNnn")
      chunk = [exif.bytesize].pack("N") + "eXIf" + exif + [Zlib.crc32("eXIf".b + exif)].pack("N")
      path = File.join(directory, "photo.png")
      File.binwrite(path, png.byteslice(0, 33) + chunk + png.byteslice(33..))
      shader = File.join(directory, "photo.rb")
      File.write(shader, "Glaze.shader(:photo) { params { texture :photo, file: 'photo.png' }; fragment { |p, r, u| vec3(0.0) } }\n")

      photo = Glaze.load_file(shader).texture_images.values.first
      expect([photo.width, photo.height, photo[0, 0]]).to eq([1, 2, [255, 0, 0, 255]])
    end
  end

  it "loads a texture again when its file is saved, and keeps the last good one" do
    skip "texture params need rlsl newer than 1.0.1" unless RLSL::UniformTypes.compiled_types.include?(:sampler2D)

    Dir.mktmpdir do |directory|
      path = File.join(directory, "textured.rb")
      File.write(path, "Glaze.shader(:textured) { params { texture :paper, file: 'paper.png' }; fragment { |p, r, u| texture(u.paper, p / r).rgb } }\n")
      paper = File.join(directory, "paper.png")
      time = Time.now - 100
      save = lambda do |&write|
        write.call
        File.utime(time += 1, time, paper)
      end
      paint = ->(color) { -> { save.call { Tessel::Image.new(1, 1, fill: color).write(paper) } } }
      paint.call("#ff0000").call

      frames = nil
      expect { frames = run_session(path, [{ type: :key_press, key: :h }], paint.call("#00ff00"), -> { save.call { File.write(paper, "half") } }, [], paint.call("#0000ff"), []) }
        .to output(/\Areloaded .*\nreload failed: unknown image format\nreloaded .*\n\z/).to_stderr
      expect(frames.map { |bytes| bytes.unpack1("H6") }).to eq(%w[ff0000 00ff00 00ff00 00ff00 0000ff 0000ff])
    end
  end

  it "stops the time with the space key until it is pressed again" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "clock.rb")
      File.write(path, "Glaze.shader(:clock) { fragment { |_p, _r, u| vec3(fract(u.time * 5.0)) } }\n")
      space = [{ type: :key_press, key: :space }]
      wait = -> { sleep 0.02 }
      frames = run_session(path, [{ type: :key_press, key: :h }], wait, space, wait, wait, space, wait)
      expect(frames[0]).not_to eq(frames[1])
      expect(frames[2..4].uniq.length).to eq(1)
      expect(frames[6]).not_to eq(frames[4])
    end
  end

  it "keeps rendering the last good shader when a reload cannot require a library" do
    source = "Glaze.shader(:solid) do\n  fragment { |_p, _r, _u| vec3(0.2, 0.4, 0.6) }\nend\n"
    Dir.mktmpdir do |directory|
      path = File.join(directory, "solid.rb")
      File.write(path, source)
      frames = nil
      break_shader = -> { File.write(path, "require 'glaze_missing_library'\n#{source}") }

      expect { frames = run_session(path, [], break_shader, []) }.to output(/reload failed: .*glaze_missing_library/).to_stderr
      expect(frames.length).to eq(3)
    end
  end

  it "shows the whole message of a failed reload with the path as it was given" do
    require "glyphic"
    source = "Glaze.shader(:solid) do\n  fragment { |_p, _r, _u| vec3(0.2, 0.4, 0.6) }\nend\n"
    Dir.mktmpdir do |directory|
      Dir.chdir(directory) do
        File.write("solid.rb", source)
        texts = []
        allow(Glyphic.default).to receive(:draw) { |_image, _x, _y, text, **| texts << text }
        break_shader = -> { File.write("solid.rb", source.sub("0.4", "an_unknown_and_quite_long_name")) }
        frames = nil

        expect { frames = run_session("solid.rb", [], break_shader, width: 120, height: 200) }
          .to output(/^reload failed: Unknown shader function an_unknown_and_quite_long_name.* at solid\.rb:2:\d+$/).to_stderr
        lines = texts.last.lines(chomp: true)
        expect(lines.map(&:length).max).to be <= 20
        expect(lines.map(&:strip).join(" ")).to include("reload failed: Unknown shader").and match(/solid\.rb:2:\d+\z/)
        # The box behind the text covers all of its lines, and the shader is visible below.
        rows = frames.last.unpack("C*").each_slice(4).each_slice(120).map(&:first)
        covered = rows.index([51, 102, 153, 255])
        expect(covered).to be > (lines.length - 1) * Glyphic.default.line_height
      end
    end
  end

  it "keeps tuned parameters across reloads until their default is edited" do
    source = <<~SHADER
      Glaze.shader(:tuned) do
        params do
          float :a, default: 0.2, step: 0.2
          float :b, default: 0.2, step: 0.4
        end
        fragment { |_p, _r, u| vec3(u.a, u.b, 0.0) }
      end
    SHADER
    Dir.mktmpdir do |directory|
      path = File.join(directory, "tuned.rb")
      File.write(path, source)
      press = ->(key) { [{ type: :key_press, key: key }] }
      hide_hud = press.call(:h)
      edit_fragment = -> { File.write(path, source.sub("u.b, 0.0", "u.b, 1.0")) }
      edit_default = -> { File.write(path, source.sub("u.b, 0.0", "u.b, 1.0").sub("a, default: 0.2", "a, default: 1.0")) }
      frames = nil

      expect do
        frames = run_session(path, hide_hud + press.call(:right) + press.call(:down) + press.call(:right), edit_fragment, press.call(:right), edit_default)
      end.to output.to_stderr
      expect(frames.map { |frame| frame.unpack("C3") }).to eq([[102, 153, 0], [102, 153, 255], [102, 255, 255], [255, 255, 255]])
    end
  end

  it "prints the selected parameter when the Metal renderer owns the window" do
    require "rbgl"
    window = double("window", metal_available?: true, native_handle: :handle, close: nil)
    allow(RBGL::GUI::Window).to receive(:new).and_return(window)
    press = ->(key) { [{ type: :key_press, key: key }] }
    steps = [[], press.call(:right), press.call(:right), [], press.call(:h) + press.call(:right)]
    allow(window).to receive(:should_close?) { steps.empty? }
    allow(window).to receive(:poll_events_raw) { steps.shift }
    allow(Glaze::Runners::Metal).to receive(:new) { |definition, _handle| double(definition: definition, render: nil) }

    expect do
      Glaze.run_file(File.expand_path("../examples/plasma.rb", __dir__), width: 2, height: 2, fps: 1000)
    end.to output("speed: 1.0\nspeed: 1.1\nspeed: 1.2\n").to_stderr
  end

  it "renders the parameter panel on the CPU even when Metal is available" do
    require "rbgl"
    window = double("window", metal_available?: true, close: nil, poll_events_raw: [])
    allow(RBGL::GUI::Window).to receive(:new).and_return(window)
    allow(window).to receive(:should_close?).and_return(false, true)
    frames = []
    allow(window).to receive(:set_pixels) { |bytes| frames << bytes }
    path = File.expand_path("../examples/plasma.rb", __dir__)
    options = { width: 200, height: 120, params: { speed: 0.0 } }

    Glaze.run_file(path, panel: true, **options)
    allow(window).to receive(:should_close?).and_return(false, true)
    Glaze.run_file(path, renderer: :cpu, **options)

    expect(frames.length).to eq(2)
    expect(frames.first).not_to eq(frames.last)
    expect { Glaze.run_file(path, panel: true, renderer: :metal, **options) }.to raise_error(ArgumentError, /panel requires the CPU renderer/)
  end

  it "loads a relative shader file named like a Ruby library" do
    Dir.mktmpdir do |directory|
      Dir.chdir(directory) do
        File.write("logger.rb", "Glaze.shader(:from_shader_file) { fragment { 1.0 } }\n")

        expect(Glaze.load_file("logger.rb").name).to eq(:from_shader_file)
      end
    end
  end

  it "counts frames in a window from 0, also after r is pressed" do
    Dir.mktmpdir do |directory|
      Dir.chdir(directory) do
        File.write("count.rb", "Glaze.shader(:count) { fragment { |_p, _r, u| vec3((u.frame * 4.0 + 0.5) / 255.0) } }\n")
        frames = run_session("count.rb", [], [], [{ type: :key_press, key: :r }], [])

        expect(frames.map { |frame| frame.unpack1("C") }).to eq([0, 4, 0, 4])
      end
    end
  end

  it "saves the displayed frame when s is pressed" do
    Dir.mktmpdir do |directory|
      Dir.chdir(directory) do
        File.write("mouse.rb", <<~SHADER)
          Glaze.shader(:mouse) do
            fragment { |_p, _r, u| vec3(u.mouse.x * 0.4, u.frame * 0.2, 0.0) }
          end
        SHADER
        frames = run_session("mouse.rb", [{ type: :mouse_move, x: 1, y: 0 }], [{ type: :key_press, key: :s }])

        expect(frames.last.unpack("C4")).to eq([102, 51, 0, 255])
        expect(Tessel.read(Dir["shots/*.png"].fetch(0)).bytes).to eq(frames.last)
      end
    end
  end

  it "keeps running when a screenshot cannot be saved" do
    path = File.expand_path("../examples/gradient.rb", __dir__)
    Dir.mktmpdir do |directory|
      Dir.chdir(directory) do
        File.write("shots", "not a directory")
        frames = nil

        expect { frames = run_session(path, [{ type: :key_press, key: :s }], []) }.to output(/screenshot failed/).to_stderr
        expect(frames.length).to eq(2)
      end
    end
  end

  it "loads texture params relative to the shader and releases them after Metal use" do
    metaco = stub_metaco
    Dir.mktmpdir do |directory|
      image = Tessel::Image.new(1, 1, fill: [255, 0, 0, 255])
      image.write(File.join(directory, "noise.png"))
      definition = Glaze::Definition.new(:textured)
      definition.params { texture :noise, file: "noise.png" }
      definition.instance_variable_set(:@file, File.join(directory, "shader.rb"))
      shader = double("Metal shader")
      allow(definition).to receive(:rlsl_builder).and_return(double(build_metal_shader: shader))
      expect(metaco).to receive(:texture_create).with(:handle, 1, 1, image.bytes).and_return(:texture)
      expect(shader).to receive(:prepare).with(:handle)
      runner = Glaze::Runners::Metal.new(definition, :handle)
      expect(shader).to receive(:render_metal).with(:handle, 1, 1, hash_including(time: 0.0), textures: { noise: :texture })
      runner.render(width: 1, height: 1)
      expect(metaco).to receive(:read_pixels).with(:handle).and_return(image.bytes)
      expect(runner.read_image(1, 1).bytes).to eq(image.bytes)
      expect(metaco).to receive(:texture_destroy).with(:texture)
      runner.close
    end
  end

  it "releases uploaded textures if Metal compilation fails" do
    metaco = stub_metaco
    Dir.mktmpdir do |directory|
      Tessel::Image.new(1, 1).write(File.join(directory, "noise.png"))
      definition = Glaze::Definition.new(:textured)
      definition.params { texture :noise, file: "noise.png" }
      definition.instance_variable_set(:@file, File.join(directory, "shader.rb"))
      shader = double("bad Metal shader")
      allow(definition).to receive(:rlsl_builder).and_return(double(build_metal_shader: shader))
      allow(metaco).to receive(:texture_create).and_return(:texture)
      allow(shader).to receive(:prepare).and_raise(RuntimeError, "bad shader")
      expect(metaco).to receive(:texture_destroy).with(:texture)

      expect { Glaze::Runners::Metal.new(definition, :handle) }.to raise_error(RuntimeError, "bad shader")
    end
  end

  it "renders the textured example on the CPU if the installed rlsl supports it" do
    require "rlsl"
    definition = Glaze.load_file(File.expand_path("../examples/textured.rb", __dir__))
    unless RLSL::UniformTypes.compiled_types.include?(:sampler2D)
      expect { Glaze::Runners::CPU.new(definition) }.to raise_error(Glaze::Error, /Metal renderer or rlsl newer/)
      next
    end

    image = Glaze::Runners::CPU.new(definition).render(width: 4, height: 4)

    # The bottom left pixel reads the first texel of the image.
    expect([image[0, 3], image[3, 3], image[0, 0]]).to eq([[255, 0, 0, 255], [0, 255, 0, 255], [0, 0, 255, 255]])
  end

  describe "feedback params" do
    # Starts with a color for each pixel, then adds a fifth of the red range to the previous frame.
    let(:shader) do
      <<~SHADER
        Glaze.shader(:accumulate) do
          params { feedback :past }
          fragment do |point, resolution, u|
            u.time == 0.0 ? vec3(0.0, point / 5.0) : texture(u.past, (point + 0.5) / resolution).rgb + vec3(0.2, 0.0, 0.0)
          end
        end
      SHADER
    end

    around do |example|
      Dir.mktmpdir { |directory| Dir.chdir(directory) { example.run } }
    end

    before do
      require "rlsl"
      File.write("accumulate.rb", shader)
    end

    def require_cpu_textures
      skip "feedback params need rlsl newer than 1.0.1" unless RLSL::UniformTypes.compiled_types.include?(:sampler2D)
    end

    def colors(image) = [image[0, 0], image[2, 1]].map { |color| color.first(3) }

    it "gives each frame the previous one, unmoved and unfaded" do
      require_cpu_textures
      runner = Glaze::Runners::CPU.new(Glaze.load_file("accumulate.rb"))
      render = ->(time) { colors(runner.render(width: 3, height: 2, time: time)) }

      expect(render.(0.0)).to eq([[0, 0, 51], [0, 102, 0]])
      expect([1.0, 2.0, 3.0].map(&render).last).to eq([[153, 0, 51], [153, 102, 0]])
    end

    it "repeats a paused frame and starts over when time goes back" do
      require_cpu_textures
      runner = Glaze::Runners::CPU.new(Glaze.load_file("accumulate.rb"))
      reds = [1.0, 2.0, 2.0, 3.0, 0.5].map { |time| runner.render(width: 1, height: 1, time: time)[0, 0].first }

      expect(reds).to eq([51, 102, 102, 153, 51])
    end

    it "renders the frames before a screenshot" do
      require_cpu_textures
      Glaze.capture(Glaze.load_file("accumulate.rb"), "shot.png", time: 0.05, size: [3, 2])

      expect(colors(Tessel.read("shot.png"))).to eq([[153, 0, 51], [153, 102, 0]])
    end

    it "binds what the Metal renderer drew last, and releases it" do
      metaco = stub_metaco
      uploads = {}
      allow(metaco).to receive(:texture_create) { |_handle, width, height, bytes| uploads[[width, height]] = bytes; :"texture_#{width}x#{height}" }
      allow(metaco).to receive(:texture_update) { |texture, bytes| uploads[texture] = bytes }
      allow(metaco).to receive(:texture_destroy)
      drawn = nil
      allow(metaco).to receive(:read_pixels) { drawn }
      metal_shader = double("Metal shader", prepare: nil)
      definition = Glaze.load_file("accumulate.rb")
      allow(definition).to receive(:rlsl_builder).and_return(double(build_metal_shader: metal_shader))
      bound = []
      allow(metal_shader).to receive(:render_metal) { |*, textures:| bound << textures; nil }
      runner = Glaze::Runners::Metal.new(definition, :handle)
      draw = lambda do |time, rows|
        drawn = rows.join.b
        runner.render(width: 1, height: 2, time: time)
      end

      draw.(0.0, %w[AAAA BBBB])
      draw.(1.0, %w[CCCC DDDD])
      draw.(1.0, %w[EEEE FFFF])
      expect(uploads).to eq([1, 1] => "\0\0\0\xff".b, [1, 2] => "BBBBAAAA")
      draw.(2.0, %w[GGGG HHHH])
      expect(uploads).to include(texture_1x2: "FFFFEEEE")
      expect(bound).to eq([{ past: :texture_1x1 }, *[{ past: :texture_1x2 }] * 3])
      expect(metaco).to have_received(:texture_destroy).with(:texture_1x1).once
      runner.close
      expect(metaco).to have_received(:texture_destroy).with(:texture_1x2).once
    end

    it "uses the CPU renderer in a window whose metaco has no textures" do
      require "rbgl"
      require_cpu_textures
      stub_metaco
      window = double("window", metal_available?: true, native_handle: :handle, close: nil, poll_events_raw: [])
      allow(RBGL::GUI::Window).to receive(:new).and_return(window)
      allow(window).to receive(:should_close?).and_return(false, true)
      expect(window).to receive(:set_pixels).once

      Glaze.run_file("accumulate.rb", width: 1, height: 1)
      allow(window).to receive(:should_close?).and_return(false, true)
      expect { Glaze.run_file("accumulate.rb", width: 1, height: 1, renderer: :metal) }.to raise_error(Glaze::Error, "texture and feedback params require metaco 0.3.0 or newer")
    end

    it "names the rlsl version that it needs" do
      allow(RLSL::UniformTypes).to receive(:compiled_types).and_return(%i[float vec2])

      expect { Glaze::Runners::CPU.new(Glaze.load_file("accumulate.rb")) }.to raise_error(Glaze::Error, "feedback params require rlsl newer than 1.0.1")
    end

    it "binds the previous frame between images in WebGPU exports" do
      Tessel::Image.new(1, 1).write("noise.png")
      File.write("mixed.rb", shader.sub("{ feedback :past }", "do\ntexture :first, file: 'noise.png'\nfeedback :past\ntexture :last, file: 'noise.png'\nend"))
      Glaze.export_webgpu(Glaze.load_file("mixed.rb"), "mixed.html")
      html = File.read("mixed.html")
      images = JSON.parse(html[/const images = (\[.*\]);$/, 1])

      expect(images.map { |image| image["name"] }).to eq(%w[first past last])
      expect(images.map { |image| image.key?("data") ? :file : image["feedback"] }).to eq([:file, true, :file])
      expect(html).to match(/@binding\(4\) var past/)
    end
  end

  describe "buffers" do
    # The first buffer counts and reads the second one, which copies the first one.
    let(:shader) do
      <<~SHADER
        Glaze.shader(:passes) do
          buffer :count do |point, resolution, u|
            vec3(texture(u.count, vec2(0.5)).r + 0.2, texture(u.copy, vec2(0.5)).r, 0.0)
          end
          buffer :copy do |point, resolution, u|
            vec3(texture(u.count, vec2(0.5)).r)
          end
          fragment do |point, resolution, u|
            vec3(texture(u.count, vec2(0.5)).rg, texture(u.copy, vec2(0.5)).r)
          end
        end
      SHADER
    end

    around do |example|
      Dir.mktmpdir { |directory| Dir.chdir(directory) { example.run } }
    end

    before do
      require "rlsl"
      File.write("passes.rb", shader)
    end

    def require_cpu_textures
      skip "buffers need rlsl newer than 1.0.1" unless RLSL::UniformTypes.compiled_types.include?(:sampler2D)
    end

    it "draws them in order, and reads the previous frame of the ones that are not drawn yet" do
      require_cpu_textures
      runner = Glaze::Runners::CPU.new(Glaze.load_file("passes.rb"))
      colors = [0.0, 1.0, 1.0, 2.0, 0.5].map { |time| runner.render(width: 1, height: 1, time: time)[0, 0].first(3) }

      expect(colors).to eq([[51, 0, 51], [102, 51, 102], [102, 51, 102], [153, 102, 153], [51, 0, 51]])
    end

    it "rounds the colors of a buffer" do
      require_cpu_textures
      File.write("half.rb", "Glaze.shader(:half) { buffer(:gray) { |_p, _r, _u| vec3(0.5) }; fragment { |p, r, u| vec3(step(0.5, texture(u.gray, p / r).r)) } }\n")
      expect(Glaze::Runners::CPU.new(Glaze.load_file("half.rb")).render(width: 1, height: 1)[0, 0]).to eq([255, 255, 255, 255])
    end

    it "renders earlier frames for a screenshot only when a buffer reads them" do
      require_cpu_textures
      Glaze.capture(Glaze.load_file("passes.rb"), "shot.png", time: 0.05, size: [1, 1])
      expect(Tessel.read("shot.png")[0, 0].first(3)).to eq([204, 153, 204])

      readme = File.read(File.expand_path("../README.md", __dir__))[/^~~~ruby\n(Glaze\.shader\(:bloom\).*?)^~~~/m, 1]
      File.write("bloom.rb", readme)
      bloom = Glaze.load_file("bloom.rb")
      expect(bloom.history?).to be(false)
      image = Glaze::Runners::CPU.new(bloom).render(width: 90, height: 90)
      # The ring, its glow, and the middle.
      expect([(15..30).map { |x| image[x, 45].first }.max, image[27, 45].first, image[45, 45].first]).to match([be > 150, be_between(20, 80), 0])
    end

    it "plays the game of life" do
      require_cpu_textures
      path = File.expand_path("../examples/life.rb", __dir__)
      runner = Glaze::Runners::CPU.new(Glaze.load_file(path))
      worlds = Array.new(4) do |frame|
        image = runner.render(width: 24, height: 16, time: frame / 60.0, frame: frame, params: { size: 1 })
        Array.new(16) { |y| Array.new(24) { |x| image[x, y][2] > 127 } }
      end
      worlds.each_cons(2) do |before, after|
        expected = Array.new(16) do |y|
          Array.new(24) do |x|
            around = [-1, 0, 1].product([-1, 0, 1]).count { |dx, dy| before[(y + dy) % 16][(x + dx) % 24] }
            around == 3 || (around == 4 && before[y][x])
          end
        end
        expect(after).to eq(expected)
      end
      expect(worlds.last.flatten.uniq.length).to eq(2)
    end

    it "hides the passes before the visible one in the Metal renderer" do
      metaco = stub_metaco
      allow(metaco).to receive(:texture_create) { |_handle, _width, _height, bytes| bytes.dup }
      allow(metaco).to receive(:texture_update) { |texture, bytes| texture.replace(bytes) }
      allow(metaco).to receive(:texture_destroy)
      allow(metaco).to receive(:read_pixels).and_return("AAAA".b, "BBBB".b)
      allow(Glaze::Runners::Metal).to receive(:hidden_passes?).and_return(true)
      definition = Glaze.load_file("passes.rb")
      calls = []
      shader = double("Metal shader", prepare: nil)
      allow(shader).to receive(:render_metal) { |*, textures:, present: true| calls << [textures.transform_values(&:dup), present]; nil }
      allow(definition).to receive(:rlsl_builder).and_return(double(build_metal_shader: shader))
      runner = Glaze::Runners::Metal.new(definition, :handle)
      runner.render(width: 1, height: 1)

      black = "\0\0\0\xff".b
      expect(calls).to eq([[{ count: black, copy: black }, false], [{ count: "AAAA", copy: black }, false], [{ count: "AAAA", copy: "BBBB" }, true]])
      runner.close
      expect(metaco).to have_received(:texture_destroy).twice

      allow(Glaze::Runners::Metal).to receive(:hidden_passes?).and_return(false)
      expect(Glaze::Runners::Metal.supports?(definition)).to be(false)
      expect { Glaze::Runners::Metal.new(definition, :handle) }.to raise_error(Glaze::Error, "buffers in the Metal renderer require rlsl 1.4.0 or newer")
    end

    it "exports the shader of each buffer to WebGPU" do
      Glaze.export_webgpu(Glaze.load_file("passes.rb"), "passes.html")
      images = JSON.parse(File.read("passes.html")[/const images = (\[.*\]);$/, 1])

      expect(images.map { |image| image["name"] }).to eq(%w[count copy])
      expect(images.map { |image| image["buffer"] }).to all(include("@compute", "@binding(4) var copy"))
    end

    it "exports a part for each tab of Shadertoy" do
      skip "needs rlsl 1.7.0" unless RLSL::ShaderBuilder.method_defined?(:build_glsl_functions)

      Glaze.export_shadertoy(Glaze.load_file("passes.rb"), "passes.glsl")
      parts = File.read("passes.glsl").split(/^(?=\/\/ ---- )/)

      expect(parts.map { |part| part.lines.first }).to eq(["// ---- Buffer A ----\n", "// ---- Buffer B ----\n", "// ---- Image ----\n"])
      expect(parts[1]).to include("// Set iChannel0 to Buffer A.\n", "#define count iChannel0\n", "void mainImage(out vec4 fragColor, in vec2 fragCoord) {")
    end

    it "explains a missing block and a name that is taken" do
      expect { Glaze.shader(:x) { buffer :a } }.to raise_error(ArgumentError, "buffer a has no block")
      expect { Glaze.shader(:x) { buffer(:time) { 1 } } }.to raise_error(ArgumentError, /reserved: time/)
      expect { Glaze.shader(:x) { params { float :a }; buffer(:a) { 1 } } }.to raise_error(ArgumentError, "duplicate uniform: a")
    end
  end

  describe "export for Shadertoy" do
    before { skip "needs rlsl 1.7.0" unless RLSL::ShaderBuilder.method_defined?(:build_glsl_functions) }

    around { |example| Dir.mktmpdir { |directory| Dir.chdir(directory) { example.run } } }

    def export(definition, **options) = File.read(Glaze.export_shadertoy(definition, "out.glsl", **options))

    it "passes the values of the parameters in the types of GLSL" do
      definition = Glaze.shader(:tinted) do
        params do
          float :gain, default: 1, range: 0..9
          int :steps, default: 3
          bool :wide, default: true
          color :tint, default: "#ff0000"
        end
        fragment do |point, resolution, u|
          u.tint * u.gain * float(u.steps)
        end
      end

      expect(export(definition)).to include("iMouse,\n        1.0 /* gain */,\n        3 /* steps */,\n        true /* wide */,\n        vec3(1.0, 0.0, 0.0) /* tint */\n    );")
      expect(export(definition, params: { gain: 2 })).to include("2.0 /* gain */")
      expect { export(definition, params: { gain: 20 }) }.to raise_error(ArgumentError, /gain/)
    end

    it "draws a shader with feedback in a buffer, which the image shows" do
      definition = Glaze.shader(:trails) do
        params do
          feedback :previous
          texture :paper, file: "paper.png"
        end
        fragment do |point, resolution, u|
          texture(u.previous, point / resolution).rgb + texture(u.paper, point / resolution).rgb
        end
      end
      buffer, image = export(definition).split(/^(?=\/\/ ---- Image)/)

      expect(buffer).to start_with("// ---- Buffer A ----\n// Set iChannel0 to Buffer A.\n// Set iChannel1 to a texture, in place of paper.png.\n")
      expect(buffer).not_to match(%r{/\* (?:previous|paper) \*/})
      expect(image).to include("// Set iChannel0 to Buffer A.\n", "texelFetch(iChannel0")
    end

    it "names the limits of Shadertoy" do
      four, definition = [4, 5].map do |count|
        Glaze.shader(:many) do
          params { count.times { |index| texture :"t#{index}", file: "a.png" } }
          fragment do |point, resolution, u|
            vec3(0.0)
          end
        end
      end
      expect { export(four) }.not_to raise_error
      expect { export(definition) }.to raise_error(Glaze::Error, "Shadertoy has four channels, but many has 5 textures and buffers")
    end
  end

  it "saves an image of a shader with comments in any script without a locale" do
    Dir.mktmpdir do |directory|
      File.write(File.join(directory, "影.rb"), "require \"glaze\"\n# 色を決める\nGlaze.shader(:shade) { fragment { |c, r, u| vec3(0.5, 0.5, 0.5) } }\n")
      command = [RbConfig.ruby, *$LOAD_PATH.map { |path| "-I#{path}" }, File.expand_path("../exe/glaze", __dir__), "shot", "影.rb", "--size", "2x2", "-o", "絵.png"]
      output, status = Open3.capture2e({ "LC_ALL" => "C" }, *command, chdir: directory)

      expect(status).to be_success, output
      expect(Tessel.read(File.join(directory, "絵.png")).metadata["glaze:source"]).to include("# 色を決める")
    end
  end

  it "generates an MSL input binding for the textured example" do
    definition = Glaze.load_file(File.expand_path("../examples/textured.rb", __dir__))
    expect(definition.rlsl_builder.build_metal_shader.msl_source).to include("[[texture(1)]]")
  end

  it "embeds texture bytes and sampler bindings in WebGPU exports" do
    definition = Glaze.load_file(File.expand_path("../examples/textured.rb", __dir__))
    Dir.mktmpdir do |directory|
      output = File.join(directory, "textured.html")
      Glaze.export_webgpu(definition, output)
      html = File.read(output)
      expect(html).to include("data:image/png;base64,", "copyExternalImageToTexture", "binding: 2 + index * 2")
      expect(html).to include("GPUTextureUsage.RENDER_ATTACHMENT", 'premultiplyAlpha: "none"')
    end
  end

  describe "declarations" do
    let(:context) { Glaze::ParamsContext.new }

    it "have a default for each type" do
      context.instance_eval { %i[float int bool vec2 vec3 vec4].each { |type| public_send(type, "#{type}_value") } }
      expect(context.params.map { |param| [param.name, param.default] }).to eq(
        [[:float_value, 0.0], [:int_value, 0], [:bool_value, false], [:vec2_value, [0.0] * 2], [:vec3_value, [0.0] * 3], [:vec4_value, [0.0] * 4]]
      )
    end

    it "explain what is wrong with a default, a range, or a step" do
      {
        "float uniform default must be numeric" => [:float, { default: "1" }],
        "int uniform default must be an integer" => [:int, { default: 1.5 }],
        "bool uniform default must be true or false" => [:bool, { default: 1 }],
        "vector uniform default must be an array" => [:vec2, { default: 1.0 }],
        "vector uniform default has the wrong length" => [:vec2, { default: [1.0] }],
        "vector uniform default must be numeric" => [:vec2, { default: [1.0, "2"] }],
        "uniform range is only valid for numeric uniforms" => [:vec2, { range: 0..1 }],
        "uniform range must be a Range" => [:float, { range: [0, 1] }],
        "uniform range endpoints must be numeric" => [:float, { range: 0.. }],
        "uniform range must increase" => [:float, { range: 0..0 }],
        "uniform range must be finite" => [:float, { range: 0..Float::INFINITY }],
        "uniform step is only valid for numeric uniforms" => [:bool, { step: 1 }],
        "uniform step must be numeric" => [:float, { step: "1" }],
        "uniform step must be positive and finite" => [:float, { step: 0 }],
        "int uniform step must be an integer" => [:int, { step: 0.5 }]
      }.each do |message, (type, options)|
        expect { context.public_send(type, :value, **options) }.to raise_error(StandardError, message)
      end
      expect { context.float(:value, step: Float::INFINITY) }.to raise_error(ArgumentError, "uniform step must be positive and finite")
      expect { context.float(:value, range: ..1) }.to raise_error(TypeError, "uniform range endpoints must be numeric")
    end

    it "name textures like other params" do
      context.texture("paper", file: "paper.png")
      expect(context.params.first.to_h.slice(:name, :type, :file)).to eq(name: :paper, type: :sampler2D, file: "paper.png")
      expect { context.feedback(:paper) }.to raise_error(ArgumentError, "duplicate uniform: paper")
      expect { context.texture(:noise, file: "") }.to raise_error(ArgumentError, "texture file is required")
      expect { context.feedback("time") }.to raise_error(ArgumentError, "uniform name is reserved: time")
      expect { context.float("time") }.to raise_error(ArgumentError, "uniform name is reserved: time")
      expect { context.int("paper") }.to raise_error(ArgumentError, "duplicate uniform: paper")
    end

    it "reject values for params that a shader does not have" do
      definition = Glaze::Definition.new(:values)
      expect { definition.param_values(gain: 1) }.to raise_error(ArgumentError, "gain: unknown uniform")
      definition.params do
        float :speed
        texture :paper, file: "paper.png"
      end
      expect { definition.param_values(gain: 1) }.to raise_error(ArgumentError, "gain: unknown uniform; the shader has speed, paper")
      expect { definition.param_values(paper: 1) }.to raise_error(ArgumentError, "paper: texture uniforms cannot be set")
    end

    it "accept only blocks in Ruby" do
      %i[fragment helpers].each { |name| expect { Glaze::Definition.new(:c).public_send(name, :c) { "" } }.to raise_error(ArgumentError, "#{name} must be written in Ruby") }
      expect { Glaze::Definition.new(:c).buffer(:trail, :c) { "" } }.to raise_error(ArgumentError, "buffer must be written in Ruby")
    end

    it "keep the error of a function that a program itself declares wrongly" do
      definition = Glaze.shader(:wrong) do
        functions { raise ArgumentError, "no such type" }
        fragment { 1.0 }
      end
      expect { definition.rlsl_builder }.to raise_error(ArgumentError, "no such type")
    end
  end

  describe "a shader file" do
    around { |example| Dir.mktmpdir { |directory| Dir.chdir(directory) { example.run } } }

    def load_error(source)
      File.write("bad.rb", source)
      Glaze.load_file("bad.rb") && nil
    rescue Glaze::Error => e
      e.message
    end

    it "has exactly one shader" do
      expect(load_error("")).to eq("bad.rb: expected one Glaze.shader in bad.rb, found 0")
      expect(load_error("2.times { Glaze.shader(:twin) { fragment { 1.0 } } }")).to eq("bad.rb: expected one Glaze.shader in bad.rb, found 2")
      expect { Glaze.load_file("missing.rb") }.to raise_error(Glaze::Error, /\Amissing\.rb: No such file or directory/)
    end

    it "keeps its constants to itself" do
      expect(load_error("LEVEL_OF_THIS_FILE = 0.5\nGlaze.shader(:solid) { fragment { 1.0 } }\n")).to be_nil
      expect(Object.const_defined?(:LEVEL_OF_THIS_FILE)).to be(false)
    end

    it "shows the whole message of an error, but only the first line for a wrong name" do
      expect(load_error("\nraise ArgumentError, \"one\\ntwo\"")).to eq("bad.rb:2: one\ntwo")
      expect(load_error("\n\nraise NameError, \"one\\ntwo\"")).to eq("bad.rb:3: one")
    end

    it "gives the line of a mistake in any of its helpers" do
      File.write("lines.rb", <<~SHADER)
        Glaze.shader(:lines) do
          functions do
            define :half, returns: :float, params: { x: :float }
            define :broken, returns: :float, params: { x: :float }
          end
          helpers do
            def half(x)
              x * 0.5
            end
          end

          helpers do
            def broken(x)
              an_unknown_function(x)
            end
          end
          fragment { |_p, _r, _u| vec3(broken(half(1.0))) }
        end
      SHADER
      expect { Glaze::Runners::CPU.new(Glaze.load_file("lines.rb")) }.to raise_error { |error| expect(error.message).to match(/an_unknown_function at .*:14:7\z/) }
    end
  end

  describe "Glaze.render" do
    it "calls the block with the center of each pixel" do
      calls = []
      definition = Glaze::Definition.new(:direct)
      definition.fragment { |*arguments| calls << arguments; 0 }
      Glaze.render(definition, width: 2, height: 2, time: 1.5)

      centers = [[0.5, 0.5], [1.5, 0.5], [0.5, 1.5], [1.5, 1.5]]
      expect(calls).to eq(centers.map { |center| [center, [2, 2], { time: 1.5, resolution: [2, 2], frag_coord: center }] })
    end

    it "takes one level, three, or four, from 0 to 1 or to 255" do
      color = lambda do |value|
        definition = Glaze::Definition.new(:levels)
        definition.fragment { value }
        Glaze.render(definition, width: 1, height: 1)[0, 0]
      end
      expect([0.2, 1, [0.2, 0.4, 1.0], [2, 1.5, 254.6], [300, -3, 0], [0, 0, 0, 0.2], [0.2, 0, 0, 1, 1]].map(&color)).to eq(
        [[51, 51, 51, 255], [255, 255, 255, 255], [51, 102, 255, 255], [2, 2, 255, 255], [255, 0, 0, 255], [0, 0, 0, 51], [51, 0, 0, 255]]
      )
      expect(Glaze.render(Glaze::Definition.new(:empty), width: 2, height: 1).bytes).to eq("\0" * 8)
    end
  end

  it "gives a shot of any time the first frame unless the shader reads earlier ones" do
    definition = Glaze::Definition.new(:frame)
    definition.fragment { |_p, _r, u| vec3((u.frame + 1.0) * 0.2, u.time * 0.2, 0.0) }
    Dir.mktmpdir do |directory|
      path = File.join(directory, "shot.png")
      expect([{}, { time: 2.0 }].map { |options| Glaze.capture(definition, path, size: [1, 1], **options) && Tessel.read(path)[0, 0] }).to eq([[51, 0, 0, 255], [51, 102, 0, 255]])
      expect(Tessel.read(path).metadata).not_to have_key("glaze:directory")
    end
  end

  it "notes in a shot where its textures are" do
    skip "texture params need rlsl newer than 1.0.1" unless RLSL::UniformTypes.compiled_types.include?(:sampler2D)

    Dir.mktmpdir do |directory|
      Dir.chdir(directory) do
        Dir.mkdir("shaders")
        Tessel::Image.new(1, 1).write("shaders/paper.png")
        File.write("shaders/paper.rb", "Glaze.shader(:paper) { params { texture :paper, file: 'paper.png' }; fragment { |p, r, u| texture(u.paper, p / r).rgb } }\n")
        Glaze.capture(Glaze.load_file("shaders/paper.rb"), "shot.png", size: [1, 1])
        expect(Tessel.read("shot.png").metadata["glaze:directory"]).to eq("shaders")
      end
    end
  end

  it "mixes four places of a pixel, each limited to what a color can show" do
    definition = Glaze::Definition.new(:edges)
    definition.fragment { |p, _r, _u| vec3(step(1.0, p.x) * 50.0 - step(2.5, p.x) * 60.0, step(1.0, p.y), 0.4) }
    image = Glaze::Runners::CPU.new(definition, antialias: true).render(width: 4, height: 3)
    expect((0..3).map { |x| image[x, 0].first }).to eq([0, 127, 255, 0])
    expect(image[0, 0][2]).to eq(102)

    # The four places are at -3/8, -1/8, 1/8, and 3/8 of a pixel in both directions, so each of them that an edge passes takes a quarter.
    slope = Glaze::Definition.new(:slope)
    slope.params { float :edge }
    slope.fragment { |p, _r, u| vec3(step(u.edge, p.x - 1.0), step(u.edge, p.y), 0.0) }
    runner = Glaze::Runners::CPU.new(slope, antialias: true)
    parts = [-0.5, -0.25, 0.0, 0.25, 0.5].map { |edge| runner.render(width: 2, height: 1, params: { edge: edge })[1, 0].first(2) }
    expect(parts.transpose).to eq([[255, 191, 127, 63, 0]] * 2)

    definition.params { feedback :last }
    expect { Glaze::Runners::CPU.new(definition, antialias: true) }.to raise_error(Glaze::Error, "antialiasing would blur the previous frame that feedback params read")
  end

  it "counts the time from the start of a clock and leaves out its pauses" do
    now = 10.0
    clock = Glaze::Clock.new(clock: ->(_id) { now })
    tick = ->(time) { now = time; clock.tick.then { [clock.time, clock.frame] } }
    expect([clock.time, clock.frame, clock.paused?]).to eq([0.0, 0, false])
    expect([10.5, 12.0].map(&tick)).to eq([[0.5, 1], [2.0, 2]])
    clock.pause
    expect(tick.call(15.0)).to eq([2.0, 3])
    now = 20.0
    clock.resume
    expect(tick.call(21.0)).to eq([3.0, 4])
    clock.reset
    expect([clock.time, clock.frame]).to eq([0.0, 0])
    expect(tick.call(21.25)).to eq([0.25, 1])
  end

  it "reports the pointer from the bottom of the image, and where a button was pressed" do
    input = Glaze::InputState.new(height: 10)
    states = [[:mouse_move, 3, 0], [:mouse_press, 4, 2], [:mouse_move, 6, 9], [:mouse_release, 7, 8], [:mouse_press, 1, 1]].map do |name, x, y|
      input.public_send(name, x, y)
      input.mouse.dup
    end
    # The place of the press is negative after the release, as on Shadertoy.
    expect(states).to eq([[3, 9, 0, 0], [4, 7, 4, 7], [6, 0, 4, 7], [7, 1, -4, -7], [1, 8, 1, 8]])
  end

  it "selects a param and changes it by its step" do
    definition = Glaze::Definition.new(:steps)
    empty = Glaze::ParamState.new(definition)
    [-1, 0, 5].each { |index| expect(empty.tap { |state| state.select(index) }.selected).to eq(0) }
    expect(empty.adjust(1)).to be_nil

    definition.params do
      int :count, default: 4
      float :gain, default: 0.5
      float :speed, default: 1.0, range: 0.0..2.0, step: 0.75
    end
    state = Glaze::ParamState.new(definition)
    expect([-1, 0, 1, 2, 3].map { |index| state.tap { state.select(index) }.selected }).to eq([0, 0, 1, 2, 2])
    changes = [[0, 1], [0, -3], [1, 2], [2, 1], [2, 1], [2, -9]].map do |index, amount|
      state.select(index)
      state.adjust(amount)
      state.values.values
    end
    expect(changes).to eq([[5, 0.5, 1.0], [2, 0.5, 1.0], [2, 0.52, 1.0], [2, 0.52, 1.75], [2, 0.52, 2.0], [2, 0.52, 0.0]])
  end

  it "keeps the values and the selection of an edited shader by their names" do
    declare = lambda do |&block|
      Glaze::Definition.new(:edited).tap { |definition| definition.params(&block) }
    end
    state = Glaze::ParamState.new(declare.call { float(:a, default: 1.0); float(:b, default: 2.0); int(:c, default: 3) }, { a: 1.5, b: 2.5, c: 4 })
    state.select(1)

    swapped = state.carry_over(declare.call { float(:new); float(:b, default: 2.0); float(:a, default: 1.0); float(:c, default: 3) })
    expect([swapped.values, swapped.selected]).to eq([{ new: 0.0, b: 2.5, a: 1.5, c: 3 }, 1])
    moved = state.carry_over(declare.call { int(:c, default: 3); float(:a, default: 1.0, range: 0..1.2); float(:b, default: 2.0) })
    expect([moved.values, moved.selected]).to eq([{ c: 4, a: 1.0, b: 2.5 }, 2])
    expect(state.carry_over(declare.call { float(:a, default: 1.0) }).selected).to eq(0)
  end

  it "moves through several values in even parts" do
    definition = Glaze::Definition.new(:sweep)
    definition.params { float :gain }
    sweep = Glaze::Sweep.new(definition, gain: [0, 10, 2])
    expect([0.0, 0.25, 0.4, 0.5, 0.75, 1.0].map { |position| sweep.at(position)[:gain] }).to eq([0, 5, 8, 10, 6, 2])
  end

  it "sees no change in a file that is gone" do
    Dir.mktmpdir do |directory|
      path = File.join(directory, "shader.rb")
      watcher = Glaze::Watcher.new(path)
      expect(watcher.changed?).to be(false)
      File.write(path, "1")
      expect([watcher.changed?, watcher.changed?]).to eq([true, false])
      FileUtils.rm(path)
      expect(watcher.changed?).to be(false)
    end
  end

  it "shows the levels of a color and the values without a range in the panel" do
    definition = Glaze::Definition.new(:panel)
    definition.params do
      color :tint
      float :gain
      texture :paper, file: "paper.png"
      int :count, range: 0..4
    end
    panel = Glaze::Runners::ParamPanel.new(definition)
    values = { tint: [0.2, 0.8, 1.0], gain: 0.5, count: 3 }
    panel.render(Tessel::Image.new(300, 200), events: [], values: values)
    texts = panel.ui.draw_list.commands.filter_map { |command| command[1] if command[0] == :text }
    expect(texts).to eq(["Parameters", "tint R: 51", "tint G: 204", "tint B: 255", "gain: 0.5", "count: 3"])
  end

  it "reports the finished frames of a GIF and keeps the mode of its file" do
    image = Tessel::Image.new(2, 2, fill: [9, 9, 9, 255])
    Dir.mktmpdir do |directory|
      path = File.join(directory, "movie.gif")
      progress = lambda do |frame_count, processes|
        [].tap { |finished| Glaze::Export::GIF.write(path, width: 2, height: 2, fps: 10, frame_count:, processes:, progress: ->(frame) { finished << frame }) { image } }
      end
      expect(progress.call(3, 1)).to eq([0, 1, 2])
      skip "no fork" unless Process.respond_to?(:fork)

      FileUtils.rm(path)
      # Chunks have at most 16 frames.
      expect([progress.call(40, 2), progress.call(2, 9), progress.call(9, 3)]).to eq([[0, 16, 32], [0, 1], [0, 3, 6]])
      expect(File.stat(path).mode & 0o777).to eq(0o666 & ~File.umask)
      File.chmod(0o601, path)
      progress.call(2, 2)
      expect(File.stat(path).mode & 0o777).to eq(0o601)
    end
  end

  it "passes the places of its uniforms to a WebGPU page" do
    definition = Glaze::Definition.new(:layout)
    definition.params do
      float :gain
      vec3 :tint
    end
    definition.fragment { |_p, _r, u| u.tint * u.gain }
    Dir.mktmpdir do |directory|
      layout = JSON.parse(File.read(Glaze.export_webgpu(definition, File.join(directory, "layout.html")))[/^const layout = (.*);$/, 1])
      # A vec3 starts at a multiple of 16 bytes, and so does what follows the uniforms.
      expect([layout["fields"].transform_values { |field| field["offset"] }, layout["size"]]).to eq([{ "resolution" => 0, "time" => 8, "frame" => 12, "mouse" => 16, "gain" => 32, "tint" => 48 }, 64])
    end
  end

  it "explains which rlsl an export for Shadertoy needs" do
    definition = Glaze::Definition.new(:old)
    allow(definition).to receive(:rlsl_builder).and_return(Object.new)
    expect { Glaze.export_shadertoy(definition, "never.glsl") }.to raise_error(Glaze::Error, "export for Shadertoy requires rlsl 1.7.0 or newer")
  end

  it "hides the passes of buffers with rlsl 1.4.0 or newer" do
    require "rlsl"
    expect(Glaze::Runners::Metal.hidden_passes?).to eq(Gem::Version.new(RLSL::VERSION) >= Gem::Version.new("1.4.0"))
  end

  describe "a window" do
    around { |example| Dir.mktmpdir { |directory| Dir.chdir(directory) { example.run } } }

    def press(*keys) = keys.map { |key| { type: :key_press, key: key } }

    it "rejects options that it does not know before it opens" do
      { backend: :sdl, renderer: :vulkan, fps: 0 }.zip([/\Aunknown RBGL backend: sdl; use auto, /, "renderer must be :auto, :cpu, or :metal", "fps must be positive"]) do |(name, value), message|
        expect { Glaze.run_file("any.rb", width: 1, height: 1, name => value) }.to raise_error(ArgumentError, message)
      end
      expect { Glaze.run_file("missing.rb", width: 1, height: 1) }.to raise_error(Glaze::Error, /missing\.rb: No such file/)
      File.write("plain.rb", "Glaze.shader(:plain) { fragment { |_p, _r, _u| vec3(0.2, 0.4, 0.6) } }\n")
      expect { run_session("plain.rb", [], renderer: :metal) }.to raise_error(LoadError, "Metal backend is unavailable")
    end

    it "asks the file backend for one frame unless a number is given" do
      File.write("plain.rb", "Glaze.shader(:plain) { fragment { |_p, _r, _u| vec3(0.2, 0.4, 0.6) } }\n")
      { nil => 1, 3 => 3 }.each do |frames, expected|
        run_session("plain.rb", [], backend: :file, frames: frames, output_dir: "out")
        expect(RBGL::GUI::Window).to have_received(:new).with(width: 2, height: 2, title: "glaze: plain", backend: :file, format: :ppm, output_dir: "out", max_frames: expected)
      end
    end

    it "follows the pointer and a new size" do
      File.write("mouse.rb", "Glaze.shader(:mouse) { fragment { |_p, r, u| vec3(u.mouse.x * 0.2, u.mouse.y * 0.2, abs(u.mouse.w) * 0.2) } }\n")
      frames = run_session("mouse.rb", [{ type: :mouse_press, x: 1, y: 0 }], [{ type: :mouse_release, x: 2, y: 1 }],
                           [{ type: :resize, width: 3, height: 5 }], [{ type: :mouse_move, x: 1, y: 1 }])
      expect(frames.map { |bytes| [bytes.bytesize / 4, *bytes.unpack("C3")] }).to eq([[4, 51, 51, 51], [4, 102, 0, 51], [15, 0, 0, 0], [15, 51, 153, 0]])
    end

    it "changes the params with the arrow keys, also when they arrive as strings" do
      File.write("keys.rb", <<~SHADER)
        Glaze.shader(:keys) do
          params { %i[a b c].each { |name| float name, step: 0.2 } }
          fragment { |_p, _r, u| vec3(u.a, u.b, u.c) }
        end
      SHADER
      frames = run_session("keys.rb", press("h", "right"), press(:tab, :down, :right, :right), press(:up, :right), press(:up, :up, "left", :right, :right, :left))
      expect(frames.map { |bytes| bytes.unpack("C3") }).to eq([[51, 0, 0], [51, 0, 102], [51, 51, 102], [51, 51, 102]])
    end

    it "starts with the given params and reads the files of a shader from the given folder" do
      File.write("one.rb", <<~SHADER)
        Glaze.shader(:one) do
          params { float :a; float :b, step: 0.2; float :c, step: 0.4 }
          fragment { |_p, _r, u| vec3(u.a, u.b, u.c) }
        end
      SHADER
      frames = run_session("one.rb", press(:h), press(:tab, :right), params: { a: 0.6 })
      expect(frames.map { |bytes| bytes.unpack("C3") }).to eq([[153, 0, 0], [153, 51, 0]])

      skip "texture params need rlsl newer than 1.0.1" unless RLSL::UniformTypes.compiled_types.include?(:sampler2D)
      FileUtils.mkdir("pictures")
      Tessel::Image.new(1, 1, fill: "#00ff00").write("pictures/paper.png")
      File.write("textured.rb", "Glaze.shader(:textured) { params { texture :paper, file: 'paper.png' }; fragment { |p, r, u| texture(u.paper, p / r).rgb } }\n")
      expect(run_session("textured.rb", press(:h), directory: "pictures").first.unpack1("H6")).to eq("00ff00")
    end

    it "writes the selected param over the first 20 rows of the picture" do
      File.write("hud.rb", "Glaze.shader(:hud) { params { float :level, default: 0.123456789 }; fragment { |_p, _r, _u| vec3(1.0, 1.0, 1.0) } }\n")
      expected = lambda do |width, text|
        Tessel::Image.new(width, 24, fill: [255, 255, 255, 255]).tap do |image|
          image.fill_rect(0, 0, width, 20, [0, 0, 0, 190], blend: :alpha)
          Glyphic.default.draw(image, 4, 3, text, color: [255, 255, 255, 255])
        end.bytes
      end
      # A letter has six pixels.
      { 120 => "level: 0.123457", 60 => "level: 0.1", 59 => "level: 0.", 4 => "l" }.each do |width, text|
        frame, hidden = run_session("hud.rb", [], press(:h), width: width, height: 24)
        expect(frame).to eq(expected.call(width, text)), text
        expect(hidden).to eq("\xFF".b * (width * 24 * 4))
      end
    end

    it "removes the message of a failed reload after the next good one, and keeps its lines" do
      source = "Glaze.shader(:solid) { fragment { |_p, _r, _u| vec3(0.2, 0.4, 0.6) } }\n"
      File.write("solid.rb", source)
      texts = []
      allow(Glyphic.default).to receive(:draw) { |_image, _x, _y, text, **| texts << text }
      write = ->(text) { -> { File.write("solid.rb", text) } }
      expect { run_session("solid.rb", [], write.call("raise ArgumentError, \"one\\ntwo\""), [], write.call("#{source}1\n"), width: 300, height: 40) }.to output.to_stderr
      expect(texts).to eq(["reload failed: solid.rb:1: one\ntwo"] * 2)
    end

    it "builds the panel of a reloaded shader again" do
      source = "Glaze.shader(:panel) { params { float :gain, range: 0..1 }; fragment { |_p, _r, u| vec3(u.gain) } }\n"
      File.write("panel.rb", source)
      panels = []
      allow(Glaze::Runners::ParamPanel).to receive(:new).and_wrap_original { |original, definition| original.call(definition).tap { panels << definition.params.map(&:name) } }
      edit = -> { File.write("panel.rb", source.gsub("gain", "level")) }
      expect { run_session("panel.rb", [], edit, [], panel: true) }.to output("reloaded panel.rb\n").to_stderr
      expect(panels).to eq([[:gain], [:level]])
      expect { run_session("panel.rb", [], -> { File.write("panel.rb", source) }) }.to output.to_stderr
      expect(panels.length).to eq(2)
    end

    it "watches the textures of a reloaded shader" do
      skip "texture params need rlsl newer than 1.0.1" unless RLSL::UniformTypes.compiled_types.include?(:sampler2D)

      source = "Glaze.shader(:textured) { params { texture :paper, file: 'old.png' }; fragment { |p, r, u| texture(u.paper, p / r).rgb } }\n"
      File.write("textured.rb", source)
      time = Time.now - 100
      paint = lambda do |name, color|
        Tessel::Image.new(1, 1, fill: color).write(name)
        File.utime(time += 1, time, name)
      end
      paint.call("old.png", "#ff0000")
      paint.call("new.png", "#00ff00")
      frames = nil
      expect do
        frames = run_session("textured.rb", press(:h), -> { File.write("textured.rb", source.sub("old", "new")) }, [], -> { paint.call("new.png", "#0000ff") })
      end.to output("reloaded textured.rb\n" * 2).to_stderr
      expect(frames.map { |bytes| bytes.unpack1("H6") }).to eq(%w[ff0000 00ff00 00ff00 0000ff])
    end

    it "waits for the rest of the time of each frame" do
      File.write("plain.rb", "Glaze.shader(:plain) { fragment { |_p, _r, _u| vec3(0.2, 0.4, 0.6) } }\n")
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      allow(Glaze).to receive(:run_file).and_wrap_original { |original, path, **options| original.call(path, **options, fps: 20) }
      run_session("plain.rb", [], [], [])
      expect(Process.clock_gettime(Process::CLOCK_MONOTONIC) - started).to be >= 0.15
    end

    it "waits less after a frame that took longer" do
      File.write("plain.rb", "Glaze.shader(:plain) { fragment { |_p, _r, _u| vec3(0.2, 0.4, 0.6) } }\n")
      delays = []
      allow_any_instance_of(Glaze::Runners::Window).to receive(:sleep) { |_, delay| delays << delay }
      allow(Glaze).to receive(:run_file).and_wrap_original { |original, path, **options| original.call(path, **options, fps: 2) }
      run_session("plain.rb", -> { Kernel.sleep(0.1) })
      expect(delays).to match([be_between(0, 0.4)])
    end

    it "releases each Metal renderer and saves what the window shows" do
      source = "Glaze.shader(:solid) { fragment { |_p, _r, _u| vec3(0.2, 0.4, 0.6) } }\n"
      File.write("solid.rb", source)
      events = []
      allow(Glaze::Runners::Metal).to receive(:supports?).and_return(true)
      allow(Glaze::Runners::Metal).to receive(:new) do |definition, handle|
        number = events.count { |name, _| name == :open }
        events << [:open, handle]
        instance_double(Glaze::Runners::Metal, definition: definition, render: nil, read_image: Tessel::Image.new(2, 2, fill: "#102030")).tap do |runner|
          allow(runner).to receive(:is_a?) { |type| type == Glaze::Runners::Metal }
          allow(runner).to receive(:close) { events << [:close, number] }
        end
      end
      window = double("window", metal_available?: true, native_handle: :handle)
      allow(window).to receive(:close) { events << [:window] }
      allow(RBGL::GUI::Window).to receive(:new).and_return(window)
      steps = [press(:s), -> { File.write("solid.rb", source.sub("0.2", "0.4")) && [] }]
      allow(window).to receive(:should_close?) { steps.empty? }
      allow(window).to receive(:poll_events_raw) { steps.shift.then { |step| step.respond_to?(:call) ? step.call : step } }

      expect { Glaze.run_file("solid.rb", width: 2, height: 2, fps: 1000) }.to output("reloaded solid.rb\n").to_stderr
      expect(events).to eq([[:open, :handle], [:open, :handle], [:close, 0], [:close, 1], [:window]])
      expect(Tessel.read(Dir["shots/solid-*.png"].fetch(0))[1, 1]).to eq([16, 32, 48, 255])
    end
  end

  it "releases the textures of a Metal renderer once" do
    metaco = stub_metaco
    allow(metaco).to receive(:texture_create).and_return(:texture)
    allow(metaco).to receive(:texture_destroy)
    allow(metaco).to receive(:read_pixels).and_return("\0\0\0\0")
    definition = Glaze::Definition.new(:trail)
    definition.params { feedback :last }
    allow(definition).to receive(:rlsl_builder).and_return(double(build_metal_shader: double(prepare: nil, render_metal: nil)))
    runner = Glaze::Runners::Metal.new(definition, :handle)
    runner.render(width: 1, height: 1)
    2.times { runner.close }
    expect(metaco).to have_received(:texture_destroy).once
  end
end
