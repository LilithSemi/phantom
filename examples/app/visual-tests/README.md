# Gallery visual checks

## Linux native

On native Linux, the standard test suite runs the gallery checks through Prism's software driver. Filtered test runs and builds that explicitly omit the software driver skip the visual checks.

```sh
zig build test
```

The check renders the gallery at device scale 1 using Prism's software driver. At 960 × 800 it also captures the Themes page at the tonal roles and at the elevation and state layer sections, and the Decoration page at the backdrop blur section. It captures the Scrolling page with the outer page, ScrollView, and ListView scrolled, and the Settings reset dialog with keyboard focus on Cancel. At 390 × 330 it opens the compact drawer from the Input page by keyboard and presses End to scroll to Settings. That capture covers the destination's focus outline, the drawer scrollbar, and the dimmed page behind the drawer.

The check compares the rendered pixels exactly with the PNG references generated on aarch64 Linux. The captures cover the gallery content through the native renderer. They exclude window decorations and compositor output.

On a mismatch, the test prints both paths and saves the actual PNG under `visual-tests/native/` in Zig's install prefix. The default prefix is `zig-out/`, and `--prefix` can change it. Run just the gallery checks from `examples/app` with `zig build native-visual-capture -Dgpu-drivers=software`. After reviewing an intentional visual change, refresh the references from that same directory.

```sh
zig build native-visual-update -Dgpu-drivers=software
```

## Firefox

Run from the repository root with Zig, Node.js 22 or newer, and Firefox available on `PATH`.

```sh
node examples/app/visual-tests/check.mjs
```

The script builds the web gallery, starts a local server and a temporary headless Firefox profile, then compares seven captures. The desktop theme previews cover palette and spacing, the phone Media page covers wrapping, and the Actions and Settings pages cover keyboard focus. Three more captures show the tonal roles, the elevation levels and the backdrop blur. The Actions page also checks that a button changes its fill on hover and on press. The Input check uses Firefox's accessibility locator to find the textbox and switch by name and role. The Settings check exercises menu navigation, dialog tab order, Escape, and focus restoration.

The reference captures use Firefox 160.0 on Linux at device scale 1. Use the same browser and rendering environment for exact PNG comparisons. Set `PHANTOM_FIREFOX` to select a Firefox executable. When a capture differs, the script saves the actual image under `examples/app/zig-out/visual-tests/`.

Refresh the reference images after reviewing an intended visual change.

```sh
node examples/app/visual-tests/check.mjs --update
```
