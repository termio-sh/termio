import Image from "next/image";
import Link from "next/link";
import { HeroTabs } from "@/components/hero-tabs";
import { downloadUrl, githubUrl, heroSlides } from "@/lib/site";

// First screen: the aurora stage with the app beside a plain sheet. The sheet's
// one sentence sits in the middle of the free space, and its one pill is pinned
// to the bottom-left corner.
export function Hero() {
  return (
    <section
      id="top"
      className="grid gap-3 lg:min-h-[calc(100svh-4rem)] lg:grid-cols-[minmax(0,3fr)_minmax(0,2fr)]"
    >
      <HeroTabs
        slides={heroSlides}
        header={
          <Link
            href="/"
            aria-label="Termio home"
            className="block w-fit rounded-[10px] focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-white"
          >
            <Image
              src="/logo.png"
              alt=""
              width={88}
              height={88}
              priority
              className="size-11"
            />
          </Link>
        }
      />

      <div className="landing-panel flex min-h-[22rem] flex-col p-6 sm:min-h-[26rem] sm:p-8 lg:p-10">
        <div className="flex flex-1 items-center py-10">
          <h1 className="landing-type-display max-w-[30rem] text-pretty">
            <span className="text-[var(--landing-ink)]">
              Orchestrate your fleet of agents.
            </span>{" "}
            <span className="text-[var(--landing-muted)]">
              A native Mac terminal for Claude Code, Codex and every other
              agent.
            </span>
          </h1>
        </div>
        <div className="flex flex-wrap items-center gap-x-5 gap-y-3">
          <a href={downloadUrl} className="landing-pill">
            Download for Mac
          </a>
          <a
            href={githubUrl}
            target="_blank"
            rel="noreferrer"
            className="landing-link text-[var(--landing-ink)]"
          >
            View on GitHub
          </a>
          <span className="font-mono text-xs text-[var(--landing-subtle)]">
            Requires macOS 14 or later
          </span>
        </div>
      </div>
    </section>
  );
}
