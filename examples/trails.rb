# frozen_string_literal: true

Glaze.shader :trails do
  params do
    feedback :previous
    float :fade, default: 0.95, range: 0.0..1.0, step: 0.01
  end

  fragment do |frag_coord, resolution, u|
    trail = texture(u.previous, (frag_coord + 0.5) / resolution).rgb * u.fade - 1.0 / 255.0
    point = (frag_coord * 2.0 - resolution) / resolution.y
    dot_position = vec2(cos(u.time * 2.0), sin(u.time * 3.0)) * 0.7
    glow = smoothstep(0.12, 0.08, length(point - dot_position))
    max(trail, vec3(1.0, 0.6, 0.2) * glow)
  end
end
