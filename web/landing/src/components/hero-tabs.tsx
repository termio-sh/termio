"use client";

import Image from "next/image";
import { useState } from "react";
import { cn } from "@/lib/utils";
import { HeroGradient } from "@/components/hero-gradient";

export type HeroSlide = {
  src: string;
  alt: string;
  width: number;
  height: number;
  /** Tab title in the hero's tabbed window. */
  label: string;
  /** The iPhone screen shown in front of this tab's Mac window. */
  phone: { src: string; width: number; height: number; alt: string };
};

// One aurora picture panel with a tab per screenshot. The viewer picks what to
// look at, so nothing autoplays and nothing moves on its own.
export function HeroTabs({
  slides,
  header,
  className,
}: {
  slides: readonly HeroSlide[];
  header?: React.ReactNode;
  className?: string;
}) {
  const [active, setActive] = useState(0);
  const [visited, setVisited] = useState<ReadonlySet<number>>(
    () => new Set([0]),
  );

  if (slides.length === 0) return null;
  const { width, height } = slides[0];

  const select = (index: number) => {
    setActive(index);
    setVisited((prev) => (prev.has(index) ? prev : new Set(prev).add(index)));
  };

  return (
    <div
      className={cn(
        "dark landing-stage @container relative isolate flex h-full flex-col justify-between gap-6 overflow-hidden rounded-[22px] bg-[#070710] p-6 sm:gap-8 sm:p-8 lg:p-10",
        className,
      )}
    >
      <HeroGradient className="absolute inset-0 -z-10" />
      <div aria-hidden="true" className="landing-grain -z-10" />

      {header ? (
        <div className="relative z-10 flex items-center">{header}</div>
      ) : null}

      {/* The Mac window, with the iPhone standing in front of its lower right
          corner: the same tabs on both screens. */}
      <div className="relative z-10 my-auto w-full pb-[6%] pr-[11%]">
        <div
          role="tabpanel"
          className="relative w-full overflow-hidden rounded-[12px] shadow-[0_30px_80px_-30px_rgba(0,0,0,0.75)] ring-1 ring-white/10"
          style={{ aspectRatio: `${width} / ${height}` }}
        >
          {slides.map((slide, i) =>
            visited.has(i) ? (
              <Image
                key={slide.src}
                src={slide.src}
                width={slide.width}
                height={slide.height}
                alt={slide.alt}
                priority={i === 0}
                sizes="(max-width: 64rem) calc(100vw - 6rem), 54vw"
                draggable={false}
                aria-hidden={i !== active}
                className={cn(
                  "absolute inset-0 h-full w-full object-cover transition-opacity duration-200",
                  i === active
                    ? "opacity-100"
                    : "pointer-events-none opacity-0",
                )}
              />
            ) : null,
          )}
        </div>
        <HeroPhone slides={slides} active={active} visited={visited} />
      </div>

      <div
        role="tablist"
        aria-label="Termio screenshots"
        className="relative z-10 flex w-fit max-w-full items-center gap-1.5 overflow-x-auto"
      >
        {slides.map((slide, i) => (
          <button
            key={slide.src}
            type="button"
            role="tab"
            aria-selected={i === active}
            onClick={() => select(i)}
            onMouseEnter={() =>
              setVisited((prev) => (prev.has(i) ? prev : new Set(prev).add(i)))
            }
            className={cn(
              "shrink-0 rounded-full px-3.5 py-1.5 text-sm transition-colors duration-150 focus-visible:outline-2 focus-visible:outline-offset-1 focus-visible:outline-white",
              i === active
                ? "bg-[#f5f5f5] text-[#141414]"
                : "bg-white/10 text-white/80 hover:bg-white/15 hover:text-white",
            )}
          >
            {slide.label}
          </button>
        ))}
      </div>
    </div>
  );
}

// The iPhone app beside the Mac window, showing the active tab's phone screen.
// Like the Mac images, a phone image loads once its tab is first hovered or
// picked, and tabs that share an image share one element.
function HeroPhone({
  slides,
  active,
  visited,
}: {
  slides: readonly HeroSlide[];
  active: number;
  visited: ReadonlySet<number>;
}) {
  const activeSrc = slides[active]?.phone.src;
  const phones = [
    ...new Map(
      slides
        .filter((_, i) => visited.has(i))
        .map((slide) => [slide.phone.src, slide.phone]),
    ).values(),
  ];
  const { width, height } = slides[0].phone;
  return (
    <div className="iphone-metal absolute bottom-0 right-0 w-[25%]">
      <div className="iphone-bezel">
        <div
          className="iphone-screen relative w-full overflow-hidden"
          style={{ aspectRatio: `${width} / ${height}` }}
        >
          {phones.map((phone) => (
            <Image
              key={phone.src}
              src={phone.src}
              width={phone.width}
              height={phone.height}
              alt={phone.alt}
              sizes="14vw"
              priority={phone.src === slides[0].phone.src}
              draggable={false}
              aria-hidden={phone.src !== activeSrc}
              className={cn(
                "absolute inset-0 h-full w-full object-cover object-top transition-opacity duration-200",
                phone.src === activeSrc
                  ? "opacity-100"
                  : "pointer-events-none opacity-0",
              )}
            />
          ))}
        </div>
      </div>
    </div>
  );
}
