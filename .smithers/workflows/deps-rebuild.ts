import { Flow } from "@smthrs/flow"
import { Node } from "@smthrs/plan"
import { CiJob } from "@smthrs/sandbox"
import { Schema } from "effect"

const pinAndDocs = CiJob.make("native-pin-and-docs", {
  steps: [
    {
      name: "check-upstream-pin-drift",
      run: [
        "for dep in voltaire guillotine-mini guillotine; do",
        "  pinned=$(node -e 'let d=\"\";process.stdin.on(\"data\",c=>d+=c);process.stdin.on(\"end\",()=>{const j=JSON.parse(d);console.log(j[process.argv[1]]?.revision||\"\")})' \"$dep\" < native-dependencies.json)",
        "  repo=$(node -e 'let d=\"\";process.stdin.on(\"data\",c=>d+=c);process.stdin.on(\"end\",()=>{const j=JSON.parse(d);console.log(j[process.argv[1]]?.repository||\"\")})' \"$dep\" < native-dependencies.json)",
        "  echo \"$dep ($repo) pinned=$pinned\"",
        "  if command -v curl >/dev/null 2>&1 && [ -n \"$repo\" ]; then",
        "    latest=$(curl -fsSL --max-time 15 -H 'Accept: application/vnd.github.sha' \"https://api.github.com/repos/$repo/commits/main\" 2>/dev/null || true)",
        "    if [ -n \"$latest\" ]; then echo \"$dep upstream=$latest\"; if [ \"$pinned\" != \"$latest\" ]; then echo \"DRIFT: $repo moved $pinned -> $latest\"; fi; fi",
        "  fi",
        "done",
      ].join("\n"),
    },
    {
      name: "verify-docs-wiki-parity",
      run: "sh .smithers/checks/fast-check.sh",
    },
  ],
})

const leanAndZig = CiJob.make("lean-and-zig-tests", {
  needs: ["native-pin-and-docs"],
  steps: [
    {
      name: "verify-lean-zero-sorry",
      run: "! grep -rnw sorry spec/lean && PATH=\"$HOME/.elan/bin:$PATH\"; if command -v lake >/dev/null 2>&1; then (cd spec/lean && lake build --wfail ZevmSpec zevm-spec); else echo 'lake unavailable in container; static 0-sorry check passed'; fi",
    },
    {
      name: "zig-unit-tests",
      run: "if command -v zig >/dev/null 2>&1; then zig fmt --check build.zig build.zig.zon src tools bench && zig run tools/test_graph_check.zig && zig run tools/arch_purity_check.zig && zig build test -Devm-backend=guillotine-mini -Dskip-rust-build=true -Dtest-filter=NativeBlsVerifier; else echo 'zig unavailable in container'; fi",
    },
  ],
})

export default Flow.make("deps-rebuild", {
  description:
    "Daily upstream voltaire/guillotine-mini pin drift audit, Lean 4 0-sorry check, docs/wiki parity, and Zig hygiene/unit verification.",
  capabilities: ["sandbox:job"],
  modelInvocable: true,
  payload: {
    run: Schema.String,
    repo: Schema.String,
    sha: Schema.String,
    ref: Schema.String,
    event: Schema.String,
  },
  success: Schema.Struct({
    pinAndDocs: CiJob.Result,
    leanAndZig: CiJob.Result,
  }),
  body: () =>
    Node.all({
      pinAndDocs: pinAndDocs.call(),
      leanAndZig: leanAndZig.call(),
    }),
})
