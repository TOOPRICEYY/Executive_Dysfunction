/**
 * The preview fixture as its own script (`preview.js`), loaded by `main.tsx`
 * only for `?preview=1` with no native host. The app bundle never contains it.
 */
import { createPreviewAdapter } from "./preview.ts";

(globalThis as { HoldfastPreview?: unknown }).HoldfastPreview = {
  createPreviewAdapter,
};
