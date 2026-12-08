import { FeatureVideo } from "@/components/feature-video";
import { cn } from "@/lib/utils";
import { testflightUrl } from "@/lib/site";

// One panel per feature, two to a row: the picture floats in the upper part of
// the panel, and one sentence sits at the bottom left, the title in ink and the
// rest in grey at the same size. Every picture is a silent, level loop rendered
// from a real capture (termio-sh/launch-video, 20261024-landing-* and
// 20261025-ios-simulator/site). The last panel spans the row and lists where
// Termio runs.
const rows = [
  {
    title: "See which agent needs you.",
    blurb: "Every tab shows working, done or waiting on you.",
    video: "session-status",
    label:
      "Termio's sidebar: one agent turns orange because it needs you, two turn green as they finish",
  },
  {
    title: "Quit Termio. Agents keep going.",
    blurb:
      "Tabs keep running in the background, so reopening brings back the same screen.",
    video: "survive-quit",
    label:
      "Termio quits with Command-Q and reopens on the same tab, where the agent has read further",
  },
  {
    title: "Agents test your iOS app in a pane.",
    blurb: (
      <>
        They launch and tap it with{" "}
        <code className="whitespace-nowrap font-mono text-[0.9em]">
          termio sim
        </code>
        , and you can type into the same simulator.
      </>
    ),
    video: "ios-simulator",
    label:
      "Claude Code launches TermioMobile in the Simulator pane with termio sim, taps through to an address field, and the person types an address into it",
  },
  {
    title: "Every agent, one switch.",
    blurb: "Turn one on and Termio installs its hooks on every machine.",
    video: "agents",
    label:
      "Agent settings: the switches for OpenCode, Amp, Droid, Copilot, Kimi and Qwen Code turn on one by one",
  },
  {
    title: "Your tabs, on your phone.",
    blurb: "Check progress and answer prompts from your iPhone.",
    video: "phone",
    label:
      "The iPhone app: open a project, see Claude Code's live terminal, tap the prompt and type",
    link: { label: "Get the iOS beta", href: testflightUrl },
    platforms: [
      { label: "Apps", items: ["Mac", "iPhone"], outline: false },
      { label: "Server only", items: ["Linux"], outline: true },
    ],
  },
] as const;

// The picture floats in the upper part of the sheet on a soft shadow, with no
// frame of its own.
function FeaturePicture({ video, label }: { video: string; label: string }) {
  return (
    <div className="flex flex-1 items-center justify-center px-2 py-10 sm:px-4 sm:py-14 lg:py-16">
      <div className="shadow-soft group relative aspect-video w-full overflow-hidden rounded-[12px]">
        <FeatureVideo name={video} label={label} />
      </div>
    </div>
  );
}

export function Features() {
  return (
    <section
      id="features"
      className="grid scroll-mt-6 gap-3 lg:grid-cols-2"
    >
      {rows.map((row, i) => {
        const wide = i === rows.length - 1 && rows.length % 2 === 1;
        return (
          <div
            key={row.title}
            className={cn(
              "landing-panel flex flex-col p-6 sm:p-8 lg:p-10",
              // Two cards in a row share one picture row and one text row, so
              // the pictures and the first lines of text line up across them
              // whatever each sentence's length.
              wide
                ? "lg:col-span-2 lg:row-span-2 lg:grid lg:grid-cols-2 lg:gap-10"
                : "lg:row-span-2 lg:grid lg:grid-rows-subgrid lg:gap-y-0",
            )}
          >
            <FeaturePicture video={row.video} label={row.label} />
            <div
              className={cn(
                "flex flex-col items-start",
                wide ? "lg:justify-center" : "lg:justify-start",
              )}
            >
              <h3 className="landing-type-normal max-w-[34rem] text-pretty">
                <span className="text-[var(--landing-ink)]">{row.title}</span>{" "}
                <span className="text-[var(--landing-muted)]">{row.blurb}</span>
              </h3>
              {"platforms" in row ? (
                <dl className="mt-7 grid grid-cols-[auto_1fr] items-center gap-x-8 gap-y-3">
                  {row.platforms.map((group) => (
                    <div key={group.label} className="contents">
                      <dt className="text-base text-[var(--landing-muted)]">
                        {group.label}
                      </dt>
                      <dd className="flex flex-wrap gap-2">
                        {group.items.map((item) => (
                          <span
                            key={item}
                            className={
                              group.outline
                                ? "landing-chip-outline"
                                : "landing-chip"
                            }
                          >
                            {item}
                          </span>
                        ))}
                      </dd>
                    </div>
                  ))}
                </dl>
              ) : null}
              {"link" in row ? (
                <a href={row.link.href} className="landing-pill mt-7">
                  {row.link.label}
                </a>
              ) : null}
            </div>
          </div>
        );
      })}
    </section>
  );
}
