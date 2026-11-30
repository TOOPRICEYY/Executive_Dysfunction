import { useEffect, useState } from "react";

/** Phone layout switch. Structure differs (as the native iOS and Mac apps did), not just spacing. */
export function useCompact(query = "(max-width: 700px)"): boolean {
  const get = () =>
    typeof matchMedia === "function" && matchMedia(query).matches;
  const [compact, setCompact] = useState(get);
  useEffect(() => {
    if (typeof matchMedia !== "function") return;
    const list = matchMedia(query);
    const change = () => setCompact(list.matches);
    list.addEventListener("change", change);
    return () => list.removeEventListener("change", change);
  }, [query]);
  return compact;
}
/** Re-render on a timer so "blocking now · until 14:00" and the now line stay true. */
export function useNow(ms = 30_000): Date {
  const [now, setNow] = useState(() => new Date());
  useEffect(() => {
    const t = setInterval(() => setNow(new Date()), ms);
    return () => clearInterval(t);
  }, [ms]);
  return now;
}
/** An open/closed choice remembered on this device only (a viewer convenience). */
export function useRemembered(
  key: string,
  fallback: boolean,
): [boolean, (v: boolean) => void] {
  const [value, setValue] = useState(() => {
    try {
      const v = localStorage.getItem(key);
      return v === null ? fallback : v === "1";
    } catch {
      return fallback;
    }
  });
  return [
    value,
    (v) => {
      setValue(v);
      try {
        localStorage.setItem(key, v ? "1" : "0");
      } catch {
        /* Per-viewer convenience only. */
      }
    },
  ];
}
