/** Build the proof-only bridge with the same server-only shim used by platform
 * authority proofs.  This is not a production bundle path. */
import { createRequire } from "node:module";
import path from "node:path";
import { fileURLToPath } from "node:url";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");

export async function bundleNativeAppBotsBridge(outfile) {
  const require = createRequire(import.meta.url);
  const fromVitest = createRequire(require.resolve("vitest", { paths: [path.join(root, "apps/shell")] }));
  const fromVite = createRequire(fromVitest.resolve("vite"));
  const { build } = fromVite("esbuild");
  await build({
    entryPoints: [path.join(root, "scripts/app-bots-native-bridge.ts")],
    outfile,
    platform: "node",
    target: "node24",
    format: "esm",
    bundle: true,
    packages: "external",
    tsconfig: path.join(root, "apps/shell/tsconfig.json"),
    plugins: [{
      name: "proof-server-only",
      setup(builder) {
        builder.onResolve({ filter: /^server-only$/ }, () => ({ path: "server-only", namespace: "proof" }));
        builder.onLoad({ filter: /.*/, namespace: "proof" }, () => ({ contents: "export {};" }));
      },
    }],
  });
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const outfile = process.argv[2];
  if (!outfile || !path.isAbsolute(outfile)) throw new Error("native_app_bots_bridge_absolute_outfile_required");
  await bundleNativeAppBotsBridge(outfile);
  process.stdout.write("NATIVE_APP_BOTS_BRIDGE_BUNDLED\n");
}
