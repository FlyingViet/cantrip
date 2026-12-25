// Bundles the standalone Linux member (`cantrip-member`) into one CommonJS file that runs
// on Node 22+ on Linux amd64 and arm64 (no native modules: libsodium is WebAssembly).
//   node scripts/build-member.mjs [OUTDIR]      default dist-member
// The member reports its build, named as the Mac app's is (v1.2.3 or v1.2.3-4-gabc1234). It comes from
// git, or from CANTRIP_MEMBER_BUILD where the sources are an archive without git.
import { execFileSync } from "node:child_process";
import { build } from "esbuild";
import { mkdirSync } from "node:fs";

function gitBuild() {
  try {
    return execFileSync("git", ["describe", "--always", "--dirty", "--match", "v[0-9]*"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
  } catch {
    return "";
  }
}

const identity = process.env.CANTRIP_MEMBER_BUILD?.trim() || gitBuild();
if (!identity) {
  console.error("These sources have no git history to name the build by. Set CANTRIP_MEMBER_BUILD to their release, such as v1.2.3.");
  process.exit(1);
}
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
  define: { "process.env.CANTRIP_MEMBER_BUILD": JSON.stringify(identity) },
  banner: { js: "#!/usr/bin/env node" },
  legalComments: "inline",
});
console.log(`built ${outdir}/cantrip-member.cjs (${identity})`);
