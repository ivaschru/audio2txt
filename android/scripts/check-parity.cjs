/* Run the very same packaged entry point, with only the Kotlin URI resolver
 * and result channel replaced. All inputs are local test fixtures. This is a
 * deterministic cross-engine test, not a measurement of an Android phone. */
const http = require("node:http");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const crypto = require("node:crypto");
const { chromium } = require("playwright-core");
const root = path.join(__dirname, "..");
const assets = path.join(root, "app/src/main/assets/engine");
const built = path.join(root, "app/build/generated/portable/engine");
const [fixtures, models, ...chosen] = process.argv.slice(2);
const data = JSON.parse(fs.readFileSync(path.join(fixtures,"speaker-v5-27-measurements.json")));
const base = "/audio/local-assets/";
const digest = file => crypto.createHash("sha256").update(fs.readFileSync(file)).digest("hex");
let recording;

function handler(req, res) {
  const relative = new URL(req.url,"http://localhost").pathname;
  if (!relative.startsWith(base)) return res.writeHead(404).end();
  const key = relative.slice(base.length);
  let file = path.join(assets, key);
  if (key === "recording") file = recording;
  else if (key.startsWith("model/")) file = path.join(models, key.slice(6));
  else if (!fs.existsSync(file)) file = path.join(built,key);
  if (!file || !fs.existsSync(file)) {
    console.error("Missing",key);
    return res.writeHead(404).end();
  }
  if (key === "model-cache-v2.js") {
    const prefix = "Object.defineProperty(globalThis,'caches',{value:undefined});\n";
    const body = Buffer.concat([Buffer.from(prefix),fs.readFileSync(file)]);
    return res.writeHead(200,{"Content-Type":"text/javascript","Content-Length":body.length}).end(body);
  }
  const bytes = fs.statSync(file).size;
  const range = /^bytes=(\d+)-(\d*)$/.exec(req.headers.range || "");
  const start = range ? Number(range[1]) : 0;
  const end = range && range[2] ? Number(range[2]) : bytes - 1;
  const mime = {html:"text/html",js:"text/javascript",mjs:"text/javascript",wasm:"application/wasm"};
  const headers = {"Content-Type":mime[key.split(".").pop()] || "application/octet-stream",
    "Content-Length":end-start+1,"Accept-Ranges":"bytes","Cache-Control":"no-store"};
  if (range) headers["Content-Range"] = "bytes " + start + "-" + end + "/" + bytes;
  res.writeHead(range ? 206 : 200,headers);
  const stream = fs.createReadStream(file,{start,end});
  res.on("close",()=>stream.destroy());
  stream.pipe(res);
}

async function main() {
  const server = http.createServer(handler);
  await new Promise(resolve => server.listen(0,"127.0.0.1",resolve));
  let browser;
  try {
    browser = await chromium.launch({executablePath:process.env.CHROME || undefined,headless:true,
      args:["--disable-background-networking","--disable-sync"]});
    const origin = "http://127.0.0.1:" + server.address().port;
    const names = chosen.length ? chosen : ["short","numbers","59","duet","long"];
    const cases = names.map(name => {
      const fixture = data.results.find(x => x.case === name);
      assert(fixture?.wav, "No standalone baseline WAV for " + name);
      return fixture;
    });
    assert.equal(digest(path.join(built,"worker-pcm-v3.js")),data.worker_sha256);
    assert.equal(digest(path.join(built,"diarizer/worker-pcm-v3.js")),data.diarizer_sha256);
    for (const test of cases) {
      recording = path.join(fixtures,test.wav);
      const snapshot = path.join(fixtures,test.snapshot);
      assert.equal(digest(recording),test.wav_sha256,test.wav);
      assert.equal(digest(snapshot),test.snapshot_sha256,test.snapshot);
      const expected = JSON.parse(fs.readFileSync(snapshot));
      const page = await browser.newPage();
      page.on("pageerror", e => console.error("Page error",e));
      page.on("console", m => {if (m.type()==="error") console.error(m.text().slice(0,320));});
      await page.route("**/*",route => new URL(route.request().url()).origin === origin
        ? route.continue() : route.abort());
      await page.addInitScript(() => {
        window.messages=[];
        window.AndroidEngine={postMessage:s=>messages.push(JSON.parse(s))};
      });
      await page.goto(origin+base+"index.html");
      const run = async (speakers,dictation=false) => page.evaluate(async opts=>{
        await window.runAudio2TXT(...opts);
        return messages.at(-1);
      },[speakers,dictation]);
      const start = Date.now();
      const result = await run(true);
      assert.equal(result.type,"result",result.message);
      const actual = result.document;
      const comparison = {speakers:actual.speakers,cues:actual.cues};
      assert.deepStrictEqual(comparison,{speakers:expected.speakers,cues:expected.cues});
      assert.equal(actual.duration_ms,Math.round(test.duration*1000),test.wav);
      console.log(JSON.stringify({wav:test.wav,cues:actual.cues.length,ms:actual.duration_ms,
        seconds:(Date.now()-start)/1000,matched:true}));
      if (test.case === "short") {
        const plain = await run(false);
        assert.equal(plain.type,"result",plain.message);
        assert(plain.document.cues.every(c=>!c.speaker));
        const dictated = await run(false,true);
        assert.equal(dictated.type,"result",dictated.message);
        assert.deepStrictEqual(dictated.document,plain.document);
        const quiet = Buffer.alloc(32044);
        quiet.write("RIFF"); quiet.writeUInt32LE(32036,4); quiet.write("WAVEfmt ",8);
        quiet.writeUInt32LE(16,16); quiet.writeUInt16LE(1,20); quiet.writeUInt16LE(1,22);
        quiet.writeUInt32LE(16000,24); quiet.writeUInt32LE(32000,28); quiet.writeUInt16LE(2,32);
        quiet.writeUInt16LE(16,34); quiet.write("data",36); quiet.writeUInt32LE(32000,40);
        recording = path.join(root,".local/silence.wav");
        fs.writeFileSync(recording,quiet);
        const silent = await run(false,true);
        assert.equal(silent.type,"error");
        assert.match(silent.message,/Речь не обнаружена/);
        console.log("Dictation: speech identical to single-speaker ASR, silence rejected");
      }
      await page.close();
    }
  } finally { if(browser) await browser.close(); server.close(); }
}

main().catch(e=>{ console.error(String(e).slice(0,3000),e.stack?.split("\n").slice(-4)); process.exitCode=1; });
