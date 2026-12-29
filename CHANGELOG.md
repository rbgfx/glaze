# Changelog

## 0.8.1 - 2026-12-30

- Print errors of the command also with `RUBYOPT=-W0`, which turns warnings off.
- Explain a name or a path in place of a shader in `Glaze.capture`.

## 0.8.0 - 2026-12-28

- Record an APNG in several processes, up to three times as fast. It needs Flipbook 0.11.0.
- Write a page to the standard output with `glaze export shader.rb -`, and explain empty values and infinite times.
- Start with a copy of an example with `glaze new planet --from scene`. The new example `scene` shows how to draw a 3D scene with shadows.
- Write code for Shadertoy with `glaze export shader.rb shader.glsl`, also for shaders with buffers and feedback. It needs rlsl 1.7.0 or newer.
- Run a shader in the terminal with `glaze run shader.rb --backend terminal`, for example over SSH. It needs RBGL 1.5.0 or newer.
- Write a PNG to the standard output with `glaze shot … -o -`, for example for `| termvas view -`, which shows it in the terminal.
- Point to `-o` in `glaze shot shader.rb image.png`. The name was ignored.
- End without blank lines when Ctrl-C stops `glaze record` while it writes a GIF.
- Add RBS signatures, which were empty.

## 0.7.0 - 2026-12-26

- `glaze record -o plasma.gif` writes a GIF, and `-o plasma.apng` an APNG, also without `--gif` or `--apng`. Until now, it made a folder with that name.
- Save images of shaders with comments such as `# 色` where no locale is set, as in cron jobs and containers. `glaze shot` stopped with an error.
- Name the valid values when an option has an unknown one.

## 0.6.0 - 2026-12-26

- `glaze run` loads a texture again when its file is saved.
- Turn photos upright when they are used as a texture. Photos from a phone lay on their side.

## 0.5.0 - 2026-12-25

- Draw in several steps with `buffer :name do ... end`, as with Buffer A to D of Shadertoy: for blurs, simulations, and games of life. The new `examples/life.rb` shows one.

## 0.4.0 - 2026-12-25

- Smooth the edges of shapes with `--antialias` in `glaze shot` and `glaze record`, and with `antialias: true` in `Glaze.capture`.

## 0.3.0 - 2026-12-25

- Declare colors with `color :sky, default: "#203060"`, a `vec3` that the panel shows as sliders and exported pages show as a color picker. `--set sky=#ff8800` and `--sweep sky=#000000..#ffffff` accept hex codes too.
- Compile a fragment without block parameters, as in `fragment { vec3(1.0, 0.0, 0.0) }`, which failed with a stack trace.
- Name the default and the way out when it is outside of `range:`, as for `float :speed, range: 1.0..4.0`, which starts at 0.0.
- Save shaders that a script defines itself with `Glaze.capture`. It failed with an error about `/` or `vec3`, unless the shader came from `Glaze.load_file`.
- Load without warnings when Ruby runs with `-w`, as `rake test` does.

## 0.2.0 - 2026-12-24

- Set parameters from the command line with `--set NAME=VALUE` in `run`, `shot`, `record` and `export`, or with `params:` in `Glaze.run_file` and `Glaze.export_webgpu`.
- Describe the commands with `glaze --help` and `glaze COMMAND --help`, and print the version with `glaze --version`.
- Report mistakes on the command line and in shader files as one message instead of a stack trace, with the line of the shader file. `RUBYOPT=-d` keeps the trace.
- Accept options before the shader file in every command, and reject malformed `--size` values.
- Restore the tuned parameters of a screenshot with `glaze run --from-png`.
- Render CPU frames directly as RGBA. A frame takes a half to a third of the time in `glaze run --renderer cpu`.
- Parse the watched shader only when its contents change instead of on every frame.
- Reload when an edit only joins or splits lines and that changes the expression.
- Use every `functions` and `helpers` block of a shader instead of only the last one.
- Save the displayed frame, with its mouse position and frame number, when `s` is pressed.
- Print the selected parameter to the terminal with the Metal renderer, which has no parameter display.
- Use the CPU renderer for `glaze run --panel`, which showed no panel with Metal.
- Keep the session running when a screenshot cannot be saved.
- Keep the last good frame when a reloaded shader raises `LoadError`.
- Load a shader whose file name matches a Ruby library, such as `logger.rb`.
- Keep tuned parameters and the selected parameter across reloads. An edited default replaces the tuned value.
- Keep adjusted parameters inside exclusive ranges and inside fractional ranges of `int` parameters.
- Render texture params with the CPU renderer, and so in `glaze shot` and `glaze record`, with rlsl versions newer than 1.0.1.
- Read the previous frame with a `feedback` param, for trails and other effects that build up. It works in WebGPU pages, in the Metal renderer with metaco 0.3.0 or newer, and in the CPU renderer with an rlsl version newer than 1.0.1.
- Use the CPU renderer in windows, or report the version that is needed, when the installed metaco has no textures.
- Find texture files relative to the current directory instead of its parent for shaders that `Glaze.load_file` did not load.
- Find the textures of a screenshot with `glaze run --from-png`, which looked for them in the temporary directory.
- Write the PNG frames of `glaze record` on every core, which takes about a quarter of the time on 12 cores.
- Write the GIF of `glaze record --gif` on every core, and with YJIT on Ruby 3.3 or newer. A plasma recording takes about a fifth of the time on 12 cores, and the file is the same.
- Hide texture params, which cannot be tuned, from the parameter display and the panel.
- Draw exported WebGPU pages whose shader uses no uniforms, such as `examples/gradient.rb` and new files from `glaze new`, and pages with textures. Both stayed black.
- Show WebGPU errors in exported pages.
- Count `frame` from 0 in windows, as recordings and WebGPU pages do. Windows started at 1, so a shader that drew its first image with `frame == 0` stayed black there.
- Accept `helpers(:ruby)` and `fragment(:ruby)`, as RLSL's documentation writes them.
- Name the file and line of mistakes in `functions`, and of all mistakes in a shader file below a symlink. Syntax errors name the file once.
- List the parameters of the shader after an unknown name, and the range after a value outside it.
- Show the current frame of `glaze record` in a terminal.
- Keep the shader without an error when an editor empties the file before writing it.
- Change parameters during a recording with `glaze record --sweep NAME=FROM..TO`, also through several values as in `0..4..0`.
- Show the whole message of a failed reload in the window, which cut off the line of the mistake, and name the file as it was given.
- Correct the shader examples in the README and on the project page, which did not compile.

## [0.1.2] - 2026-09-26

- Prevent `glaze new` from overwriting an existing shader.
- Reject non-finite shader uniform defaults.

## [0.1.1] - 2026-09-25

- Make the shared WebGPU runner available in the installed gem.
- Stream recorded shader frames to GIF or APNG with the optional Flipbook gem.

## [0.1.0] - 2026-09-23

- Initial release.
