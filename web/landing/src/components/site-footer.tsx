import Link from "next/link";
import { Logo } from "@/components/logo";
import { ThemeSwitch } from "@/components/theme-switch";
import { discordUrl, githubUrl, testflightUrl } from "@/lib/site";

type FooterLink = {
  label: string;
  href: string;
  external?: boolean;
  ariaLabel?: string;
};

const defaultFooterLinks: FooterLink[] = [
  { label: "Changelog", href: "/changelog" },
  { label: "Docs", href: "/docs" },
  { label: "GitHub", href: githubUrl, external: true },
  { label: "iOS Beta", href: testflightUrl, external: true },
  { label: "Privacy", href: "/privacy" },
  { label: "Terms", href: "/terms" },
];

const landingFooterLinks: FooterLink[] = [
  { label: "Docs", href: "/docs" },
  { label: "Changelog", href: "/changelog" },
  {
    label: "Discord",
    href: discordUrl,
    external: true,
    ariaLabel: "Join the Termio Discord",
  },
  {
    label: "GitHub",
    href: githubUrl,
    external: true,
    ariaLabel: "Termio on GitHub",
  },
  { label: "iOS Beta", href: testflightUrl, external: true },
  { label: "Privacy", href: "/privacy" },
  { label: "Terms", href: "/terms" },
];

// One mono baseline: wordmark and copyright on the left, a hairline across the
// middle, links and the appearance switch on the right.
const themeLabels = {
  theme: "Appearance",
  themeSystem: "System appearance",
  themeLight: "Light",
  themeDark: "Dark",
};
// Read once at module load: the page is static, so the year is the build's year.
const year = new Date().getFullYear();

export function SiteFooter({
  variant = "default",
}: {
  variant?: "default" | "landing";
}) {
  if (variant === "landing") {
    return (
      <footer className="mt-6 sm:mt-7 lg:mt-8">
        <div className="flex flex-wrap items-baseline gap-x-5 gap-y-2.5 font-mono text-[0.875rem] text-[var(--landing-ink)] sm:flex-nowrap">
          <Link
            href="/"
            aria-label="Termio home"
            className="group shrink-0 self-center rounded-md focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-ring"
          >
            <Logo size="sm" />
          </Link>
          <span
            aria-hidden="true"
            className="hidden h-px min-w-1.5 flex-1 self-center bg-[var(--landing-rule)] sm:block"
          />
          <nav
            className="flex flex-wrap items-baseline gap-x-5 gap-y-2"
            aria-label="Footer"
          >
            {landingFooterLinks.map((link) => (
              <a
                key={link.label}
                href={link.href}
                target={link.external ? "_blank" : undefined}
                rel={link.external ? "noreferrer" : undefined}
                aria-label={link.ariaLabel}
                className="shrink-0 underline-offset-4 hover:underline"
              >
                {link.label}
              </a>
            ))}
          </nav>
          <span className="shrink-0">© {year}</span>
          <span className="self-center">
            <ThemeSwitch labels={themeLabels} bare />
          </span>
        </div>
      </footer>
    );
  }

  return (
    <footer className="pb-8 pt-16 sm:pb-14">
      <div className="mx-auto flex w-full max-w-6xl flex-wrap items-center gap-x-5 gap-y-3 px-5 font-mono text-xs text-muted-foreground sm:px-8">
        <span>© {year} Termio</span>
        <span className="text-muted-foreground/80">
          Built for AI Builders by AI Builders.
        </span>
        <span
          aria-hidden="true"
          className="hidden h-px min-w-6 flex-1 bg-border sm:block"
        />
        <nav
          className="flex flex-wrap items-center gap-x-4 gap-y-2"
          aria-label="Footer"
        >
          {defaultFooterLinks.map((link) => (
            <a
              key={link.label}
              href={link.href}
              target={link.external ? "_blank" : undefined}
              rel={link.external ? "noreferrer" : undefined}
              className="py-1 underline-offset-4 transition-colors hover:text-foreground hover:underline"
            >
              {link.label}
            </a>
          ))}
        </nav>
        <ThemeSwitch labels={themeLabels} />
      </div>
    </footer>
  );
}
