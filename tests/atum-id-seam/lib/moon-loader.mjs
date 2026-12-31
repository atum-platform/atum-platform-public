import { existsSync, readFileSync, statSync } from "node:fs";
import { registerHooks } from "node:module";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import ts from "typescript";

let hooksInstalled = false;
let activeMoonRoot = null;

function resolveTsCandidate(basePath) {
  const candidates = [
    basePath,
    `${basePath}.ts`,
    `${basePath}.tsx`,
    `${basePath}.mts`,
    `${basePath}.js`,
    `${basePath}.mjs`,
    join(basePath, "index.ts"),
    join(basePath, "index.tsx"),
    join(basePath, "index.js"),
    join(basePath, "index.mjs"),
  ];
  for (const candidate of candidates) {
    if (existsSync(candidate) && statSync(candidate).isFile()) {
      return candidate;
    }
  }
  return null;
}

export function installMoonModuleHooks(moonRepo) {
  const normalizedMoon = resolve(moonRepo);
  if (hooksInstalled) {
    if (activeMoonRoot !== normalizedMoon) {
      throw new Error("Moon module hooks already installed for a different path");
    }
    return;
  }
  activeMoonRoot = normalizedMoon;
  hooksInstalled = true;

  const isInsideMoon = (fileUrl) =>
    typeof fileUrl === "string" &&
    fileUrl.startsWith("file://") &&
    resolve(fileURLToPath(fileUrl)).startsWith(normalizedMoon + "/");

  registerHooks({
    resolve(specifier, context, nextResolve) {
      if (isInsideMoon(context.parentURL)) {
        // Resolve Moon's Next.js path alias `@/*` -> `<moonRepo>/*`
        if (specifier.startsWith("@/")) {
          const target = resolveTsCandidate(join(normalizedMoon, specifier.slice(2)));
          if (target) {
            return {
              url: pathToFileURL(target).href,
              shortCircuit: true,
            };
          }
        }

        // Resolve extensionless relative imports inside Moon (e.g. `./config`, `../claims`)
        if (specifier.startsWith("./") || specifier.startsWith("../")) {
          const parentDir = dirname(fileURLToPath(context.parentURL));
          const target = resolveTsCandidate(resolve(parentDir, specifier));
          if (target) {
            return {
              url: pathToFileURL(target).href,
              shortCircuit: true,
            };
          }
        }

        // Resolve `next/server` and `next/headers` from Moon's node_modules
        if (specifier === "next/server" || specifier === "next/headers") {
          const nextTarget = join(normalizedMoon, "node_modules", `${specifier}.js`);
          if (existsSync(nextTarget)) {
            return {
              url: pathToFileURL(nextTarget).href,
              shortCircuit: true,
            };
          }
        }
      }

      return nextResolve(specifier, context);
    },

    load(url, context, nextLoad) {
      if (isInsideMoon(url) && (url.endsWith(".ts") || url.endsWith(".tsx") || url.endsWith(".mts"))) {
        const filePath = fileURLToPath(url);
        const sourceText = readFileSync(filePath, "utf8");
        const { outputText } = ts.transpileModule(sourceText, {
          fileName: filePath,
          compilerOptions: {
            module: ts.ModuleKind.ESNext,
            target: ts.ScriptTarget.ES2022,
            jsx: ts.JsxEmit.ReactJSX,
            esModuleInterop: true,
            verbatimModuleSyntax: false,
          },
        });
        return {
          format: "module",
          source: outputText,
          shortCircuit: true,
        };
      }
      return nextLoad(url, context);
    },
  });
}

export async function loadMoonModules(moonRepo) {
  installMoonModuleHooks(moonRepo);
  const mod = (relPath) => import(pathToFileURL(join(moonRepo, relPath)).href);

  const [
    nextServer,
    idConfig,
    idClient,
    idStore,
    idResolve,
    idLink,
    idRecovery,
    idSession,
    idHttp,
    claims,
    lifecycle,
    launch,
    launchV2,
  ] = await Promise.all([
    import(pathToFileURL(join(moonRepo, "node_modules/next/server.js")).href),
    mod("lib/atum/id/config.ts"),
    mod("lib/atum/id/client.ts"),
    mod("lib/atum/id/store.ts"),
    mod("lib/atum/id/resolve.ts"),
    mod("lib/atum/id/link.ts"),
    mod("lib/atum/id/recovery.ts"),
    mod("lib/atum/id/session.ts"),
    mod("lib/atum/id/http.ts"),
    mod("lib/atum/claims.ts"),
    mod("lib/atum/lifecycle.ts"),
    mod("lib/atum/launch.ts"),
    mod("lib/atum/launch-v2.ts"),
  ]);

  return {
    NextRequest: nextServer.NextRequest,
    NextResponse: nextServer.NextResponse,
    idConfig,
    idClient,
    idStore,
    idResolve,
    idLink,
    idRecovery,
    idSession,
    idHttp,
    claims,
    lifecycle,
    launch,
    launchV2,
  };
}
