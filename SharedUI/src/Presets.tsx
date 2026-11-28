import { useRef } from "react";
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
        Each adds a Blocking Group with sites, a schedule and a lock. All of it
        stays editable.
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
  return (
    <details className="menu" ref={ref}>
      <summary
        className={`link${disabled ? " is-disabled" : ""}`}
        title="Adds a ready-made Blocking Group. Everything stays editable."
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
