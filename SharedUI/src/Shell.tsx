import type React from "react";
import { useEffect, useRef, useState, type ReactNode } from "react";
import {
  ClockCounterClockwise,
  Gear,
  House,
  Plus,
  ShieldCheck,
  SquaresFour,
  Stack,
} from "@phosphor-icons/react";
import type { Preset } from "./contract.ts";
import { ThemeSwitch } from "./Settings.tsx";

export type Page = "Status" | "Retreats" | "History" | "Settings";
const pageIcons = {
  Status: SquaresFour,
  Retreats: House,
  History: ClockCounterClockwise,
  Settings: Gear,
};
export const pageTitle = (p: Page) => (p === "Status" ? "Dashboard" : p);

export function Navigation({
  pages,
  page,
  compact,
  onPage,
}: {
  pages: Page[];
  page: Page;
  compact: boolean;
  onPage(p: Page): void;
}) {
  return (
    <nav aria-label="Main navigation">
      {pages.map((p) => {
        const Icon = pageIcons[p];
        return (
          <button
            key={p}
            aria-current={page === p ? "page" : undefined}
            onClick={() => onPage(p)}
          >
            <Icon size={compact ? 22 : 20} aria-hidden="true" />
            <span>{pageTitle(p)}</span>
          </button>
        );
      })}
    </nav>
  );
}

/** What the phone's "+" menu can add; each is absent when the host lacks it. */
export interface AddActions {
  onLockdown?: () => void;
  onNewGroup?: () => void;
  onNewRetreat?: () => void;
  presets: Preset[];
  onPreset?: (p: Preset) => void;
}
/** The phone's title bar. The dashboard's has the "+" menu. */
export function TopBar({
  page,
  busy,
  add,
}: {
  page: Page;
  busy: boolean;
  add?: AddActions;
}) {
  const [open, setOpen] = useState(false);
  const menu = useRef<HTMLDivElement>(null);
  const toggle = useRef<HTMLButtonElement>(null);
  const items = () => [
    ...(menu.current?.querySelectorAll<HTMLButtonElement>(
      '[role="menuitem"]:not(:disabled)',
    ) ?? []),
  ];
  /** Closes the menu; from the keyboard, focus goes back to "+". */
  const close = (refocus: boolean) => {
    setOpen(false);
    if (refocus) toggle.current?.focus();
  };
  // The menu closes on a tap outside it and on Escape.
  useEffect(() => {
    if (!open) return;
    // Opening moves focus to the first item, so arrows work straight away.
    items()[0]?.focus();
    const outside = (e: PointerEvent) => {
      if (!menu.current?.contains(e.target as Node)) close(false);
    };
    const escape = (e: KeyboardEvent) => {
      if (e.key === "Escape") close(true);
    };
    document.addEventListener("pointerdown", outside);
    document.addEventListener("keydown", escape);
    return () => {
      document.removeEventListener("pointerdown", outside);
      document.removeEventListener("keydown", escape);
    };
  }, [open]);
  /** Up and Down move through the items, wrapping; Home and End jump. */
  const arrows = (e: React.KeyboardEvent) => {
    const list = items();
    if (!list.length) return;
    const at = list.indexOf(document.activeElement as HTMLButtonElement);
    const next =
      e.key === "ArrowDown"
        ? (at + 1) % list.length
        : e.key === "ArrowUp"
          ? (at - 1 + list.length) % list.length
          : e.key === "Home"
            ? 0
            : e.key === "End"
              ? list.length - 1
              : -1;
    if (next < 0) return;
    e.preventDefault();
    list[next].focus();
  };
  const hasItems =
    !!add &&
    !!(
      add.onLockdown ||
      add.onNewGroup ||
      add.onNewRetreat ||
      (add.onPreset && add.presets.length)
    );
  return (
    <header className="top-bar">
      {/* The dashboard's own headline is its h1; here the title is a label. */}
      {page === "Status" ? (
        <span className="top-title">Dashboard</span>
      ) : (
        <h1 className="top-title">{page}</h1>
      )}
      {add && hasItems && (
        <div className="plus-menu" ref={menu}>
          <button
            ref={toggle}
            aria-label="Add"
            aria-haspopup="menu"
            aria-expanded={open}
            onClick={() => setOpen(!open)}
            onKeyDown={(e) => {
              if (e.key === "ArrowDown" && !open) {
                e.preventDefault();
                setOpen(true);
              }
            }}
          >
            <Plus size={18} weight="bold" aria-hidden="true" />
          </button>
          {open && (
            <div
              className="menu-list"
              role="menu"
              aria-label="Add"
              // A dialog an item opens hands focus back to "+": the item is gone.
              onClickCapture={() => toggle.current?.focus()}
              onClick={() => setOpen(false)}
              onKeyDown={arrows}
            >
              {add.onLockdown && (
                <button
                  role="menuitem"
                  disabled={busy}
                  onClick={add.onLockdown}
                >
                  <ShieldCheck size={16} aria-hidden="true" /> Lockdown
                </button>
              )}
              {add.onNewGroup && (
                <button
                  role="menuitem"
                  disabled={busy}
                  onClick={add.onNewGroup}
                >
                  <Plus size={16} aria-hidden="true" /> New blocking group
                </button>
              )}
              {add.onNewRetreat && (
                <button
                  role="menuitem"
                  disabled={busy}
                  onClick={add.onNewRetreat}
                >
                  <House size={16} aria-hidden="true" /> New retreat
                </button>
              )}
              {add.onPreset &&
                add.presets.map((p) => (
                  <button
                    role="menuitem"
                    key={p.id}
                    disabled={busy}
                    onClick={() => add.onPreset?.(p)}
                  >
                    <Stack size={16} aria-hidden="true" /> {p.name}
                  </button>
                ))}
            </div>
          )}
        </div>
      )}
    </header>
  );
}

/** The wide screen's sidebar: pages, then Settings and the theme. */
export function Sidebar({
  navigation,
  page,
  onPage,
}: {
  navigation: ReactNode;
  page: Page;
  onPage(p: Page): void;
}) {
  return (
    <aside className="sidebar">
      <a
        className="wordmark"
        href="#status"
        onClick={(e) => {
          e.preventDefault();
          onPage("Status");
        }}
      >
        Holdfast
      </a>
      {navigation}
      <nav aria-label="Preferences">
        <button
          aria-current={page === "Settings" ? "page" : undefined}
          onClick={() => onPage("Settings")}
        >
          <Gear size={20} aria-hidden="true" />
          Settings
        </button>
      </nav>
      <ThemeSwitch />
    </aside>
  );
}
