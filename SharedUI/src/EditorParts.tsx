import type React from "react";
import { useId } from "react";
import { CaretDown } from "@phosphor-icons/react";

/**
 * One section of the editor. On a phone each one collapses to its title and a
 * one-line summary, so no section needs endless scrolling.
 */
export function Section({
  title,
  summary,
  collapsible,
  open,
  onToggle,
  children,
}: {
  title: string;
  summary: string;
  collapsible: boolean;
  open: boolean;
  onToggle(): void;
  children: React.ReactNode;
}) {
  const body = useId();
  const shown = !collapsible || open;
  return (
    <section
      className={`editor-section${shown ? "" : " is-closed"}`}
      aria-label={title}
    >
      <header>
        {collapsible ? (
          <h3>
            <button
              type="button"
              className="section-toggle"
              aria-expanded={open}
              aria-controls={body}
              onClick={onToggle}
            >
              <span>
                {title}
                <small>{summary}</small>
              </span>
              <CaretDown
                size={14}
                weight="bold"
                className="collapse-caret"
                aria-hidden="true"
              />
            </button>
          </h3>
        ) : (
          <>
            <h3>{title}</h3>
            <p>{summary}</p>
          </>
        )}
      </header>
      {shown && (
        <div className="section-body" id={body}>
          {children}
        </div>
      )}
    </section>
  );
}
