// Bundles the standalone Linux member (`cantrip-member`) into one CommonJS file that runs
// on Node 22+ on Linux amd64 and arm64 (no native modules: libsodium is WebAssembly).
//   node scripts/build-member.mjs [OUTDIR]      default dist-member
import { build } from "esbuild";
import { mkdirSync } from "node:fs";

const outdir = process.argv[2] ?? "dist-member";
mkdirSync(outdir, { recursive: true });
await build({
  entryPoints: { "cantrip-member": "src/main/host/cluster/memberMain.ts" },
  outdir,
  outExtension: { ".js": ".cjs" },
  bundle: true,
  platform: "node",
  format: "cjs",
  target: "node22",
  banner: { js: "#!/usr/bin/env node" },
  legalComments: "inline",
});
console.log(`built ${outdir}/cantrip-member.cjs`);
