# frozen_string_literal: true

require "glaze"

# Conway's Game of Life. The buffer holds the cells, and the fragment colors them.
Glaze.shader(:life) do
  params do
    int :size, default: 4, range: 1..16
    color :alive, default: "#7dd3fc"
  end

  functions do
    define :cell, returns: :float, params: { index: :vec2, resolution: :vec2 }
  end

  helpers do
    def cell(index, resolution)
      grid = floor(resolution / float(u.size))
      # The edges of the world meet.
      wrapped = mod(index, grid)
      texture(u.cells, (wrapped * float(u.size) + 0.5) / resolution).r
    end
  end

  buffer :cells do |point, resolution, uniforms|
    index = floor(point / float(uniforms.size))
    if uniforms.frame == 0
      vec3(step(0.7, fract(sin(dot(index, vec2(12.9898, 78.233))) * 43_758.5453)))
    else
      neighbors = 0.0
      3.times do |x|
        3.times { |y| neighbors += cell(index + vec2(float(x) - 1.0, float(y) - 1.0), resolution) }
      end
      center = cell(index, resolution)
      neighbors -= center
      vec3(neighbors > 2.5 && neighbors < 3.5 || center > 0.5 && neighbors > 1.5 && neighbors < 2.5 ? 1.0 : 0.0)
    end
  end

  fragment do |point, resolution, uniforms|
    uniforms.alive * cell(floor(point / float(uniforms.size)), resolution)
  end
end
