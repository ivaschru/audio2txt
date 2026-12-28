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
        const types = {"/":"text/html","/app.js":"text/javascript","/editor.js":"text/javascript","/style.css":"text/css"};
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
        const empty={ready:true,rows:[],giga:true,models:true,retention:365,dictationSpelling:"фипо = Fippo",theme:"system",dark:false,speakerExport:true};
        await render(empty);
        assert.equal(await page.getByRole("heading",{name:"Мои записи"}).count(),1);
        // Обычная запись не открывает выбор источников и не просит
        // передать захват экрана. Проверяем саму команду на границе с Kotlin.
        await button("Начать запись на Android").click();
        assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"record"});
        await button("Импорт или диктовка").click();
        assert.deepEqual(await page.locator("dialog .list-button").allTextContents(),
            ["Импорт из файлов","Диктовка"]);
        await button("Импорт из файлов").click();
        await last("import");
        await button("Импорт или диктовка").click();
        await button("Диктовка").click();
        assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"record",dictation:true});
        await button("Настройки").click();
        // Запрос должен быть доступен и без сеанса. В нативную команду
        // подготовки письма не передаются адрес пользователя и содержимое библиотеки.
        await button("Политика конфиденциальности").click();
        await last("privacy");
        await button("Удаление аккаунта").click();
        assert(await page.getByText(/info@ravelin-ai\.ru/).isVisible());
        await button("Подготовить письмо").click();
        assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"requestDeletion"});
        await button("К настройкам").click();
        const usage = page.getByRole("checkbox",{name:"Отправлять статистику"});
        assert.equal(await usage.isChecked(),true);
        await usage.uncheck();
        await last("setting");
        assert.deepEqual(await page.evaluate(()=>[commands.at(-1).name,commands.at(-1).value]),["sendUsage",false]);
        await render({...empty,sendUsage:false});
        assert.equal(await usage.isChecked(),false);
        assert.equal(await page.getByText("Модели готовы").count(),1);
        const downloading = {...empty,models:false,work:{label:"Загрузка моделей · 235 из 500 МБ",percent:47,
            modelDownload:true,cancel:true,cancelLabel:"Отменить загрузку",ticket:"attempt1"}};
        await render(downloading);
        const progressTitle = "Загрузка моделей · 47% · 235 из 500 МБ";
        assert.equal(await page.getByText(progressTitle,{exact:true}).filter({visible:true}).count(),1);
        assert.equal(await page.locator("progress.progress-bar").getAttribute("value"),"47");
        assert.equal(await button("Скачать локальные модели").count(),0);
        await button("Отменить загрузку").click();
        assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"cancelWork",ticket:"attempt1"});
        await render({...empty,models:false,missingModels:["Nemotron"]});
        assert.equal(await page.getByText("Осталось скачать Nemotron").count(),1);
        await button("Докачать модели").click();
        await last("models");
        await render({...downloading,work:{...downloading.work,ticket:"attempt2"}});
        await button("Готово").click();
        assert.equal(await page.getByText(progressTitle,{exact:true}).filter({visible:true}).count(),1);
        await button("Отменить загрузку").click();
        assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"cancelWork",ticket:"attempt2"});
        await render(empty);
        assert.equal(await button("Отменить загрузку").count(),0);
        assert.equal(await page.getByText(progressTitle,{exact:true}).filter({visible:true}).count(),0);
        await button("Настройки").click();
        await button("Словарь").click();
        assert.equal(await page.getByText(/Словарь работает при диктовке и расшифровке записей/).count(),0);
        const hints = page.getByRole("textbox",{name:"Подсказки"});
        const spelling = page.getByRole("textbox",{name:"Точное написание"});
        assert.equal(await page.getByRole("checkbox",{name:"Встроенный словарь"}).count(),0);
        assert.equal(await spelling.inputValue(),"фипо = Fippo");
        assert.equal(await hints.count(),0);
        await spelling.fill("пул реквест = pull request");
        assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"setting",name:"dictationSpelling",value:"пул реквест = pull request"});
        await render({...empty,dictationSpelling:"пул реквест = pull request"});
        await button("К настройкам").click();
        await button("Словарь").click();
        assert.equal(await spelling.inputValue(),"пул реквест = pull request");
        await button("К настройкам").click();
        // У старой установки нет значения smartFormatting. Проверяем начальный
        // выбор и повторный показ после ответа Android с явным отказом.
        // Тема «Оформление» и флажок диктовки должны меняться независимо.
        const smart = page.getByRole("checkbox",{name:"Умное оформление",exact:true});
        assert(await smart.isChecked());
        await render({...empty,giga:true,editorReady:false});
        const editorDownload = button("Скачать модель оформления · 118 МБ");
        await editorDownload.click();
        await last("dictationModels");
        await render({...empty,giga:true,editorReady:true});
        assert.equal(await editorDownload.count(),0);
        await smart.uncheck();
        assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"setting",name:"smartFormatting",value:false});
        await render({...empty,smartFormatting:false});
        assert.equal(await smart.isChecked(),false);
        await page.getByLabel("Оформление",{exact:true}).selectOption("dark");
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
        // Шкала получает реальные события жеста. Во время движения
        // проверяем поздний тик MediaPlayer, чтобы не потерять превью.
        const slider=page.getByRole("slider",{name:"Позиция в записи"});
        const box=await slider.boundingBox();
        const touch=await page.context().newCDPSession(page);
        const point=(type,part)=>touch.send("Input.dispatchTouchEvent",{type,touchPoints:
            part==null ? [] : [{x:box.x+box.width*part,y:box.y+box.height/2}]});
        const playback={id:row.id,position:2000,duration:row.duration,playing:true};
        const tick=p=>page.evaluate(player=>window.updateMeters({player}),p);
        const drain=()=>page.evaluate(()=>commands.splice(0));
        await tick(playback);
        await drain();
        await point("touchStart",0.1);
        await point("touchMove",0.45);
        await point("touchMove",0.75);
        const preview=Number(await slider.inputValue());
        assert(preview>14000);
        await render({...empty,rows:[untranscribed],selected:untranscribed,player:playback,
            work:{row:row.id,label:"Расшифровка",percent:31}});
        await tick({...playback,playing:false});
        assert.equal(Number(await slider.inputValue()),preview);
        assert.equal(await page.locator("#elapsed").textContent(),"00:"+Math.floor(preview/1000));
        assert.deepEqual(await drain(),[{action:"beginSeek",id:row.id}]);
        await point("touchEnd");
        assert.deepEqual(await drain(),[{action:"seek",id:row.id,position:preview}]);
        assert.equal(Number(await slider.inputValue()),preview);
        await point("touchStart",0.85);
        await point("touchCancel");
        assert.deepEqual(await drain(),[{action:"beginSeek",id:row.id},{action:"seek",id:row.id,position:null}]);
        await tick(null);
        await slider.press("End");
        assert.deepEqual(await drain(),[{action:"seek",id:row.id,position:row.duration}]);
        await tick(playback);
        assert.equal(Number(await slider.inputValue()),2000);
        await page.mouse.move(box.x+box.width*0.1,box.y+box.height/2);
        await page.mouse.down();
        await page.mouse.move(box.x+box.width+10,box.y+box.height/2);
        await page.mouse.up();
        assert.deepEqual(await drain(),[{action:"beginSeek",id:row.id},{action:"seek",id:row.id,position:row.duration}]);
        for (const [label, expected] of [
            ["Сохранить аудио",{action:"exportAudio",id:row.id,save:true}],
            ["Поделиться аудио",{action:"exportAudio",id:row.id}],
        ]) {
            await button(label).click();
            assert.deepEqual(await page.evaluate(()=>commands.at(-1)),expected);
        }
        // Возврат в список во время жеста не должен породить отложенный
        // seek или возобновить звук командой отмены уже закрытому плееру.
        await drain();
        await point("touchStart",0.3);
        assert.equal(await page.evaluate(()=>window.nativeBack()),true);
        await render({...empty,rows:[row]});
        await point("touchEnd");
        assert.deepEqual(await drain(),[{action:"beginSeek",id:row.id},{action:"select",id:""}]);
        // Обновление доступно до первой записи и при отключённой
        // автосинхронизации, но не гостю и не параллельно текущей задаче.
        const hint = page.locator(".refresh-hint");
        const spinner = page.getByRole("progressbar",{name:"Синхронизация"});
        const pull = async (delta=100,end="touchEnd")=>{
            assert.equal(await hint.count(),0);
            // Начинаем на заголовке текущего экрана. На Linux из-за других
            // метрик шрифта фиксированная точка в карточке попадала на ползунок.
            const title = await page.locator("main h1").boundingBox();
            const x = title.x + title.width/2, start = title.y + title.height/2;
            const swipe=(type,distance)=>touch.send("Input.dispatchTouchEvent",{type,
                touchPoints:distance==null ? [] : [{x,y:start+distance}]});
            const header=await page.locator("header").boundingBox();
            await swipe("touchStart",0);
            let shortHeight, shortRotation;
            // Жест с отменой пересекает порог. Проверяем, что сначала открыт
            // лишь небольшой зазор, а стрелка поворачивается при продолжении.
            for (const distance of end==="touchCancel" ? [30,65,delta] : [delta]) {
                await swipe("touchMove",distance);
                if (distance!==30 && end!=="touchCancel") continue;
                assert.equal(await hint.getByText(/Потяните/).count(),0);
                assert.equal(await hint.getByText("Отпустите, чтобы синхронизировать",
                    {exact:true}).isVisible(),distance>=72);
                assert.deepEqual(await page.locator("header").boundingBox(),header);
                const height = (await hint.boundingBox()).height;
                assert(height>0);
                assert(Math.abs((await page.locator("main h1").boundingBox()).y-title.y-height)<1);
                const arrow=hint.locator(".icon");
                const rotation=await arrow.evaluate(node=>getComputedStyle(node).transform);
                const bounds=await arrow.boundingBox();
                assert(Math.abs(bounds.x+bounds.width/2-page.viewportSize().width/2)<1);
                if (distance===30) {
                    shortHeight=height;
                    shortRotation=rotation;
                } else {
                    assert(height>shortHeight);
                    assert.notEqual(rotation,shortRotation);
                }
            }
            await swipe(end);
            assert.equal(await hint.count(),0);
            return drain();
        };
        assert.deepEqual(await pull(),[]);
        const signed = {...empty,account:"test@example.invalid",auto:false};
        await render(signed);
        await button("Настройки").click();
        assert(await page.getByText("Потяните список записей вниз, чтобы синхронизировать данные с личным кабинетом.").isVisible());
        await drain();
        // Адрес выбирают на общей странице подключения. В настройках
        // клиента остаётся обычный выход, без второго способа входа.
        assert.equal(await button("Сменить аккаунт").count(),0);
        assert(await button("Выйти").isVisible());
        assert(await button("Удаление аккаунта").isVisible());
        assert(await button("Политика конфиденциальности").isVisible());
        await button("Синхронизировать").click();
        assert.deepEqual(await drain(),[{action:"sync"}]);
        await button("Готово").click();
        assert.equal(await page.locator("main").getByText(/Потяните/).count(),0);
        assert.deepEqual(await pull(30),[]);
        assert.deepEqual(await pull(100,"touchCancel"),[]);
        assert.deepEqual(await pull(),[{action:"sync"}]);
        assert.equal(await spinner.count(),1);
        assert.deepEqual(await pull(),[]);
        await render({...signed,rows:[row],work:{label:"Синхронизация",percent:0}});
        assert.equal(await spinner.count(),1);
        assert.equal(await spinner.textContent(),"");
        assert.deepEqual(await pull(),[]);
        await render({...signed,rows:[row]});
        assert.equal(await spinner.count(),0);
        assert.deepEqual(await pull(),[{action:"sync"}]);
        await render({...signed,rows:[row],selected:full});
        assert.deepEqual(await pull(),[]);
        const cloudOnly={...full,audio:false,cloudAudio:true};
        await render({...empty,rows:[cloudOnly],selected:cloudOnly});
        assert.equal(await button("Сохранить аудио").count(),0);
        assert.equal(await button("Поделиться аудио").count(),0);
        assert.equal(await button("Скачать аудио").count(),1);
        assert.equal(await button("Экспорт").count(),1);

        // Горизонтальный свайп не открывает запись и не удаляет её.
        // Используем настоящие касания, включая системную отмену жеста.
        const swipeRow = async (index,dx,dy=0,end="touchEnd")=>{
            const bounds = await page.locator(".swipe-row").nth(index).boundingBox();
            const x = bounds.x + bounds.width/2, y = bounds.y + bounds.height/2;
            const send = (type,part)=>touch.send("Input.dispatchTouchEvent",{type,
                touchPoints:part==null ? [] : [{x:x+dx*part,y:y+dy*part}]});
            await send("touchStart",0);
            // При вертикальном жесте Chromium сначала выбирает ось, затем
            // передаёт прокрутку композитору. Двух событий иногда хватает
            // только на этот переход. Отправляем промежуточные координаты
            // по той же траектории, не меняя длину жеста и проверку scrollTop.
            if (Math.abs(dy) > Math.abs(dx)) {
                for (let step=1; step<=9; step++) await send("touchMove",step/9);
            } else {
                await send("touchMove",0.6);
                await send("touchMove",1);
            }
            await send(end);
        };
        const reveal = button("В корзину");
        const listState = {...signed,rows:[{...row,cloud:true},{...row,id:"2",title:"Вторая",created:1}]};
        await render(listState);
        await drain();
        await swipeRow(0,-120,5,"touchCancel");
        assert.equal(await reveal.count(),0);
        await swipeRow(0,-25);
        assert.equal(await reveal.count(),0);
        await swipeRow(0,-155);
        assert.equal(await reveal.count(),1);
        await swipeRow(1,-100);
        assert.equal(await reveal.count(),1);
        assert(await page.locator(".swipe-row").nth(1).locator(".swipe-trash").isEnabled());
        await page.locator(".item").nth(1).tap();
        assert.equal(await reveal.count(),0);
        await swipeRow(0,-110);
        await swipeRow(0,100);
        assert.equal(await reveal.count(),0);
        assert.deepEqual(await drain(),[]);
        // Вручную и по таймеру отправляется одно и то же действие.
        // Сам свайп только открывает кнопку.
        await swipeRow(0,-110);
        await reveal.tap();
        assert.deepEqual(await drain(),[{action:"trash",id:row.id}]);
        assert.equal(await reveal.count(),0);
        await swipeRow(0,5,100);
        assert.deepEqual(await drain(),[{action:"sync"}]);

        // Включение таймера не меняет команду.
        await render({...listState,auto:true});
        await swipeRow(0,-110);
        assert.deepEqual(await drain(),[]);
        await button("В корзину").tap();
        assert.deepEqual(await drain(),[{action:"trash",id:row.id}]);
        const withEdits = {...full,cloud:true,preferCloud:true,
            alternative:{speakers:{},cues:[{start:0,end:200,speaker:null,text:"Новая версия"}]}};
        await render({...signed,auto:false,rows:[withEdits],selected:withEdits,textSize:"large"});
        assert.equal(await page.locator(".cue p").textContent(),"Новая версия");
        await button("Действия с записью").click();
        assert.equal(await button("Удалить из кабинета…").count(),0);
        assert.equal(await button("Удалить с Android и из кабинета…").count(),0);
        assert.equal(await button("В корзину").count(),1);
        await button("Синхронизировать").click();
        assert.equal((await drain()).at(-1).action,"sync");

        // Большая библиотека не должна создавать тысячу кнопок сразу.
        // Поиск охватывает даже ещё не показанные карточки.
        const many = Array.from({length:1000},(_,i)=>({...row,id:String(i),created:1700000000000-i,title:"Карточка "+i}));
        await render({...empty,rows:many});
        const search=page.getByRole("searchbox",{name:"Поиск по названию"});
        const cards = page.locator(".home .list .item");
        const initial = await cards.count();
        assert(initial>0 && initial<many.length);
        assert.equal(await cards.first().locator("b").textContent(),"Карточка 0");
        // Chromium передаёт вертикальную прокрутку композитору. После
        // замены короткого списка длинным ждём кадр с новой областью.
        await page.evaluate(()=>new Promise(done=>requestAnimationFrame(()=>requestAnimationFrame(done))));
        await swipeRow(2,-4,-115);
        await page.waitForFunction(()=>document.querySelector("main").scrollTop>0);
        assert.equal(await reveal.count(),0);
        await page.locator("main").evaluate(node=>node.scrollTop=node.scrollHeight);
        await page.waitForFunction(n=>document.querySelectorAll(".home .list .item").length>n,initial);
        await render({...empty,rows:many});
        assert(await cards.count()>initial);
        await search.fill("Карточка 999");
        assert.deepEqual(await cards.locator("b").allTextContents(),["Карточка 999"]);
        await search.fill("");
        assert.equal(await cards.count(),initial);
        await render({...empty,rows:[row]});
        await search.fill("План");
        await page.getByRole("button",{name:/Планёрка/}).click();
        await last("select");
        await render({...empty,rows:[row],selected:full});
        assert.equal(await page.getByText("Привет <img>",{exact:true}).count(),1);
        assert.equal(await page.locator("img").count(),0);
        await button("00:02").click();
        assert.equal(await page.evaluate(()=>commands.at(-1).position),2300);
        // Объединение фрагментов на стороне Kotlin проверяет LibraryTest.
        // WebView получает уже готовые реплики, как при экспорте.
        const joined = {speakers:{a:"Анна"},cues:[
            {start:0,end:21000,speaker:"a",text:"Говорили с ним вчера."}
        ]};
        await render({...empty,rows:[row],selected:{...full,document:joined,alternative:full.document}});
        const blocks = page.locator(".cue p");
        assert.deepEqual(await blocks.allTextContents(),["Говорили с ним вчера."]);
        assert.deepEqual(await page.locator(".cue-meta b").allTextContents(),["Анна"]);
        const findText = page.getByRole("searchbox",{name:"Поиск в расшифровке"});
        await findText.fill("С НИМ");
        assert.equal(await blocks.count(),1);
        assert.deepEqual(await page.locator(".cue-meta button").allTextContents(),["00:00"]);
        assert.equal(await button("00:00").getAttribute("title"),"Слушать с начала реплики");
        await button("00:00").click();
        assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"play",id:row.id,position:0});
        await button("Из кабинета").click();
        assert.equal(await blocks.count(),0);
        await findText.fill("");
        assert.deepEqual(await blocks.allTextContents(),["Привет <img>"]);
        await button("На Android").click();
        assert.deepEqual(await page.evaluate(()=>state.selected.document),joined);

        // Ручное разделение в редакторе нельзя склеивать повторно в WebView.
        const manual = {speakers:{a:"Анна"},cues:[
            {start:0,end:15000,speaker:"a",text:"Говорили с"},
            {start:15040,end:21000,speaker:"a",text:"ним вчера."}
        ]};
        await render({...empty,rows:[row],selected:{...full,document:manual},player:playback});
        const current = page.locator(".cue.playing p");
        assert.deepEqual(await current.allTextContents(),["Говорили с"]);
        await tick({...playback,position:15000});
        assert.equal(await current.count(),0);
        await tick({...playback,position:15040});
        assert.deepEqual(await current.allTextContents(),["ним вчера."]);
        await findText.fill("вчера");
        assert.deepEqual(await current.allTextContents(),["ним вчера."]);
        await tick(playback);
        assert.equal(await current.count(),0);
        assert.ok(await findText.evaluate(el=>document.activeElement===el));
        await findText.fill("");
        assert.deepEqual(await current.allTextContents(),["Говорили с"]);
        await tick({...playback,playing:false});
        assert.equal(await current.count(),0);
        await tick({...playback,id:"other"});
        assert.equal(await current.count(),0);
        await render({...empty,rows:[row],selected:{...cloudOnly,document:manual}});
        assert.deepEqual(await blocks.allTextContents(),["Говорили с","ним вчера."]);
        assert.equal(await page.locator(".cue-meta button").count(),0);
        assert.deepEqual(await page.locator(".cue-meta span").allTextContents(),["00:00","00:15"]);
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
        // Пока первая запись загружается, запускаем вторую. Статус
        // и отмена относятся только к открытой карточке.
        const first = {...untranscribed,job:true};
        const second = {...untranscribed,id:"2",title:"Вторая"};
        const busy = {row:"1",ticket:"first",cancel:true,label:"Загрузка аудио",percent:37};
        const parallel = {...signed,rows:[first,second],cloudJobs:{"1":busy}};
        await render({...parallel,selected:second});
        assert.equal(await page.getByText(/Загрузка аудио/).count(),0);
        await button("В облаке").click();
        assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"cloud",id:"2",speakers:true});
        const other = {row:"2",ticket:"second",cancel:true,label:"Проверка задания",percent:-1};
        const both = {...parallel,cloudJobs:{"1":busy,"2":other}};
        await render({...both,selected:first});
        assert(await button("Проверить задание").isDisabled());
        assert.equal(await page.getByText(/Загрузка аудио · 37%/).count(),1);
        await render({...both,selected:second});
        assert(await button("В облаке").isDisabled());
        assert.equal(await page.getByText("Проверка задания").count(),1);
        await button("Остановить").click();
        assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"cancelWork",ticket:"second"});
        await render({...parallel,selected:{...second,job:true,readyToStart:true}});
        assert.equal(await page.getByRole("dialog").count(),0);
        assert.equal(await page.getByText(/Стоимость|Подтвердите стоимость/).count(),0);
        await button("В облаке").click();
        assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"cloud",id:"2",speakers:true});
        {
            await render({...empty,models:false,giga:false,selected:untranscribed});
            await button("Скачать модели").click();
            assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"transcribe",id:"1",speakers:true,install:true});
            await render({...empty,models:false,giga:true,selected:untranscribed});
            await page.getByRole("checkbox",{name:"Разделять по говорящим"}).uncheck();
            await button("На устройстве").click();
            assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"transcribe",id:"1",speakers:false});
            await render({...empty,expired:true,alert:"Сеанс истёк."});
            await button("Позже").click();
            await last("dismiss");
            await render({...empty,account:"demo@example.invalid",balanceTime:"1 ч 30 мин"});
            await button("Настройки").click();
            assert.equal(await page.getByText(/1 ч 30 мин/).count(),1);
            await render({...empty,account:"demo@example.invalid",dictation:"Тестовая фраза"});
            await button("Готово").click();
            await page.getByText("Тестовая фраза").waitFor();
            await button("Скопировать").click();
            await last("copyDictation");
            await render(empty);

            // Два локальных задания. Новое не блокируется соседним, а
            // отмена ожидающей строки адресована её собственной попытке.
            const current={row:"1",ticket:"local1",label:"Подготовка аудио",percent:5,cancel:true};
            const queued={row:"2",ticket:"local2",label:"В очереди · 1",percent:-1,cancel:true,cancelLabel:"Убрать из очереди"};
            const localState={...empty,work:current,rows:[untranscribed,second],selected:second};
            await render({...localState,localJobs:{"1":current}});
            await button("В очередь").click();
            assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"transcribe",id:"2",speakers:true});
            await render({...localState,localJobs:{"1":current,"2":queued}});
            await button("Убрать из очереди").click();
            assert.deepEqual(await page.evaluate(()=>commands.at(-1)),{action:"cancelWork",ticket:"local2"});
            await render(empty);
            await button("Диктовка с клавиатуры").click();
            await button("Разрешить микрофон").click();
            await last("keyboardMic");
            await button("Включить Audio2TXT в Android").click();
            await last("keyboardSettings");
            await button("Готово").click();

            const draft={speakers:{a:"Аня",b:"Иван"},cues:[
                {start:0,end:1600,speaker:"a",text:"Первая вторая"},
                {start:2000,end:4000,speaker:"b",text:"Ответ."}]};
            const editRow={...row,document:draft,versions:true};
            const snap={number:6,id:"1",current:draft,duration:21000,original:full.document};
            await render({...empty,rows:[row],selected:editRow});
            await button("Изменить").click();
            await last("openEdit");
            await page.evaluate(x=>window.openEdit(x),snap);
            const modal=page.getByRole("dialog");
            await modal.getByText("Первая вторая").click();
            const phrase=modal.getByLabel("Текст реплики");
            await phrase.fill("Привет мир");
            await modal.getByLabel("Начало").fill("00:00:02.500");
            await modal.getByRole("button",{name:"Готово"}).click();
            assert.match(await modal.getByRole("alert").innerText(),/Проверьте порядок/);
            await modal.getByLabel("Начало").fill("00:00:00.100");
            await modal.getByLabel("Имя",{exact:true}).fill("Анна");
            await phrase.evaluate(t=>t.setSelectionRange(6,6));
            await button("Разделить у курсора").click();
            assert.equal(await modal.locator(".edit-line").count(),3);
            await modal.getByText("мир",{exact:true}).click();
            await button("Объединить со следующей").click();
            assert.equal(await modal.getByText("мир Ответ.").count(),1);
            await button("Отменить правку").click();
            await modal.getByText("Ответ.",{exact:true}).click();
            await modal.getByLabel("Объединить говорящего с…").selectOption("a");
            await button("Готово").click();
            await button("Сохранить").click();
            const saved=await page.evaluate(()=>commands.at(-1));
            assert.equal(saved.action,"saveEdit");
            assert.deepEqual(saved.document.speakers,{a:"Анна"});
            assert.deepEqual(saved.document.cues.map(c=>[c.start,c.end,c.speaker,c.text]),
                [[100,1000,"a","Привет"],[1000,1600,"a","мир"],[2000,4000,"a","Ответ."]]);
            // Ошибка записи оставляет черновик. Успешный ответ закрывает только его.
            await page.evaluate(()=>window.editResult(6,false));
            assert.equal(await modal.locator(".edit-line").count(),3);
            await page.evaluate(()=>window.editResult(6,true));
            await button("Версии").click();
            await page.evaluate(x=>window.openEdit(x),snap);
            await button("Исходная расшифровка").click();
            assert.equal(await modal.getByText("Привет <img>").count(),1);
            assert.equal(await modal.locator("img").count(),0);
            await button("Использовать эту версию").click();
            assert.equal(await page.evaluate(()=>commands.at(-1).mode),"original");
            await page.evaluate(()=>window.editResult(6,true));
            await render({...empty,selected:{...editRow,conflicts:["document"]}});
            await button("Сравнить правки").click();
            await page.evaluate(x=>window.openEdit(x),{...snap,conflict:full.document,disputed:[0]});
            await modal.getByRole("checkbox").check();
            await button("Сохранить выбор").click();
            assert.deepEqual(await page.evaluate(()=>commands.at(-1).selected),[0]);
            await page.evaluate(()=>window.editResult(6,true));
        }
        assert.deepEqual(errors,[]);
        console.log("Library, import, recorder controls, theme, search, transcript and audio export, rename, cloud start, voice panel, local queue, editing and history passed");
    } finally { if(browser) await browser.close(); server.close(); }
}

main().catch(e=>{console.error(e);process.exitCode=1;});
