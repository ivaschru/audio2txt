// Проверяем настоящий декодер из APK, без аккаунта, сети и скачивания моделей.
// Локальный ffmpeg только генерирует исходное видео, декодирует его WebAssembly.
const assert = require("node:assert/strict");
const { execFileSync } = require("node:child_process");
const fs = require("node:fs");
const http = require("node:http");
const path = require("node:path");
const { chromium } = require("playwright-core");

const prefix = "/audio/local-assets/";
const engine = path.join(__dirname,"../app/src/main/assets/engine");
const decoder = path.join(__dirname,"../app/build/generated/portable/engine");
function video(tones) {
    // Семь секунд обеспечивают больше одного блока PCM при передаче через мост.
    const inputs = tones.flatMap(hz=>["-f","lavfi","-i","sine=frequency="+hz+":duration=7"]);
    const tracks = tones.flatMap((_,i)=>["-map",(i+1)+":a"]);
    return execFileSync("ffmpeg",["-loglevel","error","-f","lavfi","-i","color=size=64x64:duration=7",
        ...inputs,"-map","0:v",...tracks,"-c:v","mpeg4","-c:a","aac",
        "-movflags","frag_keyframe+empty_moov","-f","mp4","pipe:1"]);
}

async function main() {
    let source = video([440,1320]);
    const server = http.createServer((request,response)=>{
        const types={"index.html":"text/html","host.js":"text/javascript","prepare.js":"text/javascript",
            "decoder/portable-normalize.mjs":"text/javascript","decoder/ffmpeg-core.js":"text/javascript",
            "decoder/ffmpeg-core.wasm":"application/wasm"};
        const key = request.url.slice(prefix.length);
        if (key === "recording") return response.end(source);
        if (!Object.hasOwn(types,key)) return response.writeHead(404).end();
        response.writeHead(200,{"Content-Type":types[key]});
        fs.createReadStream(path.join(key.startsWith("decoder/")?decoder:engine,key)).pipe(response);
    });
    let browser;
    await new Promise(resolve=>server.listen(0,"127.0.0.1",resolve));
    try {
        browser = await chromium.launch({executablePath:process.env.CHROME || undefined,headless:true});
        const page = await browser.newPage();
        await page.addInitScript(()=>{
            window.messages = [];
            window.AndroidEngine = {postMessage:raw=>messages.push(JSON.parse(raw))};
        });
        await page.goto("http://127.0.0.1:"+server.address().port+prefix+"index.html");
        const run = () => page.evaluate(async ()=>{
            messages.length=0;
            await window.extractAudio();
            return messages;
        });
        const messages = await run();
        assert.equal(messages.at(-1).type,"result",messages.at(-1).message);
        const pcm = Buffer.concat(messages.filter(m=>m.type==="pcm").map(m=>Buffer.from(m.chunk,"base64")));
        assert(Math.abs(pcm.length/32000 - 7) < 0.1);
        // Считаем переходы через ноль за секунду, пропуская начало AAC.
        let positive = 0;
        for (let i=32000;i<64000;i+=2)
            if (pcm.readInt16LE(i-2)<=0 && pcm.readInt16LE(i)>0) positive++;
        assert(Math.abs(positive-440)<3,"Не выбрана первая дорожка: "+positive);
        source = video([]);
        const silent = await run();
        assert.equal(silent.at(-1).type,"error");
        assert(!silent.some(m=>m.type==="pcm"));
        console.log("Проверены первая аудиодорожка ("+positive+" Гц) и видео без звука");
    } finally {
        await browser?.close();
        server.close();
    }
}
main().catch(e=>{ console.error(e); process.exitCode=1; });
