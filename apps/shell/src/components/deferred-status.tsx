"use client";

import { useEffect, useState } from "react";

export function DeferredStatus({ message, revision = 0 }: { message: string; revision?: number }) {
  const [announced, setAnnounced] = useState("");

  useEffect(() => {
    setAnnounced("");
    if (!message) return;
    const timer = window.setTimeout(() => setAnnounced(message), 0);
    return () => window.clearTimeout(timer);
  }, [message, revision]);

  return <span className="sr-only" role="status" aria-live="polite">{announced}</span>;
}
