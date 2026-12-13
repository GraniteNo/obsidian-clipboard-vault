import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
import { execFileSync } from "node:child_process";
import { EventEmitter } from "node:events";
import { PassThrough } from "node:stream";
import { fileURLToPath } from "node:url";
import { transformSync } from "esbuild";

const require = createRequire(import.meta.url);
const source = readFileSync(new URL("../windows-clipboard.ts", import.meta.url), "utf8");
const code = transformSync(source, { loader: "ts", format: "cjs", target: "es2022" }).code;
const module = { exports: {} };
new Function("module", "exports", "require", "Buffer", code)(module, module.exports, require, Buffer);
const { parseWindowsLine, writeWindowsClipboard } = module.exports;

assert.deepEqual(parseWindowsLine('{"kind":"ready"}'), { kind: "ready" });
assert.deepEqual(parseWindowsLine('{"kind":"files","paths":["C:\\\\报告.docx","D:\\\\图.png"]}'), {
  kind: "files", paths: ["C:\\报告.docx", "D:\\图.png"]
});
assert.deepEqual([...parseWindowsLine('{"kind":"image","png":"iVBORw=="}').bytes], [137, 80, 78, 71]);
assert.throws(() => parseWindowsLine('{"kind":"unknown"}'));

// 序列号透传：有则带上，无则不留多余字段（保持旧助手兼容）。
assert.deepEqual(parseWindowsLine('{"kind":"text","text":"a","seq":42}'), { kind: "text", text: "a", seq: 42 });
assert.deepEqual(parseWindowsLine('{"kind":"text","text":"a"}'), { kind: "text", text: "a" });
assert.deepEqual(parseWindowsLine('{"kind":"image","png":"iVBORw==","seq":7}').seq, 7);
assert.equal("seq" in parseWindowsLine('{"kind":"files","paths":["C:\\\\a.txt"]}'), false);

// 助手脚本的硬性约束：按序列号门控、读取前有沉淀等待、失败不再自杀式退出。
const helper = readFileSync(new URL("../clipboard-helper.ps1", import.meta.url), "utf8");
assert.ok(helper.includes("GetClipboardSequenceNumber"), "helper must gate on clipboard sequence number");
assert.ok(/\$settleMs\s*=\s*400/.test(helper), "helper must settle 400ms before reading");
assert.ok(helper.includes("Read-WithRetry"), "helper must retry within a single sequence");
assert.equal(/exit\s+2/.test(helper), false, "helper must not exit on transient read failures");
assert.equal(/Clipboard\]::ContainsImage\(\)/.test(helper), false, "helper must not probe formats separately");

// Windows PowerShell 5.1 会把无 BOM 的 .ps1 当 ANSI(GBK) 读，中文注释会破坏语法导致脚本起不来。
const helperBytes = readFileSync(new URL("../clipboard-helper.ps1", import.meta.url));
assert.deepEqual([...helperBytes.subarray(0, 3)], [0xef, 0xbb, 0xbf], "clipboard-helper.ps1 must be UTF-8 with BOM");
if (process.platform === "win32") {
  // Run the monitor with an unchanged baseline, one new copy, and one repeated poll.
  // The aliases substitute its native bindings and clipboard reader in the child shell.
  const monitorOutput = execFileSync("powershell.exe", ["-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-Command", `
    $ErrorActionPreference = 'Stop'
    class ClipboardSequence {
      static [int[]] $samples = @(41, 41, 42, 42)
      static [int] $index = 0
      static [int] GetClipboardSequenceNumber() {
        if ([ClipboardSequence]::index -eq [ClipboardSequence]::samples.Length) { [Environment]::Exit(0) }
        return [ClipboardSequence]::samples[([ClipboardSequence]::index++)]
      }
      static [IntPtr] GetClipboardOwner() { return [IntPtr]::Zero }
    }
    function Skip-NativeBinding {}
    function Read-TestSnapshot([switch] $IgnoreArchiveCopy, [int] $Seq) {
      [Console]::WriteLine((@{ read = $Seq } | ConvertTo-Json -Compress))
      return @{ kind = 'text'; text = 'new copy'; seq = $Seq }
    }
    Set-Alias Add-Type Skip-NativeBinding
    Set-Alias Read-ClipboardSnapshot Read-TestSnapshot
    & ./clipboard-helper.ps1 -IntervalMs 1
  `], { cwd: fileURLToPath(new URL("..", import.meta.url)), encoding: "utf8", timeout: 10000, windowsHide: true });
  assert.deepEqual(monitorOutput.trim().split(/\r?\n/).map(line => JSON.parse(line)), [
    { kind: "ready" }, { read: 42 }, { kind: "text", text: "new copy", seq: 42 }
  ]);

  const writes = [];
  globalThis.window = { require: id => id === "node:child_process" ? {
    spawn(exe, args, options) {
      assert.equal(exe, "powershell.exe");
      assert.deepEqual(args.slice(-3), ["-File", "E:\\vault\\clipboard-helper.ps1", "-Write"]);
      assert.equal(options.windowsHide, true);
      const child = Object.assign(new EventEmitter(), { stdin: new PassThrough(), stderr: new PassThrough() });
      const chunks = [];
      child.stdin.on("data", chunk => chunks.push(chunk));
      child.stdin.on("end", () => {
        writes.push(JSON.parse(Buffer.concat(chunks).toString("utf8")));
        child.emit("close", 0);
      });
      return child;
    }
  } : undefined };
  try {
    const text = "多行文本\nC:\\图片\\地图.png\n'\"$()";
    await writeWindowsClipboard("E:\\vault\\clipboard-helper.ps1", { text });
    await writeWindowsClipboard("E:\\vault\\clipboard-helper.ps1", { png: Uint8Array.of(137, 80, 78, 71) });
    assert.deepEqual(writes, [{ text }, { png: "iVBORw==" }]);
  } finally { delete globalThis.window; }
}
console.log("Windows clipboard message checks passed");
