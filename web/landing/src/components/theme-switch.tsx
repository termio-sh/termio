"use client";

import { useSyncExternalStore } from "react";
import { cn } from "@/lib/utils";

export type Theme = "system" | "light" | "dark";

export type ThemeLabels = {
  theme: string;
  themeSystem: string;
  themeLight: string;
  themeDark: string;
};

// Where the choice is kept, and the attribute the stylesheet keys on. The inline
// script in the root layout reads the same two names before first paint — keep
// them in step (see ThemeScript).
export const THEME_KEY = "termio-theme";
const LEGACY_THEME_KEY = "termio-docs-theme";

function apply(theme: Theme) {
  const root = document.documentElement;
  // Switch every colour on the same frame. The page background has no transition,
  // the hover-styled controls carry a 150ms one, and the library's sidebar carries
  // 250ms — so without this the new theme arrives as a staggered wipe across a
  // quarter of a second rather than as one change, which reads as a flicker.
  // The attribute suppresses transitions for exactly one frame (see globals.css);
  // hover and focus keep their easing the rest of the time.
  root.dataset.themeSwitching = "";

  // Storage can throw (Safari private mode); the attribute still switches the
  // page, the choice just will not outlive the tab.
  if (theme === "system") {
    delete root.dataset.theme;
  } else {
    root.dataset.theme = theme;
  }
  try {
    localStorage.removeItem(LEGACY_THEME_KEY);
    if (theme === "system") localStorage.removeItem(THEME_KEY);
    else localStorage.setItem(THEME_KEY, theme);
  } catch (error) {
    console.warn("Could not save the theme choice", error);
  }

  // Flush the new colours while the guard is still on. Toggling a universal
  // `transition: none` rule around the change makes Chrome drop the repaint that
  // the changed custom properties should have triggered: the sidebar kept the
  // previous theme's background until something else forced a reflow, even though
  // `--sidebar` already read the new value. Reading a computed style here forces
  // that recalculation at the one moment transitions are suppressed.
  void window.getComputedStyle(document.body).backgroundColor;

  // Two frames: the first lets the new colours paint with transitions still off,
  // the second takes the guard away. Removing it in a single rAF can land in the
  // same frame as the paint, which puts the transitions back before the colours
  // have changed and reinstates the wipe.
  //
  // The timer is not redundant. A hidden or throttled tab does not run rAF at all,
  // so a switch made as the tab goes to the background would strand the guard and
  // leave every transition on the page dead until the next one. Whichever fires
  // first wins; removing an absent attribute is harmless.
  const release = () => {
    delete root.dataset.themeSwitching;
  };
  requestAnimationFrame(() => requestAnimationFrame(release));
  setTimeout(release, 120);
}

// The `data-theme` attribute on <html> is the state — not this component.
// The docs render one switch in the desktop sidebar and another inside the
// mobile menu, and the landing has one in its footer; all of them have to agree,
// so they read the attribute rather than each holding a copy. That makes it an external store: a subscribe, a snapshot, and no
// local state to keep in sync.
function subscribe(onChange: () => void) {
  const observer = new MutationObserver(onChange);
  observer.observe(document.documentElement, {
    attributes: true,
    attributeFilter: ["data-theme"],
  });
  return () => observer.disconnect();
}

function readTheme(): Theme {
  const current = document.documentElement.dataset.theme;
  return current === "light" || current === "dark" ? current : "system";
}

// The server cannot know what the reader picked, so it renders no selection and
// the client fills one in. React calls this for the server pass and for the
// hydration pass, which is what keeps the two from disagreeing.
function readThemeOnServer(): undefined {
  return undefined;
}

// The site's appearance switch: System, Light, Dark. One choice covers the
// landing and the docs.
export function ThemeSwitch({
  labels,
  bare = false,
}: {
  labels: ThemeLabels;
  /** Drop the outline box, for a footer row of plain text. */
  bare?: boolean;
}) {
  const theme = useSyncExternalStore(subscribe, readTheme, readThemeOnServer);

  const options: { value: Theme; label: string; icon: React.ReactNode }[] = [
    { value: "system", label: labels.themeSystem, icon: <SystemIcon /> },
    { value: "light", label: labels.themeLight, icon: <SunIcon /> },
    { value: "dark", label: labels.themeDark, icon: <MoonIcon /> },
  ];

  return (
    <div
      className={cn(
        "inline-flex items-center gap-0.5",
        !bare && "rounded-lg border border-border p-0.5",
      )}
      role="group"
      aria-label={labels.theme}
    >
      {options.map((option) => {
        const active = theme === option.value;
        return (
          <button
            key={option.value}
            type="button"
            title={option.label}
            aria-label={option.label}
            aria-pressed={theme === undefined ? undefined : active}
            // No setTheme here: apply() moves the attribute, and the observer
            // above turns that into state — for every switch on the page.
            onClick={() => apply(option.value)}
            className={cn(
              "inline-flex h-6 w-6 items-center justify-center rounded-md transition-colors",
              active
                ? "bg-secondary text-foreground"
                : "text-muted-foreground hover:text-foreground",
            )}
          >
            {option.icon}
          </button>
        );
      })}
    </div>
  );
}

const iconProps = {
  viewBox: "0 0 24 24",
  fill: "none",
  stroke: "currentColor",
  strokeWidth: 2,
  strokeLinecap: "round" as const,
  strokeLinejoin: "round" as const,
  "aria-hidden": true,
  className: "h-3.5 w-3.5",
};

function SystemIcon() {
  return (
    <svg {...iconProps}>
      <rect x="2" y="3" width="20" height="14" rx="2" />
      <path d="M8 21h8M12 17v4" />
    </svg>
  );
}

function SunIcon() {
  return (
    <svg {...iconProps}>
      <circle cx="12" cy="12" r="4" />
      <path d="M12 2v2M12 20v2M4.9 4.9l1.4 1.4M17.7 17.7l1.4 1.4M2 12h2M20 12h2M4.9 19.1l1.4-1.4M17.7 6.3l1.4-1.4" />
    </svg>
  );
}

function MoonIcon() {
  return (
    <svg {...iconProps}>
      <path d="M21 12.8A9 9 0 1 1 11.2 3a7 7 0 0 0 9.8 9.8Z" />
    </svg>
  );
}
