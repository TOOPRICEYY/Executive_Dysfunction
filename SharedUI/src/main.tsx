import { createRoot } from "react-dom/client";
import { App } from "./App.tsx";
import { readPreference } from "./Settings.tsx";
import { nativeAdapter } from "./bridge.ts";
import { createPreviewAdapter } from "./preview.ts";
import "./style.css";

const params = new URLSearchParams(location.search);
// A missing host is an error, not permission to silently use fake state.
const adapter =
  nativeAdapter() ??
  (params.get("preview") === "1"
    ? createPreviewAdapter(params.get("reference") === "swiftui")
    : null);
document.documentElement.dataset.theme = readPreference("theme", "light");
document.documentElement.dataset.accent = readPreference(
  "accent",
  "themeDefault",
);
createRoot(document.getElementById("root")!).render(
  <App connection={adapter} />,
);
window.addEventListener("pagehide", () => adapter?.dispose(), { once: true });
