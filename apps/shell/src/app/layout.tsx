import type { Metadata } from "next";
import "./globals.css";

export const metadata: Metadata = {
  title: "Atum",
  description: "Điều khiển mọi tác vụ trên máy tính, sử dụng app yêu thích, nhắn tin cho bạn bè - tất cả cùng một nơi.",
  // The app icon everywhere: the Nền tối rounded square, never the raw mark
  // on a light background. atum-appicon-1024.svg is exactly that tile.
  icons: {
    icon: "/brand/atum-appicon-1024.svg",
    shortcut: "/brand/atum-appicon-1024.svg",
    apple: "/brand/atum-appicon-1024.svg",
  },
};

export default function RootLayout({ children }: Readonly<{ children: React.ReactNode }>) {
  return (
    <html lang="vi">
      <body>{children}</body>
    </html>
  );
}
