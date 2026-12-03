import type { NextConfig } from "next";

const nextConfig: NextConfig = {
  // @react-pdf/renderer runs in Node route handlers; keep it out of the bundle.
  serverExternalPackages: ["@react-pdf/renderer"],
  experimental: {
    serverActions: { bodySizeLimit: "10mb" }, // receipt uploads via server actions
  },
};

export default nextConfig;
