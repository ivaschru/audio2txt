/* Exercise the packaged UI through the same message boundary as Android.
 * The Java service and Android URI grants need a device smoke test as well. */
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const http = require("node:http");
const { chromium } = require("playwright-core");
const assets = path.join(__dirname,"../app/src/main/assets/ui");

async function main() {
    const server = http.createServer((request,response)=>{
        const types = {"/":"text/html","/app.js":"text/javascript","/style.css":"text/css"};
        const name = request.url;
        if (!types[name]) return response.writeHead(404).end();
        response.writeHead(200,{"Content-Type":types[name]});
        fs.createReadStream(path.join(assets,name === "/" ? "index.html" : name)).pipe(response);
    });
    let browser;
    await new Promise(resolve=>server.listen(0,"127.0.0.1",resolve));
    try {
        browser = await chromium.launch({executablePath:process.env.CHROME || undefined,headless:true});
        const page = await browser.newPage({viewport:{width:393,height:789},isMobile:true,hasTouch:true});
        const errors = [];
        page.on("pageerror",e=>errors.push(String(e)));
        await page.addInitScript(()=>{
            window.commands = [];
            window.NativeAudio={action:raw=>commands.push(JSON.parse(raw))};
        });
        await page.goto("http://127.0.0.1:"+server.address().port);
        assert.equal(await page.evaluate(()=>commands[0]?.action),"ready",errors.join("\n"));
        async function render(state) { await page.evaluate(value=>window.updateNative(value),state); }
        function button(label) { return page.getByRole("button",{name:label,exact:true}); }
        async function last(action) {
            assert.equal(await page.evaluate(()=>commands.at(-1)?.action),action);
        }
        const empty={ready:true,rows:[],giga:true,models:true,retention:7,theme:"system",dark:false,speakerExport:true};
        await render(empty);
        assert.equal(await page.getByRole("heading",{name:"Мои записи"}).count(),1);
        await button("Импорт или диктовка").click();
        await button("Импорт из файлов").click();
        await last("import");
        await button("Настройки").click();
        assert.equal(await page.getByText("Модели готовы").count(),1);
        await page.getByLabel("Оформление").selectOption("dark");
        await last("setting");
        await render({...empty,dark:true,theme:"dark"});
        assert(await page.locator("html").evaluate(node=>node.classList.contains("dark")));
        await button("Готово").click();
        const take={id:"mic",dictation:false,paused:false,seconds:0,level:0.1};
        await render({...empty,take});
        await button("Пауза").click();
        await last("pause");
        await render({...empty,take:{...take,paused:true,seconds:4}});
        await button("Продолжить").click();
        await last("resume");
        await button("Стоп").click();
        await last("stop");
        const row={id:"1",title:"Планёрка <b>тест</b>",created:10,duration:21000,audio:true,text:true,hasLocal:true};
        const full={...row,document:{speakers:{"a":"Анна"},cues:[{start:2300,end:3200,speaker:"a",text:"Привет <img>"}]}};
        const untranscribed={...row,text:false,hasLocal:false};
        await render({...empty,rows:[untranscribed],selected:untranscribed});
        for (const [label, expected] of [
            ["Сохранить аудио",{action:"exportAudio",id:row.id,save:true}],
            ["Поделиться аудио",{action:"exportAudio",id:row.id}],
        ]) {
            await button(label).click();
            assert.deepEqual(await page.evaluate(()=>commands.at(-1)),expected);
        }
        const cloudOnly={...full,audio:false,cloudAudio:true};
        await render({...empty,rows:[cloudOnly],selected:cloudOnly});
        assert.equal(await button("Сохранить аудио").count(),0);
        assert.equal(await button("Поделиться аудио").count(),0);
        assert.equal(await button("Скачать аудио").count(),1);
        assert.equal(await button("Экспорт").count(),1);

        await render({...empty,rows:[row]});
        const search=page.getByRole("searchbox",{name:"Поиск по названию"});
        await search.fill("План");
        await page.getByRole("button",{name:/Планёрка/}).click();
        await last("select");
        await render({...empty,rows:[row],selected:full});
        assert.equal(await page.getByText("Привет <img>",{exact:true}).count(),1);
        assert.equal(await page.locator("img").count(),0);
        await button("00:02").click();
        assert.equal(await page.evaluate(()=>commands.at(-1).position),2300);
        // Разрез в 15 секунд не дробит фразу на экране. Обе исходные
        // позиции должны оставаться доступными даже в результатах поиска.
        const joined = {speakers:{a:"Анна"},cues:[
            {start:0,end:15000,speaker:"a",text:" Говорили с "},
            {start:15040,end:21000,speaker:"a",text:" ним вчера. "}
        ]};
        await render({...empty,rows:[row],selected:{...full,document:joined,alternative:full.document}});
        const blocks = page.locator(".cue p");
        assert.deepEqual(await blocks.allTextContents(),["Говорили с ним вчера."]);
        assert.deepEqual(await page.locator(".cue-meta b").allTextContents(),["Анна"]);
        const findText = page.getByRole("searchbox",{name:"Поиск в расшифровке"});
        await findText.fill("С НИМ");
        assert.equal(await blocks.count(),1);
        for (const [label,position] of [["00:00",0],["00:15",15040]]) {
            await button(label).click();
            assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"play",id:row.id,position});
        }
        await button("Из кабинета").click();
        assert.equal(await blocks.count(),0);
        await findText.fill("");
        assert.deepEqual(await blocks.allTextContents(),["Привет <img>"]);
        await button("На Android").click();
        assert.deepEqual(await page.evaluate(()=>state.selected.document),joined);

        // Два одинаковых имени не гарантируют один голос. Пустая
        // метка и конец фразы также сохраняют границу между репликами.
        const cues = [
            [0,100,"a","Начало"], [3100,3200,"a","продолжение"],
            [6201,6300,"a","Пауза"], [6300,6500,"b","Другой"],
            [6500,6600,null,"Без"], [6600,6700,null,"метки"],
            [6700,6800,"a","«Готово!» "], [6800,6900,"a","Да?"],
            [6900,7000,"a","Да…"], [7000,7100,"a","Конец."], [7100,7200,"a","Дальше"]
        ].map(([start,end,speaker,text])=>({start,end,speaker,text}));
        const sample = {speakers:{a:"Анна",b:"Анна"},cues};
        await render({...empty,rows:[row],selected:{...cloudOnly,document:sample}});
        assert.deepEqual(await blocks.allTextContents(),["Начало продолжение","Пауза","Другой",
            "Без","метки","«Готово!»","Да?","Да…","Конец.","Дальше"]);
        assert.equal(await page.locator(".cue-times button").count(),0);
        assert.equal(await page.locator(".cue-times span").count(),cues.length);
        // При длинном монологе прокручиваются только таймкоды.
        // Метка говорящего остаётся видимой в узком окне.
        const long = {speakers:{a:"Говорящий 1"},cues:Array.from({length:20},(_,i)=>({
            start:i*15000,end:(i+1)*15000,speaker:"a",text:"слово"
        }))};
        await render({...empty,dark:true,rows:[row],selected:{...full,duration:300000,document:long}});
        assert.equal(await blocks.count(),1);
        assert(await page.locator(".cue-times").evaluate(el=>el.scrollWidth>el.clientWidth));
        await button("04:45").click();
        assert.equal(await page.evaluate(()=>commands.at(-1).position),285000);
        assert(await page.locator("main").evaluate(el=>el.scrollWidth===el.clientWidth));
        await render({...empty,rows:[row],selected:full});
        await button("Экспорт").click();
        for(const format of ["TXT","DOCX","PDF","CSV","JSON","SRT","VTT"]) {
            await button(format).click();
            await button("Поделиться "+format).click();
            await last("export");
            assert.equal(await page.evaluate(()=>commands.at(-1).format),format);
        }
        await button("Готово").click();
        await button("Переименовать").click();
        await page.getByLabel("Название записи").fill("Новое название");
        await button("Сохранить").click();
        await last("rename");
        await render({...empty,rows:[row],selected:full,quote:{row:"1",kopecks:173}});
        assert.equal(await page.getByText(/1,73/).count(),1);
        await page.getByRole("dialog").getByRole("button",{name:"Расшифровать",exact:true}).click();
        await last("pay");
        assert.deepEqual(errors,[]);
        console.log("Library, import, recorder controls, theme, search, transcript and audio export, rename and price UI passed");
    } finally { if(browser) await browser.close(); server.close(); }
}

main().catch(e=>{console.error(e);process.exitCode=1;});
