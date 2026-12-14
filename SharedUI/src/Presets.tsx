import { useEffect, useRef } from "react";
import { CaretDown } from "@phosphor-icons/react";
import type { Preset } from "./contract.ts";
import { presetLock } from "./presentation.ts";

/** The empty dashboard's start: ready-made groups, or one built from scratch. */
export function PresetGrid({
  presets,
  disabled,
  onPick,
  onCustom,
}: {
  presets: Preset[];
  disabled: boolean;
  onPick(p: Preset): void;
  onCustom?: () => void;
}) {
  return (
    <div className="preset-start">
      <h3>Start with a preset</h3>
      <p>
        Each adds a Blocking Group with sites, a schedule and a lock, switched
        on. Making it stricter is always allowed; loosening it later follows
        its lock.
      </p>
      <div className="preset-grid">
        {presets.map((p) => (
          <button
            key={p.id}
            disabled={disabled}
            onClick={() => onPick(p)}
            data-preset={p.id}
          >
            <strong>{p.name}</strong>
            <span>{p.summary}</span>
            <em>{presetLock(p.lock)}</em>
          </button>
        ))}
      </div>
      {onCustom && (
        <button className="link" disabled={disabled} onClick={onCustom}>
          Or build your own
        </button>
      )}
    </div>
  );
}
/** "Start from preset" beside "New blocking group" on a wide screen. */
export function PresetMenu({
  presets,
  disabled,
  onPick,
}: {
  presets: Preset[];
  disabled: boolean;
  onPick(p: Preset): void;
}) {
  const ref = useRef<HTMLDetailsElement>(null);
  // Closes on a click outside it and on Escape, like any menu.
  useEffect(() => {
    const close = (e: Event) => {
      const menu = ref.current;
      if (!menu?.open) return;
      if (e instanceof KeyboardEvent) {
        if (e.key !== "Escape") return;
        menu.open = false;
        menu.querySelector("summary")?.focus();
      } else if (!menu.contains(e.target as Node)) menu.open = false;
    };
    document.addEventListener("pointerdown", close);
    document.addEventListener("keydown", close);
    return () => {
      document.removeEventListener("pointerdown", close);
      document.removeEventListener("keydown", close);
    };
  }, []);
  return (
    <details className="menu" ref={ref}>
      <summary
        className={`link${disabled ? " is-disabled" : ""}`}
        title="Adds a ready-made Blocking Group with its lock."
      >
        Start from preset{" "}
        <CaretDown size={12} weight="bold" aria-hidden="true" />
      </summary>
      <div className="menu-list" role="menu">
        {presets.map((p) => (
          <button
            key={p.id}
            role="menuitem"
            disabled={disabled}
            onClick={() => {
              ref.current?.removeAttribute("open");
              onPick(p);
            }}
          >
            <strong>{p.name}</strong>
            <span>{p.summary}</span>
          </button>
        ))}
      </div>
    </details>
  );
}
