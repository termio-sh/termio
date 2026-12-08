import { Hero } from "@/components/sections/hero";
import { Agents } from "@/components/sections/agents";
import { Features } from "@/components/sections/features";
import { Faq } from "@/components/sections/faq";
import { CtaBand } from "@/components/sections/cta-band";
import { SiteFooter } from "@/components/site-footer";
import type { Viewport } from "next";
import { Inter } from "next/font/google";
import { downloadUrl } from "@/lib/site";

// The landing page's one text face: a neutral grotesque at regular weight.
// Docs and legal pages keep the system font.
const landingFont = Inter({
  subsets: ["latin"],
  weight: ["400", "500"],
  variable: "--font-landing",
  display: "swap",
});

// The browser chrome takes the page's paper colour.
export const viewport: Viewport = {
  themeColor: [
    { media: "(prefers-color-scheme: light)", color: "#f5f5f5" },
    { media: "(prefers-color-scheme: dark)", color: "#0e0e0e" },
  ],
};

// SoftwareApplication structured data — tells search engines this page is a
// free, native macOS developer app with a direct download.
const appJsonLd = {
  "@context": "https://schema.org",
  "@type": "SoftwareApplication",
  name: "Termio",
  operatingSystem: "macOS",
  applicationCategory: "DeveloperApplication",
  offers: { "@type": "Offer", price: "0", priceCurrency: "USD" },
  url: "https://www.termio.sh",
  downloadUrl,
  image: "https://www.termio.sh/og.webp",
  description:
    "Termio is the Terminal-first Agentic Development Environment — a native Mac app for your AI coding agents: Claude Code, Codex, OpenCode, Pi Agent and more. Run them side by side, each in a real terminal, and nothing ever leaves your machine.",
};

export default function Home() {
  return (
    <div
      className={`landing-surface ${landingFont.variable} flex min-h-svh flex-col`}
    >
      <script
        type="application/ld+json"
        dangerouslySetInnerHTML={{ __html: JSON.stringify(appJsonLd) }}
      />
      <div className="flex w-full flex-1 flex-col px-6 pt-6 pb-8 sm:px-10 sm:pt-7 sm:pb-10 lg:px-16 lg:pt-8 lg:pb-8">
        <main className="flex flex-1 flex-col gap-3">
          <Hero />
          <Agents />
          <Features />
          <Faq />
          <CtaBand />
        </main>
        <SiteFooter variant="landing" />
      </div>
    </div>
  );
}
