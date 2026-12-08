import {
  Accordion,
  AccordionItem,
  AccordionTrigger,
  AccordionContent,
} from "@/components/ui/accordion";
import Link from "next/link";

// Plain strings (not JSX) so the same copy feeds both the rendered accordion
// and the FAQPage structured data below. Only the questions a visitor asks
// before downloading; the rest live in the docs.
const faqs: { question: string; answer: string }[] = [
  {
    question: "Is Termio free?",
    answer: "Yes. Termio is free and open source. No account, no cloud.",
  },
  {
    question:
      "What happens to a running agent when I quit Termio or close the laptop?",
    answer:
      "Tabs are hosted by termiod, not the app window. Quit Termio, sleep the laptop, or reboot — the agent keeps running. Reattach restores the exact screen.",
  },
  {
    question: "Can I run agents on a remote machine?",
    answer:
      "Yes. Any Linux VPS you can ssh to — Termio reads ~/.ssh/config and never rewrites it. Set Up copies one binary over SSH, starts the daemon, and installs the agents’ hooks there. Local and remote tabs run through the same host.",
  },
  {
    question: "How is this different from Zed remote or VS Code Remote?",
    answer:
      "A tab lives on the machine, not in the connection. Drop the link and the agent keeps running; reattach restores the exact screen. Zed Remote and VS Code Remote keep remote work inside a live connection.",
  },
  {
    question: "How is this different from tmux?",
    answer:
      "tmux is a prefix-key multiplexer you attach a terminal to. Termio is a native Mac app with its own session host — the same tabs on this Mac, a remote box, or the iPhone companion. You don’t have to learn tmux. There is no prefix key to remember.",
  },
  {
    question: "Is my code private?",
    answer:
      "Yes. No account, no cloud, no telemetry. Code never leaves machines you own.",
  },
];

// FAQPage structured data so the questions are eligible for rich results.
const faqJsonLd = {
  "@context": "https://schema.org",
  "@type": "FAQPage",
  mainEntity: faqs.map((faq) => ({
    "@type": "Question",
    name: faq.question,
    acceptedAnswer: { "@type": "Answer", text: faq.answer },
  })),
};

export function Faq() {
  return (
    <section
      id="faq"
      className="grid gap-3 lg:grid-cols-[minmax(0,2fr)_minmax(0,3fr)]"
    >
      <script
        type="application/ld+json"
        dangerouslySetInnerHTML={{ __html: JSON.stringify(faqJsonLd) }}
      />
      <div className="landing-panel flex min-h-[16rem] flex-col p-6 sm:p-8 lg:p-10">
        <div className="flex flex-1 items-center py-10">
          <h2 className="landing-type-display max-w-[26rem] text-pretty">
            <span className="text-[var(--landing-ink)]">Questions.</span>{" "}
            <span className="text-[var(--landing-muted)]">
              The docs go deeper, or reach out and a human will help.
            </span>
          </h2>
        </div>
        <Link href="/docs" className="landing-pill">
          Read the docs
        </Link>
      </div>

      <div className="landing-panel p-6 sm:p-8 lg:p-10">
        <Accordion>
          {faqs.map((faq) => (
            <AccordionItem
              key={faq.question}
              value={faq.question}
              className="border-[var(--landing-rule)]"
            >
              <AccordionTrigger className="items-center py-5 text-[1.0625rem] font-normal tracking-[-0.01em] text-[var(--landing-ink)] hover:no-underline hover:opacity-75">
                {faq.question}
              </AccordionTrigger>
              <AccordionContent className="pr-8 pb-5 text-base leading-[1.6] text-[var(--landing-muted)]">
                <p>{faq.answer}</p>
              </AccordionContent>
            </AccordionItem>
          ))}
        </Accordion>
      </div>
    </section>
  );
}
