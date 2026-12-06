// Trusted JavaScript worker; launched ONLY inside a disposable Linux container.
const fs = require("node:fs");
const cp = require("node:child_process");
try {
  const {task, solution} = JSON.parse(fs.readFileSync(0, "utf8"));
  if (task.suite !== "multipl-e" || task.language !== "javascript" || !task.tests.trim()) {
    throw new Error("Unsupported task");
  }
  // MultiPL-E stores the original completion prefix and suffix tests separately.
  const file = "/tmp/candidate.cjs";
  fs.writeFileSync(file, task.prompt + solution + "\n" + task.tests, "utf8");
  const r = cp.spawnSync(process.execPath, [file], {
    cwd: "/tmp", stdio: "ignore", timeout: 45000, killSignal: "SIGKILL",
  });
  const status = r.error ? (r.error.code === "ETIMEDOUT" ? "EVAL_TIMEOUT" : "HARNESS_ERROR") :
    (r.status === 0 ? "PASS" : "FAIL");
  process.stdout.write(JSON.stringify({status}) + "\n");
} catch (_) {
  process.stdout.write(JSON.stringify({status: "HARNESS_ERROR"}) + "\n");
}
