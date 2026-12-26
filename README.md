# burysu

**[Open the app](https://lshfn.github.io/burysu/)** (needs a browser with WebGPU, such as current Chrome or Edge on desktop)

A static web build of [IoTone/burisu](https://github.com/IoTone/burisu), a
Bryce-style 3D landscape generator.

Built from upstream commit `471a488`, with these additions that are not in upstream:

- Object materials: 21 Bryce-style presets (stone, metal, glass, natural and
  wild), each adjustable. The recipes are original, not Bryce's own preset files.
- A ray-traced renderer, opened with the Render button, that saves PNG images.

Upstream declares the MIT license in its `Cargo.toml`.
