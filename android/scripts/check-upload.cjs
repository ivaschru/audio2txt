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

// Оставляем настоящие воркеры и MessagePort для наложений. Подменяем
// только модель в тестовом HTTP-ответе, её веса не нужны в браузере.
async function checkRecognition(page) {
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
        await runAudio2TXT(false,false);
        const plain = messages.at(-1);
        await runAudio2TXT(true,false);
        return {plain,split:messages.at(-1)};
    });
    assert.equal(result.plain.type,"result",result.plain.message);
    assert.equal(result.plain.document.cues[0].text,"Проверка словаря");
    assert.equal(result.split.type,"result",result.split.message);
    assert.deepEqual(result.split.document.cues.map(word=>word.text),["Проверка","словаря","Проверка","словаря"]);
}

// Запускаем той же командой, что и обычную запись. Имя URL тоже одно
// и то же. Отличить два источника от стерео может только декодер файла.
// Тестовые ответы распознавателя одинаковы на обоих каналах. Сигнал
// с микрофона тише в четыре раза, поэтому в тексте остаётся одна фраза.
async function checkAutomaticTracks(page, setSource) {
    const {meetingHeader} = await import(path.join(decoder,"meeting-wav.mjs"));
    const frames = 32000;
    const stereo = new Int16Array(frames * 2);
    for (let i = 0; i < frames; i++) {
        const sample = Math.round(3000 * Math.sin(2 * Math.PI * 440 * i / 16000));
        stereo[2*i] = sample;
        stereo[2*i+1] = sample * 4;
    }
    setSource(Buffer.concat([meetingHeader(frames), Buffer.from(stereo.buffer)]));
    // Новая WebView на каждую расшифровку, как на устройстве. Прогресс
    // предыдущего задания не скроет сообщения первого прохода.
    await page.reload();
    const result = await page.evaluate(async ()=>{
        await runAudio2TXT(false,false);
        const dir = await navigator.storage.getDirectory();
        const files = [];
        for await (const key of dir.keys()) files.push(key);
        return {reply:messages.at(-1), stages:messages.filter(m=>m.type==="progress").map(m=>m.label), files};
    });
    assert.equal(result.reply.type,"result",result.reply.message);
    assert(result.stages.some(s=>s.startsWith("Микрофон")));
    assert(result.stages.some(s=>s.startsWith("Системный звук")));
    assert(result.stages.includes("Подавление эха"));
    assert.equal(result.reply.document.duration_ms,2000);
    assert.equal(result.reply.document.cues.map(c=>c.text).join(" "),"Проверка словаря");
    assert.deepEqual(result.files,[]);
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
    const reply = await page.evaluate(async ()=>{
        await runAudio2TXT(false,true);
        return messages.at(-1);
    });
    assert.equal(reply.type,"result",reply.message);
    assert.equal(reply.document.cues.map(c=>c.text).join(" "),"Это наш навык.");
}

async function main() {
    let source = video([440,1320]);
    const server = http.createServer((request,response)=>{
        const types={"index.html":"text/html","host.js":"text/javascript","prepare.js":"text/javascript",
            "meeting-wav.mjs":"text/javascript","meeting-host.mjs":"text/javascript",
            "meeting-worker.mjs":"text/javascript","meeting.mjs":"text/javascript",
            "worker-pcm-v3.js":"text/javascript","model-cache-v2.js":"text/javascript","pcm.js":"text/javascript",
            "dictation.js":"text/javascript","dictation-worker.js":"text/javascript",
            "decoder/portable-normalize.mjs":"text/javascript","decoder/ffmpeg-core.js":"text/javascript",
            "decoder/ffmpeg-core.wasm":"application/wasm"};
        const key = request.url.slice(prefix.length);
        if (key === "recording") return response.end(source);
        if (!Object.hasOwn(types,key)) return response.writeHead(404).end();
        response.writeHead(200,{"Content-Type":types[key]});
        const folder = fs.existsSync(path.join(engine,key)) ? engine : decoder;
        if (key === "worker-pcm-v3.js") {
            // Реальный план разрезает непрерывную фразу на 21,5 с и 4,5 с.
            // Проверяем размеры на самой границе декодера, без моста Kotlin.
            const worker = fs.readFileSync(path.join(folder,key),"utf8");
            return response.end(worker + `
                recognizer = {};
                let part = 0;
                decodePortable = block => {
                    if (typeof Audio2TXTDictation === "undefined")
                        return {text:"Проверка словаря",tokens:["Проверка"," словаря"],timestamps:[0,.12]};
                    if (block.length !== [344000,72000][part++]) throw Error("Неверная длина фрагмента");
                    return part === 1 ? {text:"Это наш",tokens:["Это"," наш"],timestamps:[18,20]}
                        : {text:"Наш навык.",tokens:["Наш"," навык."],timestamps:[1.5,3.5]};
                };`);
        }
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
        await checkRecognition(page);
        await checkAutomaticTracks(page, bytes=>{ source = bytes; });
        source = execFileSync("ffmpeg",["-loglevel","error","-f","lavfi","-i","sine=frequency=440:duration=23",
            "-ar","16000","-f","wav","pipe:1"]);
        await checkDictation(page);
        source = video([]);
        const silent = await run();
        assert.equal(silent.at(-1).type,"error");
        assert(!silent.some(m=>m.type==="pcm"));
        console.log("Проверены первая дорожка ("+positive+" Гц), наложения, автоматическая обработка двух источников, диктовка и видео без звука");
    } finally {
        await browser?.close();
        server.close();
    }
}
main().catch(e=>{ console.error(e); process.exitCode=1; });
