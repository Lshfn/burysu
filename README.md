# burysu

**[Open the app](https://lshfn.github.io/burysu/)** (needs a browser with WebGPU, such as current Chrome or Edge on desktop)

A static web build of [IoTone/burisu](https://github.com/IoTone/burisu), a
Bryce-style 3D landscape generator.

Built from upstream commit `471a488`, with these additions that are not in upstream:

- Object materials: 21 Bryce-style presets (stone, metal, glass, natural and
  wild), each adjustable. The recipes are original, not Bryce's own preset files.
- A ray-traced renderer, opened with the Render button, that saves PNG images.
  It has background blur, clay and depth-map styles, square, portrait, wide and
  360° sizes, and nine looks that can be changed after the picture is finished.
- Navigation: slide, zoom to the pointer, set views, a lens slider and a fly
  mode. The "? keys" button lists the shortcuts.
- 12 ground palettes, and solid materials that can be laid over all or part of
  the land.
- 15 skies, with adjustable mist, rain, snow, stars, moon, aurora, rainbow, sun
  halo and cloud shadows.

Upstream declares the MIT license in its `Cargo.toml`.
