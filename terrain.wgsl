// The lattice hash, shared by every terrain kernel. Prepended to the noise
// and erosion shader sources at module-creation time (see noise.rs) so there
// is exactly one copy of it, matching burysu-core/src/terrain.rs::lattice
// op-for-op — integer mixing only, so CPU and GPU agree bit for bit.
//
// NB: WGSL requires parentheses when mixing '*' with '^'. naga (native)
// accepts the unparenthesized form but Dawn (every browser) rejects it —
// keep this strict-parseable.
fn lattice(x: i32, y: i32, seed: u32) -> f32 {
  var h: u32 = (bitcast<u32>(x) * 0x8da6b343u)
             ^ (bitcast<u32>(y) * 0xd8163841u)
             ^ (seed * 0xcb1ab31fu);
  h ^= h >> 13u;
  h *= 0x7feb352du;
  h ^= h >> 15u;
  h *= 0x846ca68bu;
  h ^= h >> 16u;
  // Reciprocal multiply, not division: 2^-24 is exactly representable, and
  // WGSL only guarantees division to 2.5 ULP. See the Rust twin.
  return f32(h & 0x00ffffffu) * (1.0 / 16777216.0);
}
// Reading the sky-view table. Prepended to every shader that needs sky light,
// so there is exactly one copy of the coordinate mapping — the table's
// producer (`atmosphere.wgsl`) and its consumers must agree exactly, and the
// failure mode of not agreeing is a sky that is subtly wrong everywhere with
// nothing obviously broken to point at.
//
// The texture is passed in rather than referenced by name because each shader
// binds it at a different index.

const SKYVIEW_PI: f32 = 3.14159265;
/// Model radiance → display. The model's unit is "sun irradiance = 1", in
/// which a clear zenith lands near 0.03.
const SKY_EXPOSURE: f32 = 9.0;

fn skyview_uv(dir: vec3<f32>, sun: vec3<f32>) -> vec2<f32> {
    let up = vec3<f32>(0.0, 1.0, 0.0);
    var forward = sun - up * sun.y;
    if (length(forward) < 1e-4) {
        forward = vec3<f32>(1.0, 0.0, 0.0);
    }
    forward = normalize(forward);
    let side = cross(up, forward);
    let flat_d = dir - up * dir.y;
    var azimuth = 0.0;
    if (length(flat_d) > 1e-5) {
        let f = normalize(flat_d);
        azimuth = atan2(abs(dot(f, side)), dot(f, forward));
    }
    // Square-root warp about the horizon: that is where all the variation is,
    // and a linear axis spends most of its resolution on empty blue.
    let cos_view = clamp(dir.y, -1.0, 1.0);
    let s = sign(cos_view) * sqrt(abs(cos_view));
    return vec2<f32>(clamp(azimuth / SKYVIEW_PI, 0.0, 1.0), clamp(s * 0.5 + 0.5, 0.0, 1.0));
}

fn sample_skyview(tex: texture_2d<f32>, dir: vec3<f32>, sun: vec3<f32>) -> vec3<f32> {
    let uv = skyview_uv(dir, sun);
    let dim = vec2<f32>(textureDimensions(tex));
    let p = clamp(uv, vec2<f32>(0.0), vec2<f32>(1.0)) * (dim - 1.0);
    let i = vec2<i32>(floor(p));
    let f = p - floor(p);
    let last = vec2<i32>(dim) - vec2<i32>(1);
    let a = clamp(i, vec2<i32>(0), last);
    let b = clamp(i + vec2<i32>(1), vec2<i32>(0), last);
    let t00 = textureLoad(tex, vec2<i32>(a.x, a.y), 0).rgb;
    let t10 = textureLoad(tex, vec2<i32>(b.x, a.y), 0).rgb;
    let t01 = textureLoad(tex, vec2<i32>(a.x, b.y), 0).rgb;
    let t11 = textureLoad(tex, vec2<i32>(b.x, b.y), 0).rgb;
    return mix(mix(t00, t10, f.x), mix(t01, t11, f.x), f.y);
}

/// Sky light arriving at a surface facing `n`.
///
/// One table read, in the direction the surface faces. It is not a cosine-
/// weighted integral over the hemisphere — that would want a second table —
/// but it carries the thing the hemisphere lerp it replaces could not: the sky
/// is *brighter towards the sun*, so a slope facing the sunset is lit warm and
/// the one behind it is lit blue, which is most of what makes late light look
/// like late light.
fn sky_light(tex: texture_2d<f32>, n: vec3<f32>, sun: vec3<f32>) -> vec3<f32> {
    // Tilted up: a surface sees the sky above its own plane, not the sliver
    // along it, and sampling exactly along the normal of a vertical wall reads
    // the horizon band, which is the brightest part of the sky.
    let d = normalize(n + vec3<f32>(0.0, 0.55, 0.0));
    return sample_skyview(tex, d, sun) * SKY_EXPOSURE;
}
// Everything between the eye and the ground, and everything behind it: the
// dome with what hangs in it, clouds and their shadows, mist, and falling
// weather. Prepended to every shader that draws the world, the final renderer
// included, so the live view and the render cannot disagree about where the
// moon is. Needs skyview.wgsl.
//
// The environment table is passed in because each shader binds it at a
// different index. Its texels, from `Renderer::write_environment`:
//   12 mist, mist height, ambient, sun size
//   13 stars, moon, aurora, rainbow
//   14 halo, high clouds, cloud shadows, snow cover
//   15 rain, snow
//   16 what the palette does to its plants (rgb)
//
// NB strict-WGSL: parenthesize '*' mixed with '^' (Dawn rejects otherwise).

fn env_at(env: texture_2d<f32>, i: i32) -> vec4<f32> {
    return textureLoad(env, vec2<i32>(i, 0), 0);
}

fn cloud_hash(p: vec2<i32>) -> f32 {
    var h: u32 = (bitcast<u32>(p.x) * 0x8da6b343u) ^ (bitcast<u32>(p.y) * 0xd8163841u);
    h ^= h >> 13u;
    h *= 0x7feb352du;
    h ^= h >> 16u;
    return f32(h & 0x00ffffffu) / f32(0x01000000u);
}

fn cloud_noise(p: vec2<f32>) -> f32 {
    let i = vec2<i32>(floor(p));
    let f = fract(p);
    let u = f * f * (3.0 - 2.0 * f);
    return mix(
        mix(cloud_hash(i), cloud_hash(i + vec2<i32>(1, 0)), u.x),
        mix(cloud_hash(i + vec2<i32>(0, 1)), cloud_hash(i + vec2<i32>(1, 1)), u.x), u.y);
}

// How much cloud there is at a point of the layer. `c` is env texel 5:
// time, coverage, scale, softness.
fn cloud_cover(uv: vec2<f32>, c: vec4<f32>) -> f32 {
    let softness = max(c.w, 0.02);
    var amp = 0.55;
    var freq = 1.0;
    var n = 0.0;
    for (var o = 0; o < 4; o++) {
        n += amp * cloud_noise(uv * freq + f32(o) * 17.0);
        amp *= 0.5;
        freq *= 2.1;
    }
    return smoothstep(1.0 - c.y - softness, 1.0 - c.y + softness, n);
}

fn cloud_drift(t: f32) -> vec2<f32> {
    return vec2<f32>(t * 0.008, t * 0.003);
}

// How much sun gets past the clouds to a point. The layer is seen as if it
// were endless, but the map is two units across, so the shadows use their own
// scale: one that puts a few of them on it.
fn cloud_light(env: texture_2d<f32>, p: vec3<f32>, t: f32) -> f32 {
    let amount = env_at(env, 14).z;
    if (amount <= 0.0) { return 1.0; }
    let c = env_at(env, 5);
    let s = normalize(env_at(env, 0).xyz);
    let along = p.xz - s.xz / max(s.y, 0.15) * p.y;
    let uv = along * 1.3 * max(c.z, 0.05) + cloud_drift(t) * 4.0;
    return 1.0 - amount * 0.85 * cloud_cover(uv, c);
}

// Snow lying on a surface that faces `up` (its normal's y).
fn snow_on(env: texture_2d<f32>, up: f32, p: vec3<f32>) -> f32 {
    let cover = env_at(env, 14).w;
    let sea = env_at(env, 6);
    if (cover <= 0.0 || (sea.y >= 0.0 && p.y < sea.y * sea.w)) { return 0.0; }
    let patchy = cloud_noise(p.xz * 9.0) * 0.65 + cloud_noise(p.xz * 31.0) * 0.35;
    let need = mix(1.04, 0.42, cover) + (patchy - 0.5) * 0.22;
    return smoothstep(need - 0.07, need + 0.07, up) * smoothstep(0.0, 0.1, cover);
}
const SNOW: vec3<f32> = vec3<f32>(0.78, 0.83, 0.90);

// ---- mist -----------------------------------------------------------------
// Fog whose density falls off with height, integrated exactly along the ray.
fn mist_kept(env: texture_2d<f32>, eye: vec3<f32>, dir: vec3<f32>, len: f32, t: f32) -> f32 {
    let e = env_at(env, 12);
    if (e.x <= 0.0) { return 1.0; }
    let sea = env_at(env, 6);
    let base = max(sea.y, 0.0) * sea.w;
    let h = max(e.y, 0.01);
    let y0 = max(eye.y - base, 0.0);
    let x = clamp(dir.y * len / h, -40.0, 40.0);
    var run = len;
    if (abs(x) > 1e-3) {
        run = len * (1.0 - exp(-x)) / x;
    }
    // Banks, drifting. One look, at the far end: enough to stop it being flat.
    let q = eye.xz + dir.xz * min(len, 6.0);
    // Not on the sky, where that end is the same for a whole column of pixels.
    let bank = 1.0 + (cloud_noise(q * 3.1 + vec2<f32>(t * 0.05, t * 0.02)) - 0.5)
        * 0.9 * (1.0 - smoothstep(3.0, 7.0, len));
    return exp(-3.5 * e.x * bank * exp(-y0 / h) * run);
}

fn mist_color(env: texture_2d<f32>, dir: vec3<f32>) -> vec3<f32> {
    let s = env_at(env, 0);
    let toward = max(dot(dir, normalize(s.xyz)), 1e-4);
    let day = smoothstep(-0.1, 0.05, normalize(s.xyz).y);
    return env_at(env, 1).rgb
        + env_at(env, 4).rgb * (s.w * day * (0.05 + 0.35 * pow(toward, 6.0)));
}

// A colour seen at `p` from `eye`, with the mist between them.
fn through_mist(env: texture_2d<f32>, color: vec3<f32>, eye: vec3<f32>, p: vec3<f32>, t: f32) -> vec3<f32> {
    let to = p - eye;
    let len = max(length(to), 1e-5);
    let dir = to / len;
    return mix(mist_color(env, dir), color, mist_kept(env, eye, dir, len, t));
}

// Light from the whole sky on a surface facing `n`: the air's own, and what
// the night has instead.
fn air_light(env: texture_2d<f32>, table: texture_2d<f32>, n: vec3<f32>, s: vec3<f32>) -> vec3<f32> {
    let e = env_at(env, 13);
    let night = select(1.0 - smoothstep(-0.12, 0.05, s.y), 1.0, moon_is_light(env_at(env, 0)));
    let glow = vec3<f32>(0.020, 0.024, 0.034) * e.x + vec3<f32>(0.085, 0.10, 0.14) * e.y
        + vec3<f32>(0.03, 0.22, 0.12) * e.z;
    return (sky_light(table, n, s) + glow * (night * (0.65 + 0.35 * n.y))) * env_at(env, 12).z;
}

// ---- things in the sky ------------------------------------------------------
fn star_light(d: vec3<f32>, t: f32) -> vec3<f32> {
    // A grid on the cube round the eye: even enough, and no pole to pinch at.
    let a = abs(d);
    var uv = vec2<f32>(d.y, d.z) / a.x;
    var face = select(0, 1, d.x > 0.0);
    if (a.y >= a.x && a.y >= a.z) {
        uv = vec2<f32>(d.x, d.z) / a.y;
        face = 2;
    } else if (a.z > a.x) {
        uv = vec2<f32>(d.x, d.y) / a.z;
        face = select(3, 4, d.z > 0.0);
    }
    let q = uv * 85.0;
    let cell = vec2<i32>(floor(q)) + vec2<i32>(face * 977, face * 353);
    let own = cloud_hash(cell);
    if (own < 0.72) { return vec3<f32>(0.0); }
    let at = vec2<f32>(cloud_hash(cell + vec2<i32>(51, 7)), cloud_hash(cell + vec2<i32>(13, 89))) * 0.7 + 0.15;
    let off = length(fract(q) - at);
    let big = (own - 0.72) / 0.28;
    let bright = 0.18 + 1.6 * big * big * big * big;
    let twinkle = 0.8 + 0.2 * sin(t * (2.0 + own * 5.0) + own * 80.0);
    let hue = cloud_hash(cell + vec2<i32>(29, 31));
    return mix(vec3<f32>(1.0, 0.82, 0.66), vec3<f32>(0.72, 0.84, 1.0), hue)
        * (bright * twinkle * (1.0 - smoothstep(0.05, 0.10 + 0.10 * big, off)));
}

// A light this dim is not the sun, it is the moon, and the moon is then drawn
// where the light comes from. Otherwise it stands across the sky from the sun.
fn moon_is_light(sun: vec4<f32>) -> bool {
    return sun.w < 0.2 && sun.y > 0.0;
}

// Colour and coverage.
fn moon_disc(d: vec3<f32>, sun: vec4<f32>) -> vec4<f32> {
    let s = normalize(sun.xyz);
    var m = s;
    if (!moon_is_light(sun)) {
        m = normalize(vec3<f32>(-s.x, 0.0, -s.z) + vec3<f32>(0.0, 0.42, 1e-5));
    }
    let away = dot(d, m);
    if (away < 0.96) { return vec4<f32>(0.0); }
    let right = normalize(cross(vec3<f32>(0.0, 1.0, 1e-4), m));
    let q = vec2<f32>(dot(d, right), dot(d, cross(m, right))) / 0.034;
    let r2 = dot(q, q);
    let disc = 1.0 - smoothstep(0.94, 1.02, r2);
    let seas = smoothstep(0.42, 0.66, cloud_noise(q * 1.7 + 5.3) * 0.7 + cloud_noise(q * 5.1) * 0.3);
    let limb = sqrt(max(1.0 - r2, 0.0));
    let face = vec3<f32>(0.95, 0.94, 0.88) * (0.62 + 0.38 * limb) * mix(1.0, 0.62, seas);
    let ring = vec3<f32>(0.50, 0.58, 0.72) * (0.22 * exp(-max(sqrt(r2) - 1.0, 0.0) * 0.75));
    return vec4<f32>(mix(ring, face, disc), disc);
}

fn aurora_light(d: vec3<f32>, t: f32) -> vec3<f32> {
    if (d.y < 0.04) { return vec3<f32>(0.0); }
    var out = vec3<f32>(0.0);
    // Sheets of light, thin in one direction, stacked upwards.
    for (var i = 0; i < 14; i++) {
        let k = (f32(i) + cloud_hash(vec2<i32>(d.xz * 700.0))) / 14.0;
        let p = d.xz / (d.y + 0.12) * (0.75 + 0.55 * k);
        let bend = cloud_noise(p * 0.9 + vec2<f32>(t * 0.03, 3.7)) * 2.6;
        let fold = cloud_noise(vec2<f32>(p.x * 0.7 + bend, p.y * 1.9 - bend + t * 0.02) * 1.5);
        let sheet = pow(max(1.0 - abs(fold * 2.0 - 1.0), 1e-4), 9.0);
        let rays = 0.55 + 0.45 * cloud_noise(vec2<f32>((p.x + p.y) * 11.0, t * 0.25));
        let tint = mix(vec3<f32>(0.10, 1.0, 0.42), vec3<f32>(0.55, 0.16, 0.85), smoothstep(0.25, 1.0, k));
        out += tint * (sheet * rays * exp(-k * 2.2));
    }
    return out * 0.21 * smoothstep(0.04, 0.22, d.y);
}

fn rainbow_light(d: vec3<f32>, s: vec3<f32>) -> vec3<f32> {
    let angle = degrees(acos(clamp(-dot(d, s), -1.0, 1.0)));
    // Red outside at 42.4, violet inside at 40.6; the second bow is wider,
    // fainter and the other way round.
    let x = vec2<f32>((angle - 40.2) / 2.6, (53.6 - angle) / 3.4);
    var out = vec3<f32>(0.0);
    for (var i = 0; i < 2; i++) {
        let v = select(x.y, x.x, i == 0);
        let band = max(vec3<f32>(1.0) - abs(vec3<f32>(v) - vec3<f32>(0.80, 0.52, 0.22)) / vec3<f32>(0.26, 0.26, 0.28), vec3<f32>(0.0));
        out += band * select(0.3, 1.0, i == 0);
    }
    // Rain sends light back inside the bow, which is why it looks brighter.
    return out * 0.34 + vec3<f32>(0.05) * (1.0 - smoothstep(38.0, 41.0, angle));
}

// Everything behind the landscape, looking along `d` from `eye`. `disc` off
// leaves the sun itself out, for a renderer that samples it separately.
fn dome(env: texture_2d<f32>, table: texture_2d<f32>, eye: vec3<f32>, d: vec3<f32>, t: f32, disc: bool) -> vec3<f32> {
    let sun = env_at(env, 0);
    let s = normalize(sun.xyz);
    let horizon = env_at(env, 2).rgb;
    let sun_color = env_at(env, 4).rgb;
    let clouds = env_at(env, 5);
    let e12 = env_at(env, 12);
    let e13 = env_at(env, 13);
    let e14 = env_at(env, 14);

    // Below the horizon the table is black, because the ray hits the planet,
    // but the dome is what you see *behind* the ground and the sea, and what
    // is there is the horizon sky. So the sample is clamped to the horizon.
    let flat_d = normalize(vec3<f32>(d.x, max(d.y, 0.0), d.z) + vec3<f32>(0.0, 1e-6, 0.0));
    var col = sample_skyview(table, flat_d, s) * SKY_EXPOSURE;

    let above = smoothstep(-0.02, 0.10, d.y);
    let dark = 1.0 - smoothstep(0.02, 0.30, max(col.r, max(col.g, col.b)));
    var moon = vec4<f32>(0.0);
    if (e13.y > 0.0) {
        moon = moon_disc(d, sun) * (e13.y * above);
    }
    if (e13.x > 0.0 && dark > 0.0 && d.y > -0.02) {
        col += star_light(d, t) * (e13.x * dark * above * (1.0 - moon.w));
    }
    if (e13.z > 0.0) {
        col += aurora_light(d, t) * (e13.z * (0.25 + 0.75 * dark));
    }
    col += moon.rgb;

    let toward = max(dot(d, s), 1e-8);
    // Colour of a cloud: what lights it is the sun, when there is one.
    let day = clamp(sun.w * 2.2, 0.0, 1.0) * mix(0.18, 1.0, smoothstep(-0.18, 0.02, s.y));
    if (e14.y > 0.0 && d.y > 0.02) {
        // Ice cloud, far above the rest and combed out by the wind.
        let p = d.xz / (d.y + 0.05) * 0.30 + cloud_drift(t) * 0.4;
        let q = vec2<f32>(p.x * 0.8 + p.y * 0.6, p.y * 0.8 - p.x * 0.6);
        let bend = cloud_noise(q * 1.3) * 1.4;
        let comb = cloud_noise(vec2<f32>(q.x * 1.6 + bend, q.y * 9.0 + bend * 3.0)) * 0.6
            + cloud_noise(vec2<f32>(q.x * 4.3, q.y * 27.0 + bend * 5.0)) * 0.4;
        let where_ = smoothstep(0.30, 0.75, cloud_noise(q * 0.9 + 9.0));
        let veil = smoothstep(0.35, 0.85, comb) * where_ * e14.y * smoothstep(0.02, 0.18, d.y) * 0.75;
        col = mix(col, (sun_color * 0.85 + 0.15) * max(day, 0.05), veil);
    }

    // The main layer: value noise on a virtual plane, wind-scrolled, faded out
    // towards the horizon.
    if (d.y > 0.02 && clouds.y > 0.01) {
        let uv = d.xz / d.y * (0.35 * 0.8 * max(clouds.z, 0.05)) + cloud_drift(t);
        let cover = cloud_cover(uv, clouds) * smoothstep(0.02, 0.15, d.y);
        let lit = mix(horizon, sun_color * 0.9 + vec3<f32>(0.1), 0.6) * max(day, 0.08);
        col = mix(col, lit, cover * 0.85);
    }

    if (e14.x > 0.0) {
        // The 22 degree halo: sharp and reddish inside, fading outwards.
        let angle = degrees(acos(min(toward, 1.0)));
        let ring = smoothstep(vec3<f32>(20.6, 21.0, 21.4), vec3<f32>(22.0, 22.4, 22.8), vec3<f32>(angle))
            * exp(-max(angle - 22.2, 0.0) * 0.42);
        col += ring * sun_color * (e14.x * sun.w * day * 0.28 * above);
    }
    if (e13.w > 0.0 && s.y > 0.0) {
        col += rainbow_light(d, s) * sun_color * (e13.w * sun.w * day * smoothstep(-0.12, 0.02, d.y));
    }

    // The disc, a tight glow and broad forward scatter.
    if (!(e13.y > 0.0 && moon_is_light(sun))) {
        var glow = pow(toward, 180.0) * 0.5 + pow(toward, 8.0) * 0.08;
        if (disc) {
            let size = max(e12.w, 0.05);
            glow += smoothstep(1.0 - 0.0006 * size, 1.0 - 0.0001 * size, toward) * 3.0;
        }
        col += sun_color * sun.w * glow;
    }

    if (e12.x > 0.0) {
        // To the ground if it is looking down, else as good as for ever.
        let len = select(60.0, min(max(eye.y, 0.0) / max(-d.y, 1e-4), 60.0), d.y < 0.0);
        col = mix(mist_color(env, d), col, mist_kept(env, eye, d, len, t));
    }
    return col;
}

// ---- falling weather --------------------------------------------------------
// Drops and flakes on nested cylinders round the eye. Colour, and how much of
// what is behind it is covered.
fn weather(env: texture_2d<f32>, d: vec3<f32>, t: f32) -> vec4<f32> {
    let e = env_at(env, 15);
    if (e.x <= 0.0 && e.y <= 0.0) { return vec4<f32>(0.0); }
    let around = atan2(d.x, d.z) / 6.2831853 + 0.5;
    let up = d.y / max(length(d.xz), 0.2);
    var cover = 0.0;
    for (var i = 0; i < 5; i++) {
        let k = f32(i);
        if (e.x > 0.0) {
            let across = floor(150.0 * pow(1.45, k));
            let lean = up * 0.03 * across;
            let u = around * across + lean;
            let col = i32(floor(u));
            let wrap = col - i32(across) * i32(floor(f32(col) / across));
            let own = cloud_hash(vec2<i32>(wrap, i * 131));
            let v = up * (2.2 + k * 0.7) + t * (5.0 + 2.0 * own) + own * 41.0;
            let here = cloud_hash(vec2<i32>(wrap + i * 57, i32(floor(v))));
            let thin = 1.0 - smoothstep(0.03, 0.10, abs(fract(u) - 0.5));
            let long_ = smoothstep(0.0, 0.25, fract(v)) * (1.0 - smoothstep(0.30, 0.55, fract(v)));
            cover += thin * long_ * step(1.0 - e.x * 0.75, here) * (0.34 - 0.04 * k);
        }
        if (e.y > 0.0) {
            let across = floor(46.0 * pow(1.5, k));
            let sway = sin(t * 0.7 + k * 2.1) * 0.25;
            let q = vec2<f32>(around * across + sway, up * across / 6.2831853 + t * (0.9 + 0.25 * k));
            let cell = vec2<i32>(floor(q));
            let wrap = cell.x - i32(across) * i32(floor(f32(cell.x) / across));
            let id = vec2<i32>(wrap + i * 211, cell.y);
            let at = vec2<f32>(cloud_hash(id), cloud_hash(id + vec2<i32>(7, 91))) * 0.6 + 0.2;
            let r = 0.05 + 0.08 * cloud_hash(id + vec2<i32>(37, 3));
            let flake = 1.0 - smoothstep(r * 0.35, r, length(fract(q) - at));
            cover += flake * step(1.0 - e.y * 0.85, cloud_hash(id + vec2<i32>(17, 53))) * (0.95 - 0.12 * k);
        }
    }
    let s = env_at(env, 0);
    let light = env_at(env, 1).rgb * 1.25 + env_at(env, 4).rgb * (s.w * 0.22) + vec3<f32>(0.02);
    return vec4<f32>(light, clamp(cover, 0.0, 0.9));
}
// Object finishes (burysu-core/src/finish.rs), evaluated once and used twice:
// prepended to both mesh.wgsl and trace.wgsl, so the live view and the final
// render cannot disagree about where a vein of marble runs. Needs
// lattice.wgsl.
//
// NB strict-WGSL: parenthesize '*' mixed with '^' (Dawn rejects otherwise).

struct Finish {
    a: vec4<f32>, // colour rgb, pattern id
    b: vec4<f32>, // accent rgb, pattern scale
    c: vec4<f32>, // metallic, roughness, transparency, ior
    d: vec4<f32>, // bump, glow, selected, 1 = has a finish
};

fn finish_noise(p: vec3<f32>, seed: u32) -> f32 {
    let i = floor(p);
    let f = p - i;
    let u = f * f * (3.0 - 2.0 * f);
    let x = i32(i.x);
    let y = i32(i.y);
    let s0 = seed + (bitcast<u32>(i32(i.z)) * 0x9e3779b9u);
    let s1 = s0 + 0x9e3779b9u;
    let lo = mix(
        mix(lattice(x, y, s0), lattice(x + 1, y, s0), u.x),
        mix(lattice(x, y + 1, s0), lattice(x + 1, y + 1, s0), u.x), u.y);
    let hi = mix(
        mix(lattice(x, y, s1), lattice(x + 1, y, s1), u.x),
        mix(lattice(x, y + 1, s1), lattice(x + 1, y + 1, s1), u.x), u.y);
    return mix(lo, hi, u.z);
}

fn finish_fbm(p: vec3<f32>, seed: u32) -> f32 {
    return finish_noise(p, seed) * 0.533
        + finish_noise(p * 2.03 + 7.1, seed + 1u) * 0.267
        + finish_noise(p * 4.09 + 3.7, seed + 2u) * 0.133
        + finish_noise(p * 8.21 + 1.3, seed + 3u) * 0.067;
}

// How much accent there is at a point, 0..1. `q` is the object's own space at
// world size, already multiplied by the pattern frequency.
fn finish_mix(kind: i32, q: vec3<f32>) -> f32 {
    switch kind {
        case 1: { // marble: a wave folded by turbulence, thinned into veins
            let w = q.x * 1.1 + q.y * 0.8 + q.z * 0.5 + finish_fbm(q * 1.1, 11u) * 6.5;
            let v = 1.0 - abs(sin(w));
            return clamp(v * v * v + (finish_fbm(q * 2.3, 17u) - 0.5) * 0.25, 0.0, 1.0);
        }
        case 2: { // granite: three grain sizes of speckle
            let coarse = smoothstep(0.52, 0.66, finish_noise(q * 9.0, 23u));
            let fine = smoothstep(0.60, 0.72, finish_noise(q * 21.0, 29u));
            return clamp(coarse * 0.75 + fine * 0.5, 0.0, 1.0);
        }
        case 3: { // wood: rings about the upright axis, plus long grain
            let warp = finish_noise(q * vec3<f32>(1.2, 0.35, 1.2), 31u);
            let r = length(q.xz + vec2<f32>(0.7, 0.3)) * 5.0 + warp * 2.2;
            let ring = r - floor(r);
            let grain = finish_noise(q * vec3<f32>(26.0, 1.6, 26.0), 37u);
            return clamp(smoothstep(0.35, 0.95, ring) * (1.0 - smoothstep(0.95, 1.0, ring)) * 0.85
                + (grain - 0.5) * 0.4, 0.0, 1.0);
        }
        case 4: { // checker; the offset keeps cell walls off flat faces
            let c = floor(q * 1.25 + vec3<f32>(0.013, 0.017, 0.011));
            let s = c.x + c.y + c.z;
            return s - 2.0 * floor(s * 0.5);
        }
        case 5: { // sedimentary beds
            let h = q.y * 2.6 + finish_fbm(q * vec3<f32>(0.9, 0.4, 0.9), 41u) * 1.8;
            let band = h - floor(h);
            let bed = smoothstep(0.0, 0.30, band) * (1.0 - smoothstep(0.65, 1.0, band));
            return clamp(bed * 0.8 + (finish_noise(q * 18.0, 43u) - 0.5) * 0.3, 0.0, 1.0);
        }
        case 6: { // mottle
            return smoothstep(0.36, 0.64, finish_fbm(q * 2.4, 47u));
        }
        case 7: {
            return finish_fbm(q * 0.9, 53u);
        }
        default: { return 0.0; }
    }
}

struct FinishPoint {
    color: vec3<f32>,
    glow: vec3<f32>,
    // Gradient of the pattern in object space, scaled by bump strength.
    grad: vec3<f32>,
};

fn finish_at(f: Finish, p: vec3<f32>, facing: f32) -> FinishPoint {
    let kind = i32(f.a.w + 0.5);
    let q = p * (8.0 * f.b.w);
    let t = finish_mix(kind, q);
    var out: FinishPoint;
    out.color = mix(f.a.rgb, f.b.rgb, t);
    if (kind == 7) {
        let phase = t * 2.2 + (1.0 - clamp(facing, 0.0, 1.0)) * 1.7;
        let hue = 0.5 + 0.5 * cos(6.2831853 * (vec3<f32>(phase) + vec3<f32>(0.0, 0.33, 0.67)));
        out.color = mix(f.b.rgb, f.a.rgb, hue);
    }
    out.glow = out.color * f.d.y;
    out.grad = vec3<f32>(0.0);
    if (f.d.x > 0.0) {
        let e = 0.04;
        for (var i = 0; i < 3; i++) {
            let axis = vec3<f32>(vec3<i32>(i) == vec3<i32>(0, 1, 2));
            out.grad += axis * (finish_mix(kind, q + axis * e) - t);
        }
        out.grad *= f.d.x * 0.22 / e;
    }
    return out;
}

fn finish_bump(n: vec3<f32>, g: vec3<f32>) -> vec3<f32> {
    return normalize(n - (g - n * dot(g, n)));
}

// Which part of the land a finish covers (`Cover` in finish.rs). `c` is
// (kind, line); steepness and altitude are both 0..1.
fn finish_cover(c: vec2<f32>, slope: f32, alt: f32) -> f32 {
    let kind = i32(c.x + 0.5);
    if (kind == 0) { return 1.0; }
    let v = select(alt, clamp(slope * 1.8, 0.0, 1.0), kind <= 2);
    let past = smoothstep(c.y - 0.06, c.y + 0.06, v);
    return select(1.0 - past, past, kind == 1 || kind == 3);
}
// What a finish reflects, in the live view: the sky, a flat stand-in for the
// ground, and the sun's highlight. trace.wgsl does this properly. Shared by
// mesh.wgsl and terrain.wgsl; needs finish.wgsl and skyview.wgsl.
fn finish_shine(f: Finish, color: vec3<f32>, n: vec3<f32>, view: vec3<f32>, sun_dir: vec3<f32>,
    sun_light: vec3<f32>, lit: f32, ambient: vec3<f32>, table: texture_2d<f32>) -> vec4<f32> {
    let metallic = f.c.x;
    let rough = f.c.y;
    let f0 = mix(vec3<f32>(0.04), color, metallic);
    let fresnel = f0 + (max(vec3<f32>(1.0 - rough), f0) - f0)
        * pow(max(1.0 - max(dot(n, view), 0.0), 1e-4), 5.0);
    let r = reflect(-view, n);
    let up = vec3<f32>(r.x, max(r.y, 0.02), r.z);
    let sky = sample_skyview(table, normalize(up), sun_dir) * SKY_EXPOSURE;
    let ground = vec3<f32>(0.10, 0.10, 0.08) * (sun_light * 0.6 + ambient);
    let mirror = mix(mix(ground, sky, smoothstep(-0.12, 0.06, r.y)), ambient * 1.6, rough * rough);
    let h = normalize(sun_dir + view);
    let gloss = exp2(10.0 * (1.0 - rough)) + 2.0;
    let spec = pow(max(dot(n, h), 1e-4), gloss) * (gloss + 8.0) * 0.04 * max(dot(n, sun_dir), 0.0) * lit;
    return vec4<f32>(fresnel * (mirror + sun_light * spec), max(fresnel.r, max(fresnel.g, fresnel.b)));
}
// Terrain preview: grid displaced by a heightmap texture in the vertex
// shader (no CPU remeshing — FSD §6.1), sun lambert + height/slope color
// ramp. The heightmap holds raw generator output; normalization to [0,1]
// happens here using the GPU-reduced (min, max) in `norm`, so regenerating
// terrain never round-trips through the CPU.
//
// LAYOUT RULES (V3D / Pi 5 GLES driver bugs — pi5-findings.md):
// every uniform block is a single vec4 (multi-slot uniform structs are
// misread in fragment/compute stages, and several multi-member shapes
// silently kill vertex draws); the mvp matrix therefore arrives as a 4×1
// rgba32float texture, and the fragment stage binds no uniforms at all
// (sun direction is applied per-vertex — normals are per-vertex anyway).

// x: grid n (vertices per side), y: extent, z: height scale, w: time
struct Params {
    v: vec4<f32>,
};

// x: height min, y: height max, z: heightmap texel size, w: unused.
// Written by copy_buffer_to_buffer from the reduction output (x, y) and by
// the CPU on resize (z) — deliberately not rewritten per frame.
struct Norm {
    v: vec4<f32>,
};

@group(0) @binding(0) var<uniform> params: Params;
@group(0) @binding(1) var heightmap: texture_2d<f32>;
@group(0) @binding(2) var<uniform> norm: Norm;
// 4×2: row 0 = camera view-proj columns, row 1 = sun (shadow) view-proj.
@group(0) @binding(3) var mvp_tex: texture_2d<f32>;
// Environment. Read in *both* stages now: the vertex shader needs the camera
// position for the wet-strand highlight. Texel 0 = sun_dir + intensity,
// 1 = fog rgb + density, 4 = sun color, 6 = (sediment opacity, water level),
// 7 = gamma flag, 11 = camera eye. Renderer::write_environment owns the full
// layout.
@group(0) @binding(4) var env: texture_2d<f32>;
// Sun-view depth (r32float color target, sampled with textureLoad — the
// V3D-safe alternative to comparison samplers).
@group(0) @binding(5) var shadow_map: texture_2d<f32>;
// Material layers (material.rs): texel 2i = color, 2i+1 = [alt0, alt1, s0, s1];
// texel 8 = the sediment tone deposited in gully floors.
@group(0) @binding(6) var material_tex: texture_2d<f32>;
// Erosion ridge map: -1 in gully floors, +1 on ridge crests. Read per vertex
// so the rasterizer interpolates it — a per-fragment textureLoad point-samples
// one texel per quad, which turns the sediment into hard-edged blocks where the
// grid and the heightmap are the same resolution.
@group(0) @binding(7) var ridge_map: texture_2d<f32>;
// The physical sky's view table — ambient light comes from the atmosphere
// model rather than from two authored colours.
@group(0) @binding(8) var skyview: texture_2d<f32>;

struct VsOut {
    @builtin(position) pos: vec4<f32>,
    @location(0) normal: vec3<f32>,
    @location(1) height: f32,
    // Shadow-map coordinate: uv in [0,1] + sun-view depth (ortho ⇒ w = 1).
    @location(2) shadow: vec3<f32>,
    // Erosion ridge map at this vertex (-1 crease … +1 crest).
    @location(3) ridge: f32,
    // Slope of the *landform* rather than of the surface — see MACRO_SPAN.
    @location(4) macro_slope: f32,
    /// Fragment → camera, unnormalized. Only the wet-strand highlight needs
    /// it, but a specular term without a view direction is not a specular
    /// term.
    @location(5) view: vec3<f32>,
};

// Spacing, in grid vertices, of the four extra points the material's slope is
// averaged over. The lighting normal stays a single one-step central
// difference — it should see every gully wall. Layer selection must not: the
// erosion filter's finest gullies are only a few texels across, so a slope
// read at one point swings in and out of the grass/rock windows within a
// single valley and scatters the material into random-looking patches.
//
// Note this averages five slope *magnitudes* rather than differencing over a
// wider stencil. Both steady the number, but a wider difference also shrinks
// it — it measures the hillside's average tilt, in which opposing gully walls
// cancel — and the layer windows are calibrated against real steepness.
// Averaging the magnitudes keeps the scale and only drops the variance.
//
// It is stated as a *fraction of the map* rather than as a count of vertices,
// because the grid is no longer one size. Three vertices of a 256 grid is
// 3/255 of the terrain, and that is the quantity that was tuned: the gully
// wavelength is itself a fraction of the map (`ErosionFilter::scale`), so the
// span that steadies the slope has to be one too. Left as a vertex count it
// would have narrowed with every step up in resolution, and the material
// would have gone back to scattering exactly where the extra detail is.
const MACRO_SPAN: f32 = 3.0 / 255.0;

fn macro_step(n: f32) -> f32 {
    return max(1.0, MACRO_SPAN * (n - 1.0));
}

// Shore bands, in normalized height units. Sand runs further *below* the
// waterline than above it, because the bed is the same sorted material and it
// is visible straight through shallow water.
const BEACH_ABOVE: f32 = 0.030;
const BEACH_BELOW: f32 = 0.070;
// Where the ground is still wet. Narrow — this is the strand, not the beach.
const WET_ABOVE: f32 = 0.014;
const WET_BELOW: f32 = 0.010;
// What the water takes out of the light on its way *down* to the bed. Same
// coefficients as `water.wgsl`, per channel and in world units, because it is
// the same water.
//
// The upward path is already paid: the water surface blends itself over the
// bed by depth, and that blend *is* the return trip. This is the other half,
// and without it submerged ground is lit as though the sea were not there —
// full sun, full sky ambient, and a specular highlight on the sea floor. The
// symptom is a bed that looks like a lit beach behind tinted glass instead of
// ground fading into the water, which is exactly what "it looks shallow"
// means.
const UNDERWATER: vec3<f32> = vec3<f32>(92.0, 50.0, 33.0);
/// How much sky reaches unlit ground. Higher than the old flat 0.25 because
/// this one is the sky's own colour rather than a slice of the sun's, so it
/// has somewhere to go besides "grey".
const AMBIENT: f32 = 0.40;
/// How much of the sky a gully floor loses.
const AO_DEPTH: f32 = 0.45;

// Slope in the same [0,1] units the material windows use: 1 − normal.y.
fn slope_of(g: vec2<f32>) -> f32 {
    return 1.0 - normalize(vec3<f32>(-g.x, 1.0, -g.y)).y;
}

// The erosion filter's three altitude bands, mirroring `erosion::zone_weights`
// — differences of one monotone ramp, so they sum to exactly one.
fn zone_weights(height: f32, treeline: f32, snowline: f32, blend: f32) -> vec3<f32> {
  // Ascending edges only (docs/WEBGPU-PLATFORM-NOTES.md).
  let tree = smoothstep(treeline - blend, treeline + blend, height);
  let snow = smoothstep(snowline - blend, snowline + blend, height);
  return vec3<f32>(1.0 - tree, tree - snow, snow);
}

fn mat_row(row: i32) -> mat4x4<f32> {
    return mat4x4<f32>(
        textureLoad(mvp_tex, vec2<i32>(0, row), 0),
        textureLoad(mvp_tex, vec2<i32>(1, row), 0),
        textureLoad(mvp_tex, vec2<i32>(2, row), 0),
        textureLoad(mvp_tex, vec2<i32>(3, row), 0),
    );
}

// The grid and the heightmap are independent resolutions, so a grid vertex
// lands *between* heightmap texels. This maps one to the other in floating
// point; the integer form it replaces (`x * (hm - 1) / (n - 1)`, truncating)
// was wrong in both directions. On a map coarser than the grid, consecutive
// vertices truncated to the same texel, so a one-step difference across them
// was exactly zero — at 64² against the 256 grid that was most of the terrain,
// rendered as facets with no slope at all, which the material then painted as
// the flattest layer regardless of the landform. On a finer map the stride
// alternated (2, 2, 3 texels at 512²) while the divisor stayed constant, a
// periodic error in the gradient with the map's own beat frequency.
fn hm_coord(gx: f32, gz: f32) -> vec2<f32> {
    let n = params.v.x;
    let hm = norm.v.z;
    let s = max(hm - 1.0, 1.0) / max(n - 1.0, 1.0);
    return vec2<f32>(clamp(gx, 0.0, n - 1.0), clamp(gz, 0.0, n - 1.0)) * s;
}

// A height and the gradient of the same interpolated surface, from one 2×2
// fetch. Deriving the gradient analytically instead of re-sampling neighbours
// costs nothing — the four texels are already in hand — and it is the exact
// slope of the surface being drawn rather than a difference across it.
struct Surface {
    height: f32,
    // d(normalized height) / d(heightmap texel). `world_grad` scales it.
    grad: vec2<f32>,
};

fn surface_at(gx: f32, gz: f32) -> Surface {
    let p = hm_coord(gx, gz);
    let base = floor(p);
    let f = p - base;
    let last = i32(norm.v.z) - 1;
    let i0 = clamp(vec2<i32>(base), vec2<i32>(0), vec2<i32>(last));
    let i1 = clamp(i0 + vec2<i32>(1), vec2<i32>(0), vec2<i32>(last));
    let h00 = textureLoad(heightmap, vec2<i32>(i0.x, i0.y), 0).r;
    let h10 = textureLoad(heightmap, vec2<i32>(i1.x, i0.y), 0).r;
    let h01 = textureLoad(heightmap, vec2<i32>(i0.x, i1.y), 0).r;
    let h11 = textureLoad(heightmap, vec2<i32>(i1.x, i1.y), 0).r;
    let inv = 1.0 / max(norm.v.y - norm.v.x, 1e-6);

    var out: Surface;
    out.height = (mix(mix(h00, h10, f.x), mix(h01, h11, f.x), f.y) - norm.v.x) * inv;
    out.grad = vec2<f32>(
        mix(h10 - h00, h11 - h01, f.y) * inv,
        mix(h01 - h00, h11 - h10, f.x) * inv,
    );
    return out;
}

// Texel-space gradient → world units per world unit. One heightmap texel spans
// `extent / (hm - 1)` of the world, whatever the grid does.
fn world_grad(g: vec2<f32>, hs: f32) -> vec2<f32> {
    return g * hs * max(norm.v.z - 1.0, 1.0) / params.v.y;
}

@vertex
fn vs_main(@builtin(vertex_index) vi: u32) -> VsOut {
    let n = u32(params.v.x);
    let x = f32(vi % n);
    let z = f32(vi / n);
    let extent = params.v.y;
    let hs = params.v.z;

    let s = surface_at(x, z);
    let h = s.height;
    let g = world_grad(s.grad, hs);
    let fx = (x / f32(n - 1u) - 0.5) * extent;
    let fz = (z / f32(n - 1u) - 0.5) * extent;

    var out: VsOut;
    let world = vec4<f32>(fx, h * hs, fz, 1.0);
    out.pos = mat_row(0) * world;
    let sc = mat_row(1) * world;
    out.shadow = vec3<f32>(sc.xy * vec2<f32>(0.5, -0.5) + 0.5, sc.z);
    out.normal = normalize(vec3<f32>(-g.x, 1.0, -g.y));
    out.height = h;

    let m = macro_step(f32(n));
    out.macro_slope = (slope_of(g)
        + slope_of(world_grad(surface_at(x + m, z).grad, hs))
        + slope_of(world_grad(surface_at(x - m, z).grad, hs))
        + slope_of(world_grad(surface_at(x, z + m).grad, hs))
        + slope_of(world_grad(surface_at(x, z - m).grad, hs))) * 0.2;

    // env texel 11 is the camera eye (Renderer::write_frame_uniforms).
    out.view = textureLoad(env, vec2<i32>(11, 0), 0).xyz - world.xyz;

    // Nearest texel of the same continuous mapping. The ridge map is a mask,
    // not a surface — one load, and the rasterizer does the interpolating.
    let last = i32(norm.v.z) - 1;
    let rp = clamp(vec2<i32>(round(hm_coord(x, z))), vec2<i32>(0), vec2<i32>(last));
    out.ridge = textureLoad(ridge_map, rp, 0).r;
    return out;
}

// Depth-only pass from the sun: same displacement, sun view-proj, depth out.
struct ShadowVsOut {
    @builtin(position) pos: vec4<f32>,
};

@vertex
fn vs_shadow(@builtin(vertex_index) vi: u32) -> ShadowVsOut {
    let n = u32(params.v.x);
    let x = f32(vi % n);
    let z = f32(vi / n);
    let extent = params.v.y;
    let h = surface_at(x, z).height;
    let fx = (x / f32(n - 1u) - 0.5) * extent;
    let fz = (z / f32(n - 1u) - 0.5) * extent;
    var out: ShadowVsOut;
    out.pos = mat_row(1) * vec4<f32>(fx, h * params.v.z, fz, 1.0);
    return out;
}

@fragment
fn fs_shadow(in: ShadowVsOut) -> @location(0) vec4<f32> {
    return vec4<f32>(in.pos.z, 0.0, 0.0, 1.0);
}

// The sRGB transfer function, applied only when the target will not do it in
// hardware. `getPreferredCanvasFormat` never returns an sRGB format, and an
// sRGB *view* of a non-sRGB surface needs `core-features-and-limits`, which
// compatibility mode — the Pi, our release gate — does not have. So the
// shader does it. Piecewise, matching burysu_core::color::linear_to_srgb;
// `pow(x, 1.0/2.2)` is a different curve.
//
// `max` on the base because `pow` is computed as `exp2(y * log2(x))` and
// `log2(0)` is negative infinity, which the Finite Math Assumption turns into
// an indeterminate value.
fn encode_srgb(c: vec3<f32>) -> vec3<f32> {
  let lo = c * 12.92;
  let hi = 1.055 * pow(max(c, vec3<f32>(1e-8)), vec3<f32>(1.0 / 2.4)) - 0.055;
  return select(hi, lo, c <= vec3<f32>(0.0031308));
}

// env texel 7 is 1 when the target does not gamma-encode on write.
fn present(color: vec3<f32>, encode: f32) -> vec3<f32> {
  if (encode > 0.5) {
    return encode_srgb(color);
  }
  return color;
}

// 2×2 PCF over the r32float sun-depth map; 1 = fully lit.
fn shadow_factor(sc: vec3<f32>) -> f32 {
    if (sc.x < 0.0 || sc.x > 1.0 || sc.y < 0.0 || sc.y > 1.0 || sc.z > 1.0) {
        return 1.0;
    }
    let dim = i32(textureDimensions(shadow_map).x);
    let base = vec2<i32>(sc.xy * f32(dim));
    var sum = 0.0;
    for (var dy = 0; dy < 2; dy++) {
        for (var dx = 0; dx < 2; dx++) {
            let p = clamp(base + vec2<i32>(dx, dy), vec2<i32>(0), vec2<i32>(dim - 1));
            let stored = textureLoad(shadow_map, p, 0).r;
            sum += select(1.0, 0.0, stored < sc.z - 0.0025);
        }
    }
    return sum / 4.0;
}

// Value noise at a 2D point, from the shared integer lattice. The vertex stage
// has no use for it; the fragment stage uses it for surface detail that would
// otherwise need a texture we do not ship.
fn value_noise(p: vec2<f32>, seed: u32) -> f32 {
    let i = floor(p);
    let f = p - i;
    let u = f * f * (3.0 - 2.0 * f);
    let ix = i32(i.x);
    let iy = i32(i.y);
    let a = lattice(ix, iy, seed);
    let b = lattice(ix + 1, iy, seed);
    let c = lattice(ix, iy + 1, seed);
    let d = lattice(ix + 1, iy + 1, seed);
    return mix(mix(a, b, u.x), mix(c, d, u.x), u.y);
}

@fragment
fn fs_main(in: VsOut) -> @location(0) vec4<f32> {
    let sun = textureLoad(env, vec2<i32>(0, 0), 0);
    let eye = textureLoad(env, vec2<i32>(11, 0), 0);
    let fog = textureLoad(env, vec2<i32>(1, 0), 0);
    let sun_color = textureLoad(env, vec2<i32>(4, 0), 0).rgb;
    var normal = normalize(in.normal);
    let ground = eye.xyz - in.view;
    let time = textureLoad(env, vec2<i32>(5, 0), 0).x;
    // Layer selection reads the landform slope, not the surface slope.
    let slope = in.macro_slope;

    // Altitude for the material means *above the waterline*, not a fraction of
    // the whole map's range.
    //
    // Normalisation stretches min-to-max, so the moment a scene has a seabed
    // the land is squeezed into the top of the range and every window moves
    // with it — an island's beaches come out at the altitude the palette
    // reserved for alpine meadow and its shoulders come out as snow. Measuring
    // from the water instead makes "0.6" mean "three fifths of the way up the
    // land", which is what the palettes were written against and what anyone
    // reading them would assume.
    let water_level = textureLoad(env, vec2<i32>(6, 0), 0).g;
    var land_alt = in.height;
    if (water_level >= 0.0) {
        land_alt = clamp((in.height - water_level) / max(1.0 - water_level, 1e-3), 0.0, 1.0);
    }

    // Four-layer procedural material: blend by altitude/slope windows.
    var acc = vec3<f32>(0.0);
    var wsum = 0.0;
    for (var l = 0; l < 4; l++) {
        let c = textureLoad(material_tex, vec2<i32>(l * 2, 0), 0).rgb;
        let r = textureLoad(material_tex, vec2<i32>(l * 2 + 1, 0), 0);
        let wa = smoothstep(r.x - 0.08, r.x + 0.08, land_alt)
            * (1.0 - smoothstep(r.y - 0.08, r.y + 0.08, land_alt));
        let ws = smoothstep(r.z - 0.06, r.z + 0.06, slope)
            * (1.0 - smoothstep(r.w - 0.06, r.w + 0.06, slope));
        let w = wa * ws + 1e-4;
        acc += c * w;
        wsum += w;
    }
    var albedo = acc / wsum;

    // Sediment: the erosion filter's ridge map says how deep into a gully
    // floor this fragment sits, and gravity says debris comes to rest where
    // the ground has flattened out. Their product is where alluvium lies, and
    // it is painted in the preset's own sediment tone, so the deposits read as
    // material rather than as a bleach — which is what a bright preset like
    // arctic would otherwise blow out to.
    //
    // The ridge map arrives already scaled by each band's own sediment
    // opacity, so there is no opacity to read here: how much alluvium a band
    // deposits is baked in upstream, and all that is left is which of the
    // three *tones* to paint it with.
    if (abs(in.ridge) > 0.0) {
        // Ascending edges only; descending ramps are written as 1 - smoothstep.
        // WGSL itself defines reversed edges, but implementations lower
        // `smoothstep` onto the HLSL/GLSL intrinsic, where they are undefined —
        // and several drivers return a flat 0, which silently disabled this
        // whole feature for two commits.
        let in_crease = 1.0 - smoothstep(-0.62, -0.06, in.ridge);
        // Steepness thins the deposit rather than forbidding it: a gully wall
        // still shows scree, it just doesn't hold a bed of it. A hard gate
        // reads as "no erosion at all" on rugged terrain, where almost
        // nothing is flat.
        let settles = 1.0 - 0.65 * smoothstep(0.35, 0.80, slope);
        // A deposit is sorted by how far it has travelled: frost debris in a
        // summit couloir, washed grit mid-slope, fine mixed silt on a valley
        // floor. Same lines the erosion filter bands on, so the tone changes
        // exactly where the carving does.
        let treeline = textureLoad(env, vec2<i32>(6, 0), 0).r;
        let snow_blend = textureLoad(env, vec2<i32>(7, 0), 0).gb;
        // `land_alt`, the same quantity the filter bands on — height above the
        // waterline, rescaled. This read `in.height` for as long as the filter
        // did, and kept reading it after the filter moved: on a scene with
        // water the two then disagree by the whole waterline. Measured on the
        // island preset — water at 0.40, lines at 0.55/0.74 — the carving
        // changes at a raw height of 0.73 and the tone changed at 0.55, which
        // is 0.30 of land altitude away, nearly two full crossfades. The
        // result is a second contour line halfway down the hill where the
        // alluvium changes shade and nothing else changes at all.
        let bw = zone_weights(land_alt, treeline, snow_blend.x, snow_blend.y);
        let sediment = textureLoad(material_tex, vec2<i32>(9, 0), 0).rgb * bw.x
            + textureLoad(material_tex, vec2<i32>(10, 0), 0).rgb * bw.y
            + textureLoad(material_tex, vec2<i32>(11, 0), 0).rgb * bw.z;
        albedo = mix(albedo, sediment, in_crease * settles);
    }

    // ---- rock, up close --------------------------------------------------
    //
    // Four flat colours blended by altitude and slope is a *map*, not a
    // material: at any distance the bands read as contour lines, and the
    // giveaway that sedimentary rock has been painted rather than deposited is
    // that its bedding is perfectly horizontal and perfectly smooth. So three
    // cheap disruptions, weighted by how much the palette wants them (material
    // texel 8's alpha — snow wants none, red rock wants all of it).
    let detail = textureLoad(material_tex, vec2<i32>(8, 0), 0).a;
    if (detail > 0.0) {
        // `in.view` is eye − world and the eye is in the environment table, so
        // the world position comes back without another interstage slot.
        let world = eye.xyz - in.view;

        // Bedding, warped out of the horizontal. Level bands trace the
        // terrain's own contours; a warp of about a third of a band is enough
        // to stop that and not enough to look like noise.
        // Two octaves of warp, and a lot of it: one warp of a third of a band
        // is not enough, and the failure is unmistakable — the bands trace the
        // terrain's contours and the whole thing reads as a topographic map.
        // The bands have to cut *across* the slope.
        let warp = value_noise(world.xz * 2.1 + vec2<f32>(11.0, 4.0), 0x51ed270bu) * 0.72
            + value_noise(world.xz * 7.3, 0x9e3779b9u) * 0.28;
        let band = fract(in.height * 15.0 + (warp - 0.5) * 4.4);
        // A soft sawtooth: one harder edge per band, the way a resistant bed
        // sits on a soft one. Gently — this is a tint on the rock, not a
        // second palette.
        let bedding = smoothstep(0.0, 0.35, band) * (1.0 - smoothstep(0.62, 0.98, band));
        albedo = albedo * mix(0.90, 1.07, mix(0.5, bedding, detail));

        // Grain. High frequency, low amplitude — it exists to break the
        // flatness the eye reads as plastic, not to be seen.
        let grain = value_noise(world.xz * 140.0, 0x27d4eb2du);
        albedo = albedo * (1.0 + (grain - 0.5) * 0.16 * detail);

        // Desert varnish: manganese and iron oxides, which collect on faces
        // old enough to have stopped moving — so, steep and stable ones — and
        // run downhill in streaks. Dark, and darker than any of the palette's
        // own colours, which is what gives a canyon wall its depth.
        let streak = value_noise(vec2<f32>(world.x * 46.0, world.y * 7.0), 0x165667b1u);
        let varnish = smoothstep(0.58, 0.92, streak) * smoothstep(0.40, 0.74, slope);
        albedo = mix(albedo, albedo * 0.62, varnish * detail);
    }

    // ---- the shore -------------------------------------------------------
    //
    // A shore is a fact about the *ground*, not about the water: the material
    // has to know where the waterline is, because what the sea leaves behind
    // it is not the rock of the hillside above. Sorted sand on gentle ground,
    // bare rock where the land meets the water as a cliff — a beach halfway up
    // a sea cliff is the giveaway that a shoreline was drawn as a contour
    // rather than deposited.
    //
    var wet = 0.0;
    // Wet ground that is still above the water — the strand. The sheen belongs
    // to a film of water on sand catching the sun; below the surface the same
    // term is a specular highlight on the sea floor, which is not a thing that
    // happens and reads as the seabed being lit from underneath.
    var strand = 0.0;
    // How much water stands over this fragment, in world units.
    var under = 0.0;
    // Shore width, as a multiple of the bands below. A multiplier rather than a
    // width, so the steepness gate still decides how much of it any given piece
    // of coast gets: a cliff at shore 3 is still bare rock, it is a *gentle*
    // shore that grows.
    //
    // Two derived numbers rather than one gate on the whole block. `under` —
    // how much water stands over a submerged fragment — has nothing to do with
    // how wide the beach is, and putting it behind the shore's own branch is a
    // trap for whoever next touches the depth model. Not covered by a test:
    // the ground where `under` is visible is the shallow ground the sand also
    // covers, and where the sand is gone the water is already opaque, so every
    // frame measurement came out the same either way.
    let shore = textureLoad(env, vec2<i32>(7, 0), 0).a;
    // Width, floored away from zero — `smoothstep` with equal edges divides by
    // zero — and an amount that reaches it, so shore 0 is sand nowhere rather
    // than a one-texel stripe on the waterline itself.
    let shore_w = max(shore, 0.01);
    let shore_a = smoothstep(0.0, 0.01, shore);
    if (water_level >= 0.0) {
        let above = in.height - water_level;
        // Normalized height → world distance. The height scale rides in the
        // env texture because the fragment stage cannot read the vertex
        // uniform block.
        under = max(-above, 0.0) * textureLoad(env, vec2<i32>(6, 0), 0).a;
        // Gentle ground only. This is the whole of what separates a beach from
        // a cliff foot, and it is a slope test, not a height test.
        let gentle = 1.0 - smoothstep(0.14, 0.34, slope);
        // …and *how* gentle decides how wide the beach is, which is the part a
        // constant band gets wrong. A shallow shelf makes waves break far out
        // and spend their energy across a broad surf zone, which builds a wide
        // dissipative beach; a steep shelf delivers the same energy to the
        // shore in one place and leaves a narrow reflective one, or bare rock.
        // The slope here is already measured over five points a few vertices
        // apart, so it is a shelf-scale number rather than a surface one.
        let shelf = shore_w * (0.35 + 1.35 * gentle);
        // Sand reaches a little way up the shore and a long way down it: the
        // bed under shallow water is the same sorted material, and painting
        // grass down there is visible straight through the surface.
        let band = select(
            1.0 - smoothstep(0.0, BEACH_ABOVE * shelf, above),
            1.0 - smoothstep(0.0, BEACH_BELOW * shelf, -above),
            above < 0.0,
        );
        let beach = clamp(band * gentle, 0.0, 1.0) * shore_a;
        let sand = textureLoad(material_tex, vec2<i32>(8, 0), 0).rgb;
        albedo = mix(albedo, sand, beach);

        // Wet ground is darker, because water fills the pores and light that
        // would have scattered straight back out is absorbed instead. It is
        // also smoother, hence the sheen added below.
        // The strand widens with the beach it sits on: a wide dissipative
        // shore has a wide swash zone, and a hairline of wet sand across a
        // hundred metres of dry beach reads as a seam rather than as a tide.
        wet = clamp((1.0 - smoothstep(-WET_BELOW * shore_w, WET_ABOVE * shore_w, above)) * gentle, 0.0, 1.0)
            * shore_a;
        albedo = albedo * mix(1.0, 0.55, wet);
        strand = wet * smoothstep(-WET_BELOW * shore_w, 0.0, above);
    }

    // Wet through. Below the waterline it already was.
    albedo = albedo * (1.0 - 0.35 * textureLoad(env, vec2<i32>(15, 0), 0).x);

    // The finish the land wears, over however much of it that covers.
    let finish = Finish(
        textureLoad(material_tex, vec2<i32>(12, 0), 0),
        textureLoad(material_tex, vec2<i32>(13, 0), 0),
        textureLoad(material_tex, vec2<i32>(14, 0), 0),
        textureLoad(material_tex, vec2<i32>(15, 0), 0),
    );
    var worn = 0.0;
    var worn_color = vec3<f32>(0.0);
    var glow = vec3<f32>(0.0);
    if (finish.d.w > 0.5) {
        worn = finish_cover(textureLoad(material_tex, vec2<i32>(16, 0), 0).xy, slope, land_alt);
    }
    if (worn > 0.0) {
        let pt = finish_at(finish, ground, dot(normal, normalize(in.view)));
        normal = normalize(mix(normal, finish_bump(normal, pt.grad), worn));
        worn_color = pt.color;
        glow = pt.glow * worn;
        albedo = mix(albedo, pt.color * (1.0 - finish.c.x), worn);
        strand *= 1.0 - worn;
    }
    // Snow falls last and lies on top of everything.
    let snow = snow_on(env, normal.y, ground);
    albedo = mix(albedo, SNOW, snow);

    // Ambient comes from the *sky*, not from a fraction of the sun.
    //
    // A flat `0.25 * sun_color` was the single worst thing in the picture and
    // it is invisible until you look for it: at dusk the sun is orange, so
    // every shadow was orange too, and the whole scene collapsed into one hue
    // with no colour left to separate lit ground from shaded. Real ambient is
    // the sky, and the sky is two colours — zenith overhead, horizon around —
    // so an up-facing surface picks up the blue above it and a wall picks up
    // the band it faces. That one change is what puts blue back in the shadows
    // and lets a warm sun read as warm.
    let sky_ambient = air_light(env, skyview, normal, normalize(sun.xyz)) * AMBIENT;

    // Cheap occlusion from the erosion filter's own curvature map: a gully
    // floor sees less of the sky than a ridge does. The ridge map is already
    // interpolated across the surface, so this costs one multiply.
    let ao = 1.0 - AO_DEPTH * clamp(-in.ridge, 0.0, 1.0);

    let ndl = max(dot(normal, normalize(sun.xyz)), 0.0);
    let sunlit = shadow_factor(in.shadow) * cloud_light(env, ground, time);
    var lit = albedo * (sky_ambient * ao + sun_color * sun.w * ndl * sunlit);
    if (worn > 0.0) {
        let shine = finish_shine(finish, worn_color, normal, normalize(in.view), normalize(sun.xyz),
            sun_color * sun.w, sunlit, sky_ambient * ao, skyview);
        lit += (shine.rgb * worn + glow) * (1.0 - snow);
    }
    // The other half of wetness: a smooth surface, so a specular highlight
    // where the sun bounces off the strand.
    if (strand > 0.0) {
        let half_v = normalize(normalize(sun.xyz) + normalize(in.view));
        let sheen = pow(max(dot(normal, half_v), 1e-8), 90.0);
        lit += sun_color * sun.w * sheen * strand * 0.5;
    }
    // Everything reaching submerged ground came down through the water first.
    // One exponential, per channel, so the bed reddens out first and then
    // fades to the water's own colour with depth rather than staying a lit
    // surface until the surface blend happens to cover it.
    if (under > 0.0) {
        lit = lit * exp(-under * UNDERWATER);
    }
    // Distance fog: fragment builtin w is 1/clip_w → view depth = 1/w.
    let dist = 1.0 / in.pos.w;
    let f = 1.0 - exp(-pow(max(dist * fog.a * 0.55, 1e-8), 2.0));
    // Aerial perspective is the sky *in the direction you are looking* — the
    // light scattered into the path between the eye and the ground — so it
    // comes from the same table the dome does. An authored fog colour was one
    // more thing to keep in step with the sky by hand, and at dusk it visibly
    // failed to.
    let haze = sample_skyview(skyview, -normalize(in.view), normalize(sun.xyz)) * SKY_EXPOSURE;
    let encode = textureLoad(env, vec2<i32>(7, 0), 0).r;
    return vec4<f32>(present(through_mist(env, mix(lit, haze, f), eye.xyz, ground, time), encode), 1.0);
}

// Wireframe preview (classic Bryce nav view) — same displacement, flat color.
@fragment
fn fs_wire(in: VsOut) -> @location(0) vec4<f32> {
    // Linear, not the sRGB value this was authored as. Everything this stage
    // emits is linear light; encoding happens once, on the way out.
    let wire = vec3<f32>(0.2462, 0.5225, 0.6376);
    let encode = textureLoad(env, vec2<i32>(7, 0), 0).r;
    return vec4<f32>(present(wire, encode), 1.0);
}
