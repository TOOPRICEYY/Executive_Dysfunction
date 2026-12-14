import { createRoot } from "react-dom/client";
import { App } from "./App.tsx";
import { readPreference } from "./Settings.tsx";
import { nativeAdapter } from "./bridge.ts";
import type { Adapter } from "./contract.ts";
import "./style.css";

type PreviewModule = Pick<
  typeof import("./preview.ts"),
  "createPreviewAdapter"
>;
/**
 * The in-memory fixture, fetched only when asked for: it is a separate
 * script (built from `preview-entry.ts`), so the app bundle never ships it.
 */
function loadPreview(): Promise<PreviewModule> {
  return new Promise((resolve, reject) => {
    const script = document.createElement("script");
    script.src = "./preview.js";
    script.onload = () => {
      const loaded = (globalThis as { HoldfastPreview?: PreviewModule })
        .HoldfastPreview;
      if (loaded) resolve(loaded);
      else reject(new Error("The UI preview did not load."));
    };
    script.onerror = () => reject(new Error("The UI preview did not load."));
    document.head.append(script);
  });
}

const params = new URLSearchParams(location.search);
document.documentElement.dataset.theme = readPreference("theme", "light");
document.documentElement.dataset.accent = readPreference(
  "accent",
  "themeDefault",
);
const root = createRoot(document.getElementById("root")!);
const start = (adapter: Adapter | null) => {
  root.render(<App connection={adapter} />);
  window.addEventListener("pagehide", () => adapter?.dispose(), {
    once: true,
  });
};
// A missing host is an error, not permission to silently use fake state.
const native = nativeAdapter();
if (native || params.get("preview") !== "1") start(native);
else
  loadPreview().then(
    (preview) =>
      start(preview.createPreviewAdapter(params.get("reference") === "swiftui")),
    () => start(null),
  );
