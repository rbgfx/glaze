<h1 align="center">Glaze</h1>

<p align="center">Live shader coding for Ruby, from a saved file to a window, PNG, or WebGPU page.</p>

<p align="center">
  <a href="https://rubygems.org/gems/glaze"><img src="https://badge.fury.io/rb/glaze.svg" alt="Gem Version"></a>
  <a href="https://rubygems.org/gems/glaze"><img src="https://img.shields.io/gem/dt/glaze?label=downloads" alt="Downloads"></a>
  <a href="https://www.ruby-lang.org/"><img src="https://img.shields.io/badge/ruby-%3E%3D3.1-CC342D?logo=ruby&amp;logoColor=white" alt="Ruby Version"></a>
  <a href="LICENSE.txt"><img src="https://img.shields.io/badge/license-MIT-750014.svg" alt="License"></a>
</p>

[Features](#features) · [Installation](#installation) · [Quick Start](#quick-start) · [Tuning Parameters](#tuning-parameters) · [Shader Files](#shader-files)

***

Glaze loads shader definitions written in Ruby, compiles them through RLSL, and renders them with RBGL. It supports live reload, headless output, parameter metadata, and WebGPU export.

## Features

- Live reload for shader files without losing the current frame on a bad edit.
- CPU rendering for portable and headless workflows.
- Metal rendering and GPU pixel capture on supported macOS hosts.
- PNG screenshots, frame sequences, and standalone WebGPU HTML export.
- Textures from PNG files, and feedback from the previous frame.
- Typed parameters with defaults, ranges, steps, and an optional Twiddle panel.
- Built-in uniforms for time, frame, mouse, resolution, and fragment position.

## Installation

Add Glaze to your Gemfile:

~~~ruby
gem "glaze"
~~~

Then run:

~~~sh
bundle install
~~~

Or install the released gem:

~~~sh
gem install glaze
~~~

### Requirements

- Ruby 3.1 or newer.
- A C compiler for the CPU renderer and screenshot commands.
- Metal rendering requires macOS and a Metal-capable device.

## Quick Start

Run the included examples:

~~~sh
glaze run examples/plasma.rb
glaze shot examples/plasma.rb --time 1.5 --size 640x360 -o shot.png
glaze record examples/plasma.rb --seconds 2 --fps 30 -o frames
glaze record examples/plasma.rb --seconds 2 --fps 30 --gif -o plasma.gif
glaze record examples/plasma.rb --seconds 2 --fps 30 --apng -o plasma.apng
glaze export examples/plasma.rb plasma.html
~~~

`glaze new NAME` creates a starting point in `shaders/NAME.rb`, and `glaze COMMAND --help` lists the options of a command.

`glaze record` writes PNG frames by default. The `--gif` and `--apng` options stream an animation through the optional Flipbook gem; with either option, `-o` names the output file.

Run a fixed number of headless CPU frames:

~~~sh
glaze run examples/plasma.rb --renderer cpu --backend file --frames 2 --output-dir frames
~~~

## Tuning Parameters

While `glaze run` shows a window, press these keys:

| Key | Action |
|---|---|
| Tab, Down, Up | Select a parameter |
| Left, Right | Change the selected `float` or `int` parameter by its step |
| Space | Pause or resume time |
| R | Restart time |
| H | Show or hide the parameter display |
| S | Save the frame to `shots/` |

The CPU renderer shows the selected parameter in the window, and the Metal renderer prints it to the terminal. `glaze run --panel` adds sliders and uses the CPU renderer.

If an edited file has a mistake, the last working shader keeps running. The message with the line of the mistake appears in the terminal, and in the window with the CPU renderer.

Reloading the file keeps the tuned values. If you edit a default in the file, the new default replaces the tuned value.

Each screenshot stores the shader source and the parameter values. Continue from one with `--from-png`:

~~~sh
glaze run --from-png shots/plasma-20260926-120000.png
~~~

The screenshot of a shader with textures stores where the image files are, relative to the current directory. Run the command in the directory where you saved the screenshot.

Set parameters without editing the file with `--set`, which `run`, `shot`, `record` and `export` accept. Separate the components of a vector with commas:

~~~sh
glaze shot examples/plasma.rb --time 1.5 --set speed=2.5 -o fast.png
glaze export examples/plasma.rb plasma.html --set speed=2.5
~~~

Let a parameter change during a recording with `--sweep`. It moves evenly from the first value to the last one, also through values between them, so `0..4..0` ends where it starts:

~~~sh
glaze record examples/plasma.rb --seconds 4 --sweep speed=0..4..0 --gif -o sweep.gif
~~~

From Ruby, pass `params:`:

~~~ruby
definition = Glaze.load_file("examples/plasma.rb")
Glaze.capture(definition, "fast.png", time: 1.5, params: { speed: 2.5 })
Glaze.export_webgpu(definition, "plasma.html", params: { speed: 2.5 })
~~~

## Shader files

A shader file contains one <code>Glaze.shader</code> definition:

~~~ruby
Glaze.shader(:gradient) do
  params do
    float :speed, default: 1.0, range: 0.0..4.0
  end

  fragment do |point, resolution, uniforms|
    value = point.x / resolution.x + uniforms.time * uniforms.speed
    vec3(fract(value), 0.2, 0.4)
  end
end
~~~

Fragments use [RLSL syntax](https://github.com/rbgfx/rlsl#supported-syntax). Besides the parameters, the uniforms have `time` in seconds, `frame`, and `mouse`. `frame` counts from 0 in windows, recordings, and WebGPU pages, and starts again at 0 after pressing R.

Declare the types of a helper method in `functions`, and define it in `helpers`:

~~~ruby
Glaze.shader(:ripples) do
  params do
    float :density, default: 20.0, range: 1.0..60.0
  end

  functions do
    define :ripple, returns: :float, params: { distance: :float, phase: :float }
  end

  helpers do
    def ripple(distance, phase)
      sin(distance - phase) * 0.5 + 0.5
    end
  end

  fragment do |point, resolution, uniforms|
    p = (point * 2.0 - resolution) / resolution.y
    left = ripple(length(p + vec2(0.8, 0.0)) * uniforms.density, uniforms.time * 4.0)
    right = ripple(length(p - vec2(0.8, 0.0)) * uniforms.density, uniforms.time * 4.0)
    vec3(0.1, 0.4, 0.9) * (left + right) * 0.5
  end
end
~~~

A helper can also read parameters itself, as in `u.density`. The CPU and Metal renderers need a version of rlsl newer than 1.0.1 for that.

A texture parameter names a PNG file relative to the shader file:

~~~ruby
Glaze.shader(:textured) do
  params { texture :noise, file: "noise.png" }

  fragment do |point, resolution, uniforms|
    texture(uniforms.noise, point / resolution).rgb
  end
end
~~~

Textures work in WebGPU pages, which embed the image, and in the Metal renderer with metaco 0.3.0 or newer. The CPU renderer, and with it `glaze shot` and `glaze record`, needs a version of rlsl newer than 1.0.1 for them.

A feedback parameter is a texture that holds the previous frame, for trails and other effects that build up over time:

~~~ruby
Glaze.shader(:trails) do
  params { feedback :previous }

  fragment do |point, resolution, uniforms|
    trail = texture(uniforms.previous, (point + 0.5) / resolution).rgb * 0.95 - 1.0 / 255.0
    position = (point * 2.0 - resolution) / resolution.y
    center = vec2(cos(uniforms.time * 2.0), sin(uniforms.time * 3.0)) * 0.7
    glow = smoothstep(0.12, 0.08, length(position - center))
    max(trail, vec3(1.0, 0.6, 0.2) * glow)
  end
end
~~~

- Add 0.5 to the point to read the same pixel. Without it, the image drifts by half a pixel in each frame.
- The previous frame is black at the start and after pressing R. To draw a first image, test `uniforms.frame == 0`.
- Colors have 8 bits per channel. A trail that is only multiplied stops fading before it is black, so the example also subtracts one level.
- Feedback works in WebGPU pages, in the Metal renderer with metaco 0.3.0 or newer, and in the CPU renderer with a version of rlsl newer than 1.0.1.
- `glaze shot --time` first renders the frames before that time, at 60 frames per second.

## Development

~~~sh
bundle install
bundle exec rake verify
~~~

## Contributing

Bug reports and pull requests are welcome at [rbgfx/glaze](https://github.com/rbgfx/glaze).

## License

[MIT](LICENSE.txt)
