import Link from "next/link";
import { AgentIcon } from "@/components/agent-icons";
import { supportedAgents } from "@/lib/site";

const rowClass =
  "group flex items-center gap-3 border-t border-[var(--landing-rule)] py-3.5 transition-opacity hover:opacity-70 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-ring";

// A statement sheet beside a sheet that lists every agent Termio ships a
// manifest for, as plain rows on the panel, ending in the custom-CLI link.
export function Agents() {
  return (
    <section
      id="agents"
      className="grid gap-3 lg:grid-cols-[minmax(0,2fr)_minmax(0,3fr)]"
    >
      <div className="landing-panel flex min-h-[16rem] items-center p-6 sm:p-8 lg:p-10 lg:min-h-[24rem]">
        <h2 className="landing-type-display max-w-[26rem] text-pretty">
          <span className="text-[var(--landing-ink)]">Bring your agents.</span>{" "}
          <span className="text-[var(--landing-muted)]">
            Termio sets up status hooks for each one. Any other CLI runs too.
          </span>
        </h2>
      </div>

      <div className="landing-panel flex items-center p-6 sm:p-8 lg:p-10">
        <ul className="grid w-full grid-cols-2 gap-x-8 sm:grid-cols-3">
          {supportedAgents.map((agent) => (
            <li key={agent.name}>
              <a
                href={agent.href}
                target="_blank"
                rel="noreferrer"
                className={rowClass}
              >
                <AgentIcon
                  name={agent.name}
                  size={20}
                  className="text-[var(--landing-ink)]"
                />
                <span className="min-w-0">
                  <span className="block truncate text-base text-[var(--landing-ink)]">
                    {agent.name}
                  </span>
                  <span className="block truncate font-mono text-xs text-[var(--landing-muted)]">
                    {agent.command}
                  </span>
                </span>
              </a>
            </li>
          ))}
          <li>
            <Link href="/docs/custom-agents" className={rowClass}>
              <span
                aria-hidden="true"
                className="inline-flex size-5 shrink-0 items-center justify-center text-lg text-[var(--landing-muted)]"
              >
                +
              </span>
              <span className="min-w-0">
                <span className="block truncate text-base text-[var(--landing-ink)]">
                  Your own
                </span>
                <span className="block truncate text-xs text-[var(--landing-muted)]">
                  Add any CLI →
                </span>
              </span>
            </Link>
          </li>
        </ul>
      </div>
    </section>
  );
}
