# frozen_string_literal: true

# A ball and a ring above a floor. Each pixel walks along a ray, as far as nothing can be in the way.
Glaze.shader :scene do
  params do
    color :ball, default: "#f97316"
    float :blend, default: 0.35, range: 0.01..1.0, step: 0.01
  end

  functions do
    define :distance_to, returns: :float, params: { p: :vec3 }
    define :march, returns: :float, params: { origin: :vec3, direction: :vec3, far: :float }
    define :normal_at, returns: :vec3, params: { p: :vec3 }
  end

  helpers do
    # The distance from a point to the nearest surface. Change this to change the scene.
    def distance_to(p)
      sphere = length(p - vec3(0.0, 1.0 + 0.5 * sin(u.time), 0.0)) - 0.6
      ring = length(vec2(length(p.xz) - 1.1, p.y - 0.8)) - 0.18
      # Lets the ball and the ring melt together.
      share = clamp(0.5 + 0.5 * (ring - sphere) / u.blend, 0.0, 1.0)
      shape = mix(ring, sphere, share) - u.blend * share * (1.0 - share)
      min(shape, p.y)
    end

    def march(origin, direction, far)
      travelled = 0.02
      80.times do
        step_size = distance_to(origin + direction * travelled)
        break if step_size < 0.001 || travelled > far
        travelled += step_size
      end
      travelled
    end

    def normal_at(p)
      e = vec2(0.001, 0.0)
      normalize(vec3(
        distance_to(p + e.xyy) - distance_to(p - e.xyy),
        distance_to(p + e.yxy) - distance_to(p - e.yxy),
        distance_to(p + e.yyx) - distance_to(p - e.yyx)
      ))
    end
  end

  fragment do |frag_coord, resolution, u|
    point = (frag_coord * 2.0 - resolution) / resolution.y
    angle = u.time * 0.3
    eye = vec3(4.0 * sin(angle), 2.6, 4.0 * cos(angle))
    forward = normalize(vec3(0.0, 0.8, 0.0) - eye)
    right = normalize(cross(forward, vec3(0.0, 1.0, 0.0)))
    direction = normalize(forward * 2.0 + right * point.x + cross(right, forward) * point.y)
    sky = mix(vec3(0.75, 0.85, 0.95), vec3(0.3, 0.5, 0.8), clamp(direction.y + 0.3, 0.0, 1.0))

    travelled = march(eye, direction, 20.0)
    color = sky
    if travelled < 20.0
      hit = eye + direction * travelled
      normal = normal_at(hit)
      sun = normalize(vec3(0.6, 0.8, 0.3))
      surface = u.ball
      surface = vec3(0.35 + 0.3 * mod(floor(hit.x) + floor(hit.z), 2.0)) if hit.y < 0.01
      light = max(dot(normal, sun), 0.0)
      light *= 0.15 if march(hit + normal * 0.01, sun, 6.0) < 6.0
      color = surface * (light + vec3(0.25, 0.3, 0.4) * (0.6 + 0.4 * normal.y))
      color = mix(color, sky, smoothstep(8.0, 20.0, travelled))
    end
    vec3(sqrt(color.x), sqrt(color.y), sqrt(color.z))
  end
end
