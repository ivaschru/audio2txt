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

// Переиспользуем тот же ролик и настоящий worker распознавания. Вместо
// весов моделей подставляем ответы Kotlin и запрос на повторный проход
// от Nemotron. Это проверяет и перенос MessagePort при разборе наложений.
async function checkDictionaryBridge(page) {
    await page.route("**/diarizer/worker-pcm-v3.js", route=>route.fulfill({
        contentType:"text/javascript",
        body:`self.onmessage = ({data})=>{
            if (data.turnsOnly) return postMessage({type:"result",turns:[]});
            data.asrPort.onmessage = ({data:reply})=>{
                if (reply.error) return postMessage({type:"error",message:reply.error});
                postMessage({type:"result",document:{cues:[...data.words,...reply.words]}});
            };
            const sample = new Float32Array(4000).fill(0.1);
            data.asrPort.postMessage(sample,[sample.buffer]);
        };`
    }));
    const result = await page.evaluate(async ()=>{
        let calls = 0;
        AndroidEngine.recognizeSpeech = ()=>{
            calls++;
            return JSON.stringify({result:{text:"Проверка словаря",tokens:["Проверка"," словаря"],timestamps:[0,.12]}});
        };
        // Обычная запись не должна запрашивать Silero. Для этой проверки
        // тестовый сервер вообще не раздаёт модель и код диктовки.
        await runAudio2TXT(false,false,true);
        const plain = messages.at(-1);
        await runAudio2TXT(true,false,true);
        return {plain,split:messages.at(-1),calls};
    });
    assert.equal(result.plain.type,"result",result.plain.message);
    assert.equal(result.plain.document.cues[0].text,"Проверка словаря");
    assert.equal(result.split.type,"result",result.split.message);
    assert.deepEqual(result.split.document.cues.map(word=>word.text),["Проверка","словаря","Проверка","словаря"]);
    assert.equal(result.calls,3);
}

// A sustained signal forces a 3 second overlap at 21.5 seconds. Keep the
// real planner, PCM reader, dictation worker and bridge. Substitute only
// the model responses so this test needs no microphone or GigaAM weights.
async function checkDictation(page) {
    await page.route("**/silero.js", route=>route.fulfill({
        contentType:"text/javascript",
        body:`import "./dictation.js";
            import "./pcm.js";
            self.onmessage = async ({data:{pcm}})=>{
                const blocks = await Audio2TXTDictation.windows(pcm, pcm.size/2);
                for (const block of blocks) block.speech = true;
                postMessage({type:"result",blocks});
            };`
    }));
    const results = await page.evaluate(async ()=>{
        const outputs = [];
        for (const hints of ["", "Роман Иванов"]) {
            const lengths = [];
            const name = hints ? "роман" : "наш";
            AndroidEngine.recognizeSpeech = raw=>{
                lengths.push(atob(raw).length/4);
                const result = lengths.length === 1
                    ? {text:"Это "+name, tokens:["Это"," "+name], timestamps:[18,20]}
                    : {text:hints?"Роман Иванов.":"Наш навык.", tokens:hints?["Роман"," Иванов."]:["Наш"," навык."], timestamps:[1.5,3.5]};
                return JSON.stringify({result});
            };
            await runAudio2TXT(false,true,true,hints);
            outputs.push({lengths,reply:messages.at(-1)});
        }
        return outputs;
    });
    for (const [i,{lengths,reply}] of results.entries()) {
        assert.equal(reply.type,"result",reply.message);
        assert.deepEqual(lengths,[344000,72000]);
        assert.equal(reply.document.cues.map(c=>c.text).join(" "),i?"Это Роман Иванов.":"Это наш навык.");
    }
}

async function main() {
    let source = video([440,1320]);
    const server = http.createServer((request,response)=>{
        const types={"index.html":"text/html","host.js":"text/javascript","prepare.js":"text/javascript",
            "worker-pcm-v3.js":"text/javascript","model-cache-v2.js":"text/javascript","pcm.js":"text/javascript",
            "dictation.js":"text/javascript","dictation-worker.js":"text/javascript",
            "decoder/portable-normalize.mjs":"text/javascript","decoder/ffmpeg-core.js":"text/javascript",
            "decoder/ffmpeg-core.wasm":"application/wasm"};
        const key = request.url.slice(prefix.length);
        if (key === "recording") return response.end(source);
        if (!Object.hasOwn(types,key)) return response.writeHead(404).end();
        response.writeHead(200,{"Content-Type":types[key]});
        const folder = fs.existsSync(path.join(engine,key)) ? engine : decoder;
        fs.createReadStream(path.join(folder,key)).pipe(response);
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
        await checkDictionaryBridge(page);
        source = execFileSync("ffmpeg",["-loglevel","error","-f","lavfi","-i","sine=frequency=440:duration=23",
            "-ar","16000","-f","wav","pipe:1"]);
        await checkDictation(page);
        source = video([]);
        const silent = await run();
        assert.equal(silent.at(-1).type,"error");
        assert(!silent.some(m=>m.type==="pcm"));
        console.log("Проверены первая аудиодорожка ("+positive+" Гц), подсказки, склейка диктовки и видео без звука");
    } finally {
        await browser?.close();
        server.close();
    }
}
main().catch(e=>{ console.error(e); process.exitCode=1; });
