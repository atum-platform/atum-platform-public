import type { Metadata } from "next";

export const metadata: Metadata = {
  title: "Atum desktop sign-in",
  robots: {
    index: false,
    follow: false,
  },
};

export default function DesktopAuthLayout({ children }: Readonly<{ children: React.ReactNode }>) {
  return children;
}
