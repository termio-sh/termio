import { GitHubStarCount } from "@/components/github-star-count";
import { HeroGradient } from "@/components/hero-gradient";
import { downloadUrl, githubApiUrl, githubUrl } from "@/lib/site";

// Server-rendered star count so the number is in the initial HTML with no
// pop-in; GitHubStarCount then refreshes it client-side from /api/github-stars.
// Rendering must never depend on the GitHub API being up: any failure just
// drops the count and keeps the button.
async function fetchStarCount(): Promise<number | null> {
  try {
    const response = await fetch(githubApiUrl, {
      next: { revalidate: 3600 },
    });
    if (!response.ok) return null;
    const repo = (await response.json()) as { stargazers_count?: number };
    return typeof repo.stargazers_count === "number"
      ? repo.stargazers_count
      : null;
  } catch (error) {
    console.warn("Could not read the GitHub star count", error);
    return null;
  }
}

// The closing stage on the same live aurora as the hero: one sentence in the
// middle of the picture, one pill in the bottom-left corner, and the repo as a
// plain link beside it.
export async function CtaBand() {
  const starCount = await fetchStarCount();
  return (
    <section aria-labelledby="cta-heading">
      <div className="dark landing-stage relative isolate flex min-h-[22rem] flex-col overflow-hidden rounded-[22px] bg-[#070710] p-6 sm:min-h-[26rem] sm:p-8 lg:p-10 lg:min-h-[28rem]">
        <HeroGradient className="absolute inset-0 -z-10" />
        <div aria-hidden="true" className="landing-grain -z-10" />
        <div className="flex flex-1 items-center py-10">
          <h2
            id="cta-heading"
            className="landing-type-display max-w-[30rem] text-pretty"
          >
            <span className="text-white">Stop babysitting terminals.</span>{" "}
            <span className="text-white/60">Requires macOS 14 or later</span>
          </h2>
        </div>
        <div className="flex flex-wrap items-center gap-x-5 gap-y-3">
          <a href={downloadUrl} className="landing-pill landing-pill-light">
            Download for Mac
          </a>
          <a
            href={githubUrl}
            target="_blank"
            rel="noreferrer"
            className="landing-link inline-flex items-center text-white"
          >
            Star on GitHub
            <GitHubStarCount initialStars={starCount} />
          </a>
        </div>
      </div>
    </section>
  );
}
