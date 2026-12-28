// Drive the actual compiled C# origin and the packaged workers with the
// WebView2 message API shimmed by Chromium. No WebKit or test recognizer is
// used here. On Windows the command in App.xaml.cs uses the real WebView2.
const fs = require("node:fs");
const path = require("node:path");
const {spawn} = require("node:child_process");
const {once} = require("node:events");
const assert = require("node:assert/strict");
const readline = require("node:readline");
const {chromium} = require("playwright-core");
const [program, resources, models, audio, output, mode, reference] = process.argv.slice(2);

async function main() {
  const extract = mode === "extract";
  const args = extract ? [program, "extract", resources, audio, output] : [program, "serve", resources, models, audio];
  const host = spawn("dotnet", args, {stdio: ["pipe", "pipe", "inherit"]});
  let browser;
  try {
    const lines = readline.createInterface({input: host.stdout});
    // Считываем оба поля старта до загрузки страницы, иначе быстрый
    // сервер успеет отправить метки устройств при запуске Chromium.
    let resolveOffsets;
    const ready = new Promise(resolve => { resolveOffsets = resolve; });
    lines.once("line", () => { if (!extract) lines.once("line", line => resolveOffsets(JSON.parse(line))); });
    const [pageUrl] = await Promise.race([
      once(lines, "line"),
      once(host, "exit").then(() => { throw Error("Origin stopped before startup"); })
    ]);
    const offsets = extract ? null : await ready;
    browser = await chromium.launch({executablePath: process.env.CHROME, headless: true,
      // Allow the random 127.0.0.1 port only. Even a worker issuing its own
      // request cannot reach the internet through this temporary browser.
      args: ["--host-resolver-rules=MAP * ~NOTFOUND, EXCLUDE 127.0.0.1", "--disable-background-networking"]});
    const page = await browser.newPage();
    const foreign = [];
    const origin = new URL(pageUrl).origin;
    await page.context().route("**/*", route => {
      const url = new URL(route.request().url());
      if (url.origin === origin) return route.continue();
      foreign.push(url.origin);
      return route.abort();
    });
    let resolve, reject;
    const result = new Promise((ok, fail) => {resolve = ok; reject = fail;});
    host.once("exit", code => reject(new Error("Inference process stopped: " + code)));
    page.on("pageerror", reject);
    page.on("crash", () => reject(new Error("Chromium crashed")));
    page.on("console", event => {
      if (event.type() === "error") console.error(event.text().replaceAll(pageUrl, "<local>/"));
    });
    // The WPF host handles native inference and the optional spelling pass.
    lines.on("line", line => {
      const reply = JSON.parse(line);
      if (reply.type === "saved") return resolve();
      if (reply.transcript) return resolve(reply.transcript);
      if (reply.error) console.error("Native inference:", reply.error);
      page.evaluate(data => window.nativeReply({data}), reply).catch(reject);
    });
    await page.exposeFunction("receive", message => {
      if (["infer", "pcm", "extracted"].includes(message.type)) host.stdin.write(JSON.stringify(message) + "\n");
      if (message.type === "ready") {
        if (extract) page.evaluate(() => { void window.extractCloudAudio(); }).catch(reject);
        else page.evaluate(({speakers, offsets}) => { void window.runAudio2TXT(speakers, {}, 0, offsets); },
          {speakers: mode !== "off", offsets}).catch(reject);
      }
      if (message.type === "error") reject(new Error(message.message));
      if (message.type === "result") {
        // Отправляем собранный документ на тот же проход замен, что и в WPF.
        if (process.env.AUDIO2TXT_TEST_DICTIONARY) {
          host.stdin.write(JSON.stringify({document: message.document, speakers: mode !== "off"}) + "\n");
        } else resolve(message.document);
      }
    });
    await page.addInitScript(() => {
      // У headless Chromium, в отличие от WebView2, может отсутствовать и сам объект chrome.
      window.chrome ??= {};
      window.chrome.webview = {
        postMessage: value => void window.receive(value),
        addEventListener(name, callback) { if (name === "message") window.nativeReply = callback; }
      };
    });
    await page.goto(pageUrl, {timeout: 90000});
    const transcript = await result;
    assert.deepEqual(foreign, []);
    if (extract) return;
    fs.writeFileSync(output, JSON.stringify(transcript));
    const {cues, speakers, duration_ms} = transcript;
    console.log(path.basename(audio), mode, cues.length, "cues,", Object.keys(speakers).length, "speakers,", duration_ms, "ms");
    if (reference) {
      const expected = JSON.parse(fs.readFileSync(reference));
      // Compare only the public contract. Engine-specific metadata and
      // object key order must not turn a correct transcript into a failure.
      function canonical(doc) {
        return {speakers: doc.speakers, duration_ms: doc.duration_ms, cues: doc.cues.map(
          ({start, end, speaker, text}) => [start, end, speaker || "", text])};
      }
      assert.deepEqual(canonical(transcript), canonical(expected));
      console.log("OK Mac parity");
    }
  } finally {
    if (!host.stdin.destroyed) host.stdin.end("\n");
    if (browser) await browser.close();
  }
}
main().catch(error => { console.error(error.message.slice(0, 1000)); process.exitCode = 1; });
