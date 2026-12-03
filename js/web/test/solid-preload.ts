// Run the tests on Solid's client runtime, the one the app ships.
// Under bun the `node` export condition wins, which is Solid's SSR build:
// no effects, memos that never re-run. `bun run test` passes
// `--conditions=browser --conditions=development` (dev: the runtime's
// diagnostics throw or warn here as they would in the app); this file
// refuses to run without them, and compiles `.tsx` with Solid's own JSX
// compiler the way the Vite plugin does (bun's JSX transform would call
// a `jsx()` runtime Solid does not have).

import { plugin } from "bun";
import { transform } from "@solidjs/compiler";

if (!import.meta.resolve("solid-js").endsWith("/solid.dev.js")) {
  throw new Error(
    "web tests need Solid's client dev build: run `bun run test` " +
      "(bun test --conditions=browser --conditions=development)",
  );
}

plugin({
  name: "solid-jsx",
  setup(build) {
    build.onLoad({ filter: /\/js\/web\/src\/.*\.tsx$/ }, async (args) => {
      const source = await Bun.file(args.path).text();
      const { code } = transform(source, {
        filename: args.path,
        generate: "dom",
        dev: true,
      });
      return { contents: code, loader: "ts" };
    });
  },
});
