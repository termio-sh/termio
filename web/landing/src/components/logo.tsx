import Image from "next/image";
import { cn } from "@/lib/utils";

// The Termio wordmark: the real macOS app icon set next to the name.
// Decorative — the surrounding link/anchor carries the accessible label.
export function Logo({
  className,
  size = "base",
  tone = "default",
}: {
  className?: string;
  size?: "sm" | "base" | "lg";
  tone?: "default" | "light";
}) {
  const iconClass =
    size === "lg" ? "h-9 w-9" : size === "sm" ? "h-5 w-5" : "h-7 w-7";
  const textClass =
    size === "lg" ? "text-xl" : size === "sm" ? "text-sm" : "text-lg";
  return (
    <span
      className={cn(
        "inline-flex items-center",
        size === "sm" ? "gap-2" : "gap-2.5",
        className,
      )}
    >
      <Image
        src="/logo.png"
        alt=""
        aria-hidden="true"
        width={40}
        height={40}
        className={iconClass}
        priority
      />
      <span
        className={cn(
          "font-semibold tracking-tight transition-colors",
          tone === "light"
            ? "text-white group-hover:text-white/80"
            : "text-foreground group-hover:text-foreground/80",
          textClass,
        )}
      >
        Termio
      </span>
    </span>
  );
}
