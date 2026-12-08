import Link from "next/link";
import { cn } from "@/lib/utils";
import { Logo } from "@/components/logo";
import { AppleMark, GitHubMark } from "@/components/section-label";
import { navLinks, downloadUrl, discordUrl, githubUrl } from "@/lib/site";

// Discord's mascot glyph, sized to sit inline with the nav links.
function DiscordMark({ className }: { className?: string }) {
  return (
    <svg
      viewBox="0 0 24 24"
      fill="currentColor"
      aria-hidden="true"
      className={className}
    >
      <path d="M20.317 4.369A19.79 19.79 0 0 0 16.558 3.2a.074.074 0 0 0-.079.037c-.34.607-.719 1.4-.984 2.023a18.27 18.27 0 0 0-5.487 0 12.6 12.6 0 0 0-.997-2.023.077.077 0 0 0-.079-.037A19.74 19.74 0 0 0 3.677 4.37a.07.07 0 0 0-.032.027C1.533 7.55.94 10.65 1.219 13.71a.082.082 0 0 0 .031.056 19.9 19.9 0 0 0 5.993 3.03.077.077 0 0 0 .084-.028c.462-.63.874-1.295 1.226-1.994a.076.076 0 0 0-.041-.106 13.1 13.1 0 0 1-1.872-.892.077.077 0 0 1-.008-.128c.126-.094.252-.192.372-.291a.074.074 0 0 1 .077-.01c3.928 1.793 8.18 1.793 12.062 0a.074.074 0 0 1 .078.009c.12.099.246.198.373.292a.077.077 0 0 1-.006.127c-.598.35-1.22.645-1.873.892a.077.077 0 0 0-.041.107c.36.698.772 1.362 1.225 1.993a.076.076 0 0 0 .084.028 19.84 19.84 0 0 0 6.002-3.03.077.077 0 0 0 .032-.055c.334-3.54-.559-6.61-2.365-9.314a.06.06 0 0 0-.031-.028zM8.02 11.848c-1.182 0-2.156-1.085-2.156-2.419 0-1.333.955-2.419 2.156-2.419 1.21 0 2.175 1.096 2.156 2.42 0 1.333-.955 2.418-2.156 2.418zm7.975 0c-1.182 0-2.157-1.085-2.157-2.419 0-1.333.955-2.419 2.157-2.419 1.21 0 2.175 1.096 2.156 2.42 0 1.333-.946 2.418-2.156 2.418z" />
    </svg>
  );
}

const navItemClass =
  "inline-flex items-center gap-1.5 rounded-md px-2.5 py-1.5 text-sm text-muted-foreground transition-colors duration-150 hover:text-foreground sm:px-3";

// One bar across the top, aligned to the page's 6xl column: the wordmark on
// the left at every width, quiet text links and the Download button on the right.
export function SiteNav() {
  return (
    <header className="fixed inset-x-0 top-0 z-50 border-b border-border/60 bg-background/80 backdrop-blur-md">
      <div className="mx-auto flex h-14 w-full max-w-6xl items-center justify-between px-5 sm:px-8">
        <Link
          href="/"
          className="group rounded-md focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-ring"
          aria-label="Termio home"
        >
          {/* Below 400px the bar drops the wordmark and Discord, so Docs,
              GitHub and Download still fit a 320px screen. */}
          <Logo className="max-[399px]:[&>span:last-child]:hidden" />
        </Link>

        <nav aria-label="Primary" className="flex items-center gap-0.5">
          {navLinks.map((link) => (
            <a
              key={link.href}
              href={link.href}
              className={cn(
                navItemClass,
                link.href === "/changelog" && "hidden sm:inline-flex",
              )}
            >
              {link.label}
            </a>
          ))}
          <a
            href={discordUrl}
            target="_blank"
            rel="noreferrer"
            aria-label="Join the Termio Discord"
            className={cn(navItemClass, "max-[399px]:hidden")}
          >
            <DiscordMark className="h-4 w-4" />
            <span className="hidden md:inline">Discord</span>
          </a>
          <a
            href={githubUrl}
            target="_blank"
            rel="noreferrer"
            aria-label="Termio on GitHub"
            className={navItemClass}
          >
            <GitHubMark className="h-4 w-4" />
            <span className="hidden md:inline">GitHub</span>
          </a>
          <a
            href={downloadUrl}
            className="ml-2 inline-flex items-center gap-1.5 rounded-full bg-primary px-3.5 py-1.5 text-sm font-medium text-primary-foreground transition-opacity duration-150 hover:opacity-[0.84] active:scale-[0.98]"
          >
            <AppleMark className="h-3.5 w-3.5" />
            Download
          </a>
        </nav>
      </div>
    </header>
  );
}
