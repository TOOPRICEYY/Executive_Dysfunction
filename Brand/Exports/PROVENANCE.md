# Holdfast icon exports

The selected **Escaping Path Labyrinth** identity uses a single-path labyrinth with one river-blue route beginning at the center and escaping beyond the boundary. It represents movement through complexity without dead ends, with the blue path communicating regained direction.

The source labyrinth was preserved exactly. The route uses vivid sRGB blue `#168BFF` and was computed from the thresholded open corridor before being composited deterministically. It uses a constant fourteen-analysis-pixel width—the widest uniform stroke that clears the route's narrowest bottleneck—with a 23.1-analysis-pixel-radius dot centered on the interior terminal point. After composition, the complete mark was rotated 180 degrees, enlarged uniformly to 110%, and mirrored horizontally; applying those transforms to the maze and route together preserves their registration. The saved verification report ([`labyrinth-route-verification.json`](labyrinth-route-verification.json)) confirms one unbranched route, exactly two endpoints, and zero black-wall intersections before the topology-preserving whole-mark transforms.

The verified source was produced on 2026-08-14. The production master, [`Holdfast-AppIcon-1024.png`](Holdfast-AppIcon-1024.png), was normalized to an opaque 1024×1024 sRGB PNG, then resized deterministically with ImageMagick for each platform slot (the `Holdfast-Icon-*.png` files here are the standard 16–512 px exports). Apple assets contain no pre-applied corner mask; iOS and macOS apply their own presentation treatment. The Windows ICO embeds 16, 32, 48, 64, 128, and 256 pixel representations.

## What is tracked here

The master, the standard size exports, the route verification report, this file, and [`manifest.json`](manifest.json) are the complete brand source of record. The exploratory concept renders, including the 1254 px source the master was derived from (`Brand/Concepts/labyrinth-blue-escape-final.png`), are no longer tracked; they remain in git history (last present at commit `98c5ec6`), and `manifest.json` keeps that source's SHA-256 so a recovered copy can be checked.

## Adaptive icon variants (iOS only)

Fourteen adaptive variants—seven highlight choices in light and dark modes—are generated reproducibly from the master by `Scripts/generate-holdfast-icon-variants.mjs`. The highlight transformation changes only the escaping route, including its antialiased edge. Dark mode inverts the neutral paper-and-maze treatment while compositing the selected route color back unchanged.

The generator writes each variant straight into the iOS asset catalog as `Sources/App/Assets.xcassets/HoldfastIcon<Theme><Highlight>.appiconset`, and also writes the light theme-default variant into the primary iOS `AppIcon.appiconset` so a fresh install never shows an icon change. iOS registers the other thirteen as alternate app icons and switches between them with `setAlternateIconName` to follow the chosen theme and highlight. The asset catalog is the variants' only tracked home. The generator still drops intermediate PNGs into `Brand/Exports/Variants/` as it runs; that directory is a by-product, not source of record, and should not be committed.

macOS has no dynamic icon. The Mac app ships the single primary `Sources/MacApp/Assets.xcassets/AppIcon.appiconset`, resized directly from the master, and does not change its application or Dock icon at runtime.

`manifest.json` records the source checksum, export locations, dimensions, and SHA-256 checksums for the master, the route verification report, and the Windows icon.
