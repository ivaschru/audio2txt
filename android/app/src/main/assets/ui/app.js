"use strict";
const $ = id => document.getElementById(id);
const header = $("top"), main = $("main"), bottom = $("bottom"), dialog = $("dialog"), alertBox = $("alert");
const assets = {
    keyboard:'<rect x="2" y="5" width="20" height="14" rx="3"/><path d="M6 9h.2M10 9h.2M14 9h.2M18 9h.2M6 12h.2M10 12h.2M14 12h.2M18 12h.2M8 15h8"/>',
    settings:'<circle cx="12" cy="12" r="3"/><path d="M10 3h4l.6 2.7 2 .9 2.4-1.3 2 3.4-2 1.8v3l2 1.8-2 3.4-2.4-1.3-2 .9L14 21h-4l-.6-2.7-2-.9L5 18.7l-2-3.4 2-1.8v-3L3 8.7l2-3.4 2.4 1.3 2-.9Z"/>',
    mic:'<rect x="9" y="2.5" width="6" height="13" rx="3" fill="currentColor"/><path d="M5 10.5v1a7 7 0 0 0 14 0v-1M12 19v3m-3 0h6"/>',
    refresh:'<path d="M20 5v6h-6M20 11a8 8 0 1 0-1.6 6" stroke-width="2.2"/>',
    plus:'<path d="M12 5v14M5 12h14"/>',
    wave:'<path d="M2 12h2l2-5 2 10 3-14 3 18 2-13 2 8 2-4h2"/>',
    more:'<circle cx="5" cy="12" r="1" fill="currentColor"/><circle cx="12" cy="12" r="1" fill="currentColor"/><circle cx="19" cy="12" r="1" fill="currentColor"/>',
    search:'<circle cx="10.5" cy="10.5" r="6"/><path d="m15.1 15.1 5 5"/>',
    close:'<path d="m6 6 12 12M18 6 6 18"/>',
    left:'<path d="m15 5-7 7 7 7"/>',
    right:'<path d="m9 6 6 6-6 6"/>',
    trash:'<path d="M4 6h16M9 6V3h6v3m3 0-1 15H7L6 6m4 4v7m4-7v7"/>',
    cloud:'<path d="M7 18a4.5 4.5 0 1 1 .8-8.9 5.2 5.2 0 0 1 10.1 1.4 3.8 3.8 0 1 1 .1 7.5Z"/>',
    check:'<path d="m5 12 4 4L19 6"/>',
    pause:'<path d="M9 5v14m6-14v14" stroke-width="3.3"/>',
    play:'<path d="m9 4 11 8-11 8z" fill="currentColor"/>',
    stop:'<rect x="6" y="6" width="12" height="12" rx="1" fill="currentColor"/>',
    folder:'<path d="M3 19V5h6l2 3h10v11Z"/>',
    share:'<path d="M12 15V2m-4 4 4-4 4 4M8 9H5v12h14V9h-3"/>',
    edit:'<path d="m5 19 1-5L17 3l4 4L10 18ZM14 6l4 4"/>',
    text:'<path d="M3 5h18v12h-9l-5 4v-4H3ZM7 9h10M7 13h7"/>',
    download:'<path d="M12 3v12m-5-5 5 5 5-5m-13 9h16"/>'
};
function icon(name) {
    // All markup comes from this static icon table. Transcripts, file
    // names and server errors are inserted exclusively as text nodes.
    const element = document.createElement("span");
    element.className = "icon";
    element.setAttribute("aria-hidden","true");
    element.innerHTML = '<svg width="100%" height="100%" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round">'+assets[name]+'</svg>';
    return element;
}
function el(tag, classes, ...contents) {
    const node = document.createElement(tag);
    if (classes) node.className = classes;
    node.append(...contents.flat(Infinity).filter(value => value != null));
    return node;
}
function btn(label, classes, handler, symbol, glyphOnly = false) {
    const node = el("button",classes,symbol ? icon(symbol) : null,glyphOnly ? null : label);
    node.type = "button";
    if (glyphOnly) node.setAttribute("aria-label",label);
    node.addEventListener("click",handler);
    return node;
}
function native(action, fields = {}) {
    window.NativeAudio.action(JSON.stringify({action,...fields}));
}
function call(action, fields, label, style = "secondary", symbol) {
    return btn(label,style,() => native(action,fields),symbol);
}

const displayDate = new Intl.DateTimeFormat("ru-RU",{day:"numeric",month:"short",hour:"2-digit",minute:"2-digit"});
// Same empty-state waveform proportions as the iPhone app.
const bars = [.26,.48,.32,.76,.57,.93,.61,.38,.70,.48,.26,.38,.22,.48,.34,.70,.95,.56,.74,.45,.31,.50,.26,.38,.20]
    .map(value => value*40);
const formats = ["TXT","DOCX","PDF","CSV","JSON","SRT","VTT"];
let state = {rows:[]}, last = "", sheet = null;
let query = "", transcriptQuery = "", alternative = false, redo = false, speakers = true, format = "TXT";

function clock(ms) {
    const seconds = Math.floor(ms/1000);
    const two = n => String(n).padStart(2,"0");
    const mm = two(Math.floor(seconds/60)%60);
    return (seconds >= 3600 ? two(Math.floor(seconds/3600))+":" : "") + mm+":"+two(seconds%60);
}
function makeWave(live = false) {
    return el("div",live ? "wave live-wave" : "wave",...bars.map(h => {
        const bar = el("i"); bar.style.height = (live ? 3 : h)+"px"; return bar;
    }));
}
function check(label, checked, onChange) {
    const input = el("input");
    input.type = "checkbox"; input.checked = !!checked;
    input.addEventListener("change",()=>onChange(input.checked));
    return el("label","check",input,label);
}
function search(value, label, handler) {
    const input = el("input");
    input.placeholder = label; input.type = "search"; input.value = value;
    input.setAttribute("aria-label",label);
    input.addEventListener("input",()=>handler(input.value));
    return el("label","field",icon("search"),input);
}
// Результат может прийти, пока открыты настройки или редактор.
// Сначала завершаем это действие, затем показываем отложенную фразу.
let waitingPhrase = false;
function revealPhrase() {
    if (waitingPhrase && state.dictation && !sheet) {
        waitingPhrase = false;
        show("dictation");
    }
}
function show(kind, data = {}) {
    closeRow();
    sheet = {kind,data};
    drawSheet(true);
    if (!dialog.open) dialog.showModal();
}
function dismiss() {
    if (sheet?.kind === "edit") { leaveEditor(); return; }
    const kind = sheet?.kind;
    sheet = null;
    if (dialog.open) dialog.close();
    // На медленном соединении до следующего события могут пройти минуты.
    // Сразу переносим прогресс из закрытых настроек на основной экран.
    if (kind === "settings" && state.work && !state.work.row) repaint();
    if (kind === "dictation") native("clearDictation");
    else queueMicrotask(revealPhrase);
    drawAlert();
}
dialog.addEventListener("cancel", e => { e.preventDefault(); dismiss(); });
dialog.addEventListener("click", e => { if (e.target === dialog) dismiss(); });

function go(id) {
    alternative = false; redo = false; transcriptQuery = ""; speakers = true;
    main.scrollTop = 0;
    native("select",{id:id ?? ""});
}
function brand() {
    const mark = el("span","brand");
    mark.innerHTML = '<svg aria-hidden="true" viewBox="0 0 26 24"><path fill="currentColor" d="M1 23h4L13.48 2h-4Z"/><path fill="var(--mark)" d="M8 23h4l6.06-15h-4ZM15 23h4l3.64-9h-4Z"/></svg>';
    mark.append("Audio2TXT");
    return mark;
}
function drawHead(row) {
    if (!row) {
        header.replaceChildren(brand(),el("div","row",
            btn("Диктовка с клавиатуры","circle",()=>show("keyboard"),"keyboard",true),
            btn("Настройки","circle",()=>show("settings"),"settings",true)));
        return;
    }
    const back = btn("Мои записи","quiet",()=>go(null),"left");
    const edit = btn("Переименовать","circle",()=>show("rename",{row}),"edit",true);
    const more = btn("Действия с записью","circle",()=>show("item",{row}),"more",true);
    header.replaceChildren(back,el("div","row",edit,more));
}

function matching(row, term) { return row.title.toLocaleLowerCase("ru").includes(term.trim().toLocaleLowerCase("ru")); }
// В памяти остаются метаданные всей библиотеки для поиска и сортировки.
// Для карточек создаём DOM и обработчики только по мере прокрутки.
const rowBatch = 32;
let rowObserver = null;
// Один открытый ряд на весь список. Перемещаем карточку вместе с кнопкой
// под общей маской, не меняя ширину текста и высоту строки во время жеста.
let openRow = null, swipe = null;
function settleRow(row, open) {
    row.classList.remove("sliding");
    row.classList.toggle("revealed",open);
    row.style.removeProperty("--offset");
    const trash = row.querySelector(".swipe-trash");
    trash.disabled = !open;
    trash.setAttribute("aria-hidden",String(!open));
    openRow = open ? row : null;
}
function closeRow() {
    swipe = null;
    if (openRow) settleRow(openRow,false);
}
function moveRow(event) {
    if (!swipe) return false;
    const touch = event.touches[0];
    const dx = swipe.x-touch.clientX, dy = swipe.y-touch.clientY;
    if (!swipe.dragging) {
        // Выбираем ось один раз. Вертикальный жест остаётся прокруткой
        // или обновлением, даже если палец затем уходит немного вбок.
        if (Math.abs(dx) <= Math.abs(dy)) {
            closeRow();
            return false;
        }
        swipe.dragging = true;
        swipe.row.classList.add("sliding");
        clearPull();
    }
    // Не даём WebView превратить окончание свайпа в нажатие на запись.
    if (event.cancelable) event.preventDefault();
    swipe.offset = Math.max(0, Math.min(swipe.width, (openRow ? swipe.width : 0) + dx));
    swipe.row.style.setProperty("--offset", -swipe.offset+"px");
    return true;
}
function finishSwipe(cancelled) {
    if (swipe?.dragging) {
        // Даже полный свайп только раскрывает действие. При системной
        // отмене возвращаемся к состоянию ряда до начала движения.
        settleRow(swipe.row, cancelled ? openRow === swipe.row : swipe.offset >= swipe.width/2);
    }
    swipe = null;
}
function rowButton(row) {
    const item = el("button","item");
    const meta = [clock(row.duration),displayDate.format(new Date(row.created))];
    if (row.sourceClient) meta.push(row.sourceClient);
    const job = state.localJobs?.[row.id] || state.cloudJobs?.[row.id];
    if (job) meta.push(progressLabel(job));
    else if (row.job) meta.push("В облаке");
    if (row.conflicts?.length) meta.push("Разные версии");
    let indicator = null;
    if (job && !job.queued) {
        indicator=el("span","job-spin",icon("refresh"));
        indicator.setAttribute("aria-label",job.label);
    } else if (row.cloud) {
        indicator=el("span",row.cloudText?"cloud-ready":"cloud-card",icon("cloud"));
        indicator.setAttribute("aria-label",row.cloudText?"Текст в кабинете":"Карточка в кабинете");
    }
    item.append(el("span","item-icon",icon(row.text?"check":"wave")),
        el("span","item-text",el("b",null,row.title),el("small","muted numeric",meta.join(" · "))),
        el("span","tail",indicator,icon("right")));
    const trash = btn("В корзину","swipe-trash",()=>{
        closeRow();
        // Тот же обратимый перенос, что в меню записи.
        native("trash",{id:row.id});
    },"trash",true);
    trash.disabled = true;
    trash.setAttribute("aria-hidden","true");
    const wrapper = el("div","swipe-row",el("div","swipe-strip",item,trash));
    item.addEventListener("click",()=>openRow === wrapper ? closeRow() : go(row.id));
    // Long-press/context menu mirrors the iPhone's list actions.
    item.addEventListener("contextmenu",e=>{ e.preventDefault(); closeRow(); show("item",{row}); });
    return wrapper;
}

function drawRows(list, initial = rowBatch) {
    closeRow();
    rowObserver?.disconnect();
    rowObserver = null;
    const rows = state.rows.filter(r=>!r.deleted && matching(r,query)).sort((a,b)=>b.created-a.created);
    list.replaceChildren();
    let offset = 0;
    function append(count) {
        const batch = rows.slice(offset,offset+count);
        list.append(...batch.map(rowButton));
        offset += batch.length;
        if (offset >= rows.length) return;
        // Последняя карточка служит маркером конца порции. После поиска
        // или смены экрана отложенный вызов старого наблюдателя уже устарел.
        rowObserver = new IntersectionObserver((entries, observer)=>{
            if (observer !== rowObserver || !entries.some(entry=>entry.isIntersecting)) return;
            observer.disconnect();
            rowObserver = null;
            append(rowBatch);
        },{root:main,rootMargin:"0px 0px 400px 0px"});
        rowObserver.observe(list.lastElementChild);
    }
    append(initial);
    if (!rows.length) list.append(el("p","muted","Ничего не найдено"));
}
function home() {
    const content = el("section","stack home",el("h1",null,"Мои записи"));
    if (state.rows.some(r=>!r.deleted)) {
        const rows = el("div","list");
        content.append(search(query,"Поиск по названию",v=>{query=v; drawRows(rows);}),rows);
        // При обновлении состояния на середине списка не сокращаем
        // прокручиваемую область до одной порции и не сбрасываем позицию.
        const loaded = main.scrollTop > 0 ? main.querySelector(".home .list")?.childElementCount : 0;
        drawRows(rows,Math.max(rowBatch,loaded || 0));
    } else {
        content.append(el("div","panel empty",makeWave(),el("h3",null,"Здесь будут ваши записи"),
            el("p","muted",state.ready ? "Запишите разговор или добавьте аудиофайл. Расшифровку можно сделать на телефоне." : "Открываю библиотеку…")));
    }
    if (state.rows.some(r=>r.deleted)) content.append(btn("Недавно удалённые","quiet small-row",()=>show("trash"),"trash"));
    return content;
}
// Ручное обновление не зависит от автосинхронизации. Перехватываем только
// движение вниз от самого верха библиотеки, оставляя обычную прокрутку списку.
let pull = null, syncIndicator = null;
const pullDistance = 72;
function canPull() {
    return state.account && !state.selected && !sheet && !state.work && !hasCloudJobs() && !syncIndicator && main.scrollTop <= 0;
}
function clearPull() {
    pull?.hint.remove();
    pull = null;
}
main.addEventListener("touchstart",event=>{
    clearPull();
    if (event.touches.length !== 1) return finishSwipe(true);
    const touch = event.touches[0];
    const row = event.target.closest(".swipe-row");
    if (row !== openRow) closeRow();
    if (row) swipe = {row, x:touch.clientX, y:touch.clientY, width:row.querySelector(".swipe-trash").offsetWidth};
    if (!canPull() || event.target.closest("input")) return;
    const arrow = icon("refresh");
    const label = el("span",null,"Отпустите, чтобы синхронизировать");
    const content = el("div","refresh-content",arrow,label);
    const hint = el("div","refresh-hint",content);
    pull = {x:touch.clientX,y:touch.clientY,hint,content,arrow,label,ready:false};
},{passive:true});
main.addEventListener("touchmove",event=>{
    if (moveRow(event) || !pull) return;
    if (!canPull() || event.touches.length !== 1) return clearPull();
    const touch = event.touches[0];
    const distance = touch.clientY-pull.y;
    if (distance <= 0 || Math.abs(touch.clientX-pull.x) > distance) return clearPull();
    if (event.cancelable) event.preventDefault();
    pull.ready = distance >= pullDistance;
    if (!pull.hint.isConnected) main.prepend(pull.hint);
    // Раскрываем только зазор в начале списка. Высоту берём по фактическим
    // строкам подсказки, чтобы крупный системный шрифт тоже поместился.
    const fraction = Math.min(1,distance/pullDistance);
    // Скрытая подпись сохраняет высоту, поэтому на пороге обновления
    // не меняется траектория стрелки. До порога подсказка есть в настройках.
    const reveal = Math.min(1, fraction / 0.8);
    const height = pull.content.offsetHeight * reveal;
    pull.hint.style.height = height+"px";
    pull.label.style.visibility = pull.ready ? "visible" : "hidden";
    pull.arrow.style.transform = "rotate("+(fraction*270-270)+"deg) scale("+Math.min(1,fraction*2)+")";
},{passive:false});
main.addEventListener("touchend",()=>{
    finishSwipe(false);
    const ready = pull?.ready && canPull();
    clearPull();
    if (!ready) return;
    // Показываем вращение сразу, ещё до первого ответа Android. Один и тот
    // же узел служит признаком уже отправленного свайпа до окончания работы.
    syncIndicator = el("div","refresh-progress",icon("refresh"));
    syncIndicator.setAttribute("role","progressbar");
    syncIndicator.setAttribute("aria-label","Синхронизация");
    main.prepend(syncIndicator);
    native("sync");
});
main.addEventListener("touchcancel",()=>{ finishSwipe(true); clearPull(); });
function drawBottom(row) {
    const c = state.take;
    if (state.recognizing) {
        bottom.replaceChildren(el("div","row spread",el("b",null,"Распознавание речи…"),call("cancelPhrase",{},"Отменить","quiet")));
    } else if (c) {
        const title = el("div","row spread",el("div","row",el("i","live"),
            el("b",null,c.paused?"Пауза":c.dictation?"Диктовка":"Идёт запись")),
            el("span","timer numeric",clock(c.seconds*1000)));
        const actions = el("div","row",call(c.paused?"resume":"pause",{},c.paused?"Продолжить":"Пауза","secondary fill",c.paused?"play":"pause"),
            call("stop",{},"Стоп","primary active-stop fill","stop"));
        if (c.dictation) actions.append(call("cancelPhrase",{},"Отменить","quiet"));
        bottom.replaceChildren(el("div","panel take",title,makeWave(true),actions));
    } else if (!row) {
        const start = call("record",{},"Начать запись на Android","primary fill","mic");
        start.disabled = !state.ready;
        bottom.replaceChildren(el("div","row",start,btn("Импорт или диктовка","square",()=>show("add"),"plus",true)));
    } else bottom.replaceChildren();
}
let drag = null;
function finishDrag(position = null) {
    if (!drag) return;
    const {id,refresh} = drag;
    drag = null;
    native("seek",{id,position});
    // Во время жеста прогресс фоновой обработки мог обновить карточку.
    // Держим выбранную позицию до ответа MediaPlayer при перерисовке.
    if (refresh) {
        repaint();
        if (position != null) {
            $("seek").value = position;
            $("elapsed").textContent = clock(position);
        }
    }
}
window.addEventListener("blur",()=>finishDrag());
function drawMeters() {
    if (state.take) {
        const node = bottom.querySelector(".timer");
        if (node) node.textContent = clock(state.take.seconds*1000);
        const barsNow = bottom.querySelectorAll(".live-wave i");
        barsNow.forEach((bar,i) => {
            const value = state.take.paused ? 0 : state.take.level;
            bar.style.height = (3 + bars[i]*value*(0.6 + 0.4*Math.abs(Math.sin(i+state.take.seconds*7))))+"px";
        });
    }
    if (state.selected) {
        const p = state.player?.id === state.selected.id ? state.player : null;
        $("transcript")?.showPosition(p?.playing ? p.position : null);
        const slider = $("seek");
        if (slider && !drag) {
            slider.max = p?.duration || state.selected.duration || 1;
            slider.value = p?.position || 0;
        }
        const at = $("elapsed");
        if (at && !drag) at.textContent = clock(p?.position || 0);
        const playing = $("play");
        if (playing) {
            playing.setAttribute("aria-label",p?.playing ? "Пауза" : "Воспроизвести");
            const glyph = p?.playing ? "pause" : "play";
            if (playing.dataset.glyph !== glyph) { playing.replaceChildren(icon(glyph)); playing.dataset.glyph=glyph; }
        }
    }
}

function player(row) {
    const play = btn("Воспроизвести","circle",()=>native("play",{id:row.id}),"play",true);
    play.id = "play";
    const seek = el("input");
    seek.type = "range"; seek.id = "seek"; seek.min = 0; seek.max = row.duration || 1; seek.value = 0;
    seek.setAttribute("aria-label","Позиция в записи");
    const elapsed=el("small","numeric","00:00"); elapsed.id="elapsed";
    // Android получает только начало жеста и итоговую позицию. Пока
    // двигается ползунок, даже пришедший с опозданием тик не меняет превью.
    seek.addEventListener("pointerdown",event=>{
        if (!event.isPrimary || event.button !== 0) return;
        drag = {id:row.id,pointer:event.pointerId};
        native("beginSeek",{id:row.id});
    });
    seek.addEventListener("input",()=>{
        const position = Number(seek.value);
        elapsed.textContent = clock(position);
        // Клавиатура и службы доступности меняют положение без pointerdown.
        // Указатель обрабатываем на отпускании, даже если значение не менялось.
        if (!drag) native("seek",{id:row.id,position});
    });
    function finish(event) {
        if (event.pointerId !== drag?.pointer) return;
        finishDrag(event.type === "pointerup" ? Number(seek.value) : null);
    }
    seek.addEventListener("pointerup",finish);
    seek.addEventListener("pointercancel",finish);
    return el("div","panel player",el("div","row",play,seek),
        el("div","row spread",elapsed,el("small","numeric",clock(row.duration))),
        el("div","row",
            call("exportAudio",{id:row.id,save:true},"Сохранить аудио","secondary fill"),
            call("exportAudio",{id:row.id},"Поделиться аудио","secondary fill")));
}

function hasCloudJobs() { return Object.keys(state.cloudJobs || {}).length > 0; }
function actionPanel(row) {
    const title = row.text ? "Расшифровать заново" : "Расшифровать";
    // Опрос сервера по другой записи не занимает облачную кнопку здесь.
    const localQueue = Object.keys(state.localJobs || {}).length > 0;
    const running = state.localJobs?.[row.id] || state.cloudJobs?.[row.id] || (!localQueue && state.work);
    if (!row.audio && !row.job && !running) return null;
    const details = el("details","panel");
    details.open = !row.text || redo || !!row.job || running?.row===row.id;
    details.addEventListener("toggle",()=>{ redo=details.open; });
    const needsInstall = () => !state.giga || (speakers && !state.models);
    const localLabel = () => needsInstall() ? (state.giga ? "Докачать модели" : "Скачать модели")
        : localQueue && !running ? "В очередь" : "На устройстве";
    const local = btn(localLabel(),"primary fill",()=>{
        const fields = {id:row.id,speakers};
        if (needsInstall()) fields.install = true;
        native("transcribe",fields);
    });
    local.disabled = !!row.preview || !!running || hasCloudJobs() || !row.audio;
    const remote = btn(row.job && !row.readyToStart?"Проверить задание":"В облаке","secondary fill",()=>{
        if (state.account) native("cloud",{id:row.id,speakers});
        else show("settings");
    },"cloud");
    remote.disabled = localQueue || !!running || (!row.audio && !row.job);
    details.append(el("summary",null,title));
    const data = el("div","stack");
    const hint = el("small","muted");
    const describe = () => {
        local.textContent = localLabel();
        hint.hidden = !row.audio || !needsInstall() || !!running;
        hint.textContent = (state.giga ? "Без разделения по говорящим можно начать сразу. " : "") +
            "После загрузки моделей запись расшифруется на телефоне.";
    };
    if (row.audio && !row.job) data.append(check("Разделять по говорящим",speakers,selected=>{
        speakers=selected;
        describe();
    }));
    describe();
    data.append(el("div","row",local,remote),hint);
    // Проверка уже запущенного задания не передаёт новую запись и не списывает минуты.
    // Перед настоящим запуском показываем, что покинет телефон и за что спишут время.
    if ((!row.job || row.readyToStart) && !running) data.append(el("small","muted",
        "«В облаке» отправляет аудио, сведения о записи и словарь на audio2txt.ru. После входа запуск списывает минуты с баланса. На устройстве расшифровка бесплатна."));
    details.append(data);
    return details;
}

function populateCues(root,row,doc) {
    const filter = transcriptQuery.trim().toLocaleLowerCase("ru");
    let count = 0;
    const fragment = document.createDocumentFragment();
    // Индексы исходного документа сохраняются после поиска. Если нужная
    // строка скрыта, не подсвечиваем соседнюю даже при наложении реплик.
    const rows = [];
    for (const [index,{speaker,start,text}] of doc.cues.entries()) {
        const name = doc.speakers[speaker] || "";
        if (filter && !(name+" "+text).toLocaleLowerCase("ru").includes(filter)) continue;
        count++;
        // У всей реплики один таймкод. Без аудио он служит только подписью.
        const stamp = row.audio ? btn(clock(start),"stamp numeric",
            ()=>native("play",{id:row.id,position:start})) : el("span","numeric",clock(start));
        if (row.audio) stamp.title = "Слушать с начала реплики";
        rows[index] = el("div","cue",el("div","row cue-meta",stamp,
            name ? el("b",null,name) : null),el("p",null,text));
        fragment.append(rows[index]);
    }
    if (!count) fragment.append(el("p","muted","Ничего не найдено"));
    root.replaceChildren(fragment);
    // WebView получает время в миллисекундах. На тиках плеера меняем
    // только класс двух строк, не трогая поиск, выделение и прокрутку.
    let current;
    root.showPosition = time => {
        let next;
        if (time != null) {
            for (let i = doc.cues.length - 1; i >= 0; --i) {
                const cue = doc.cues[i];
                if (cue.start <= time && time < cue.end) { next = rows[i]; break; }
            }
        }
        if (current === next) return;
        current?.classList.remove("playing");
        next?.classList.add("playing");
        current = next;
    };
    const p = state.player;
    root.showPosition(p?.id === row.id && p.playing ? p.position : null);
}
function documentPanel(row) {
    if (!row.document) return null;
    const doc = alternative && row.alternative ? row.alternative : row.document;
    const cues = el("div","transcript");
    cues.id = "transcript";
    // Поиск по целой реплике находит фразы на стыке исходных фрагментов.
    populateCues(cues,row,doc);
    const exportBtn = btn("Экспорт","circle",()=>show("export",{row}),"share",true);
    const panel = el("section","stack",el("div","row spread",el("h2",null,"Расшифровка"),exportBtn));
    const disputed = row.conflicts?.includes("document");
    const open = mode => {
        editMode = mode;
        native("openEdit",{id:row.id,alternative});
    };
    panel.append(el("div","options",
        disputed ? btn("Сравнить правки","primary",()=>open("conflict")) :
            btn("Изменить","secondary",()=>open("edit"),"edit"),
        row.versions || row.alternative ? btn("Версии","secondary",()=>open("versions")) : null,
        row.preview && !disputed ? btn("Новая расшифровка","quiet",()=>open("preview")) : null));
    if (row.alternative) {
        const tabs = el("div","segment");
        for (const [label,pick] of [["На Android",false],["Из кабинета",true]]) {
            const tab = btn(label,"",()=>{ alternative=pick; repaint(); });
            tab.setAttribute("aria-pressed",String(pick===alternative));
            tabs.append(tab);
        }
        panel.append(tabs);
    }
    panel.append(search(transcriptQuery,"Поиск в расшифровке",v=>{
        transcriptQuery=v; populateCues(cues,row,doc);
    }),cues);
    return panel;
}
function progressLabel(work) {
    if (!(work.percent >= 0)) return work.label;
    // Объём загрузки идёт после процента. В остальных заданиях без
    // дополнительных сведений сохраняется обычная подпись с процентом.
    const parts = work.label.split(" · ");
    parts.splice(1, 0, work.percent+"%");
    return parts.join(" · ");
}
function progressCard(work) {
    const p = el("progress","progress-bar"); p.max=100;
    if (work.percent >= 0) p.value=work.percent;
    const text = progressLabel(work);
    return el("div","panel",el("small","muted",text),p,
        work.cancel ? call("cancelWork",{ticket:work.ticket},work.cancelLabel ?? "Остановить","quiet small-row") : null);
}
function conflictPanel(row) {
    if (!row.conflicts?.length) return null;
    const descriptions = {title:"название",document:"расшифровка",trashedAt:"перенос в корзину"};
    const items = row.conflicts.map(key=>descriptions[key]).join(", ");
    return el("div","panel",el("h3",null,"Разные версии"),
        el("p",null,"Изменены на нескольких устройствах — "+items+"."),
        row.conflicts.includes("title") ? el("p",null,"В кабинете «"+row.remoteTitle+"»") : null,
        call("resolve",{id:row.id,keepLocal:true},"Оставить с Android"),
        call("resolve",{id:row.id,keepLocal:false},"Взять из кабинета"));
}
function detail(row) {
    const running = state.localJobs?.[row.id] || state.cloudJobs?.[row.id] || state.work;
    return el("section","stack",el("h1","detail-title",row.title),
        el("small","muted numeric",displayDate.format(new Date(row.created))+" · "+clock(row.duration)),
        row.audio ? player(row) : row.cloudAudio ? call("downloadAudio",{id:row.id},"Скачать аудио","secondary","download") : null,
        row.sourceClient ? el("small","muted","Источник – "+({iOS:"iPhone",macOS:"Mac"}[row.sourceClient] || row.sourceClient)) : null,
        !row.text && !row.audio && !row.cloudAudio && row.cloud && !row.job ?
            el("p","muted","Аудио осталось на исходном устройстве. Расшифруйте запись там и синхронизируйте библиотеку.") : null,
        running?.row === row.id ? progressCard(running) : null,
        conflictPanel(row),actionPanel(row),documentPanel(row));
}
function repaint() {
    clearPull();
    closeRow();
    const row = state.selected;
    // Не заменяем шкалу во время жеста даже при обновлении прогресса
    // расшифровки. При выходе из записи отменяем незаконченный жест.
    if (drag) {
        if (row?.id === drag.id && row.audio) {
            drag.refresh = true;
            return;
        }
        // При смене карточки Android уже освободил плеер. Отправлять
        // отмену жеста нельзя, она возобновляет проигрывание после паузы.
        drag = null;
    }
    rowObserver?.disconnect();
    rowObserver = null;
    drawHead(row);
    main.replaceChildren(row ? detail(row) : home());
    // Android снимает work при завершении, отмене или ошибке. Загрузка
    // моделей и синхронизация из настроек сохраняют свои карточки прогресса.
    if (!state.work || row || state.work.row || state.work.modelDownload) syncIndicator = null;
    if (state.work && !state.work.row && sheet?.kind !== "settings") {
        main.prepend(syncIndicator ?? progressCard(state.work));
    }
    drawBottom(row);
    drawMeters();
}

function setting(name,value) { native("setting",{name,value}); }
function selectSetting(label, pairs, selected, onChange) {
    const input = el("select");
    input.setAttribute("aria-label",label);
    for (const [value,text] of pairs) {
        const option = el("option",null,text); option.value=value; input.append(option);
    }
    input.value=selected;
    input.addEventListener("change",()=>onChange(input.value));
    return el("label","row spread",label,input);
}
function link(text,handler,glyph,destructive=false) {
    return btn(text,"list-button"+(destructive?" danger":""),handler,glyph);
}
function group(...nodes) { return el("div","group",...nodes); }

function drawSheet(force = false) {
    if (!sheet) return;
    const {kind,data} = sheet;
    if (!force && !(kind === "keyboard" || kind === "settings" || kind === "trash" || kind === "export")) return;
    let title, content;
    let done = "Готово";
    const close = command => () => { dismiss(); command(); };
    switch (kind) {
        case "keyboard":
            title="Диктовка с клавиатуры";
            content=[
                el("p",null,"Нажмите «Диктовать» в любом обычном поле, произнесите фразу и нажмите «Вставить текст». Звук обрабатывается на телефоне. Диктовка не попадает в записи."),
                group(state.giga ? el("p","check","GigaAM готова") : link("Скачать модели",()=>show("settings"),"download"),
                    state.micAllowed ? el("p","check","Микрофон разрешён") : link("Разрешить микрофон",()=>native("keyboardMic"),"mic")),
                call("keyboardSettings",{},"Включить Audio2TXT в Android","primary"),
                call("keyboardPicker",{},"Выбрать клавиатуру","secondary"),
                el("small",null,"Вернуться к обычной клавиатуре можно кнопкой переключения в нижнем ряду.")];
            break;
        case "settings":
            title="Настройки";
            content=[
                el("h3",null,"На устройстве"),
                group(state.work?.modelDownload ? null : state.models ? el("div","row check",icon("check"),"Модели готовы")
                    : [link(state.giga ? "Докачать модели" : "Скачать локальные модели",()=>native("models"),"download"),
                        state.missingModels?.length ? el("p","muted small-row","Осталось скачать "+state.missingModels.join(", ")) : null,
                        state.giga ? el("small",null,"Диктовка и расшифровка без разделения по говорящим доступны.") : null],
                    state.work ? progressCard(state.work) : null),
                el("h3",null,"Кабинет Audio2TXT"),
                group(state.account ? [
                    el("p","check",state.account),
                    state.balanceTime ? el("p","muted","Доступно для расшифровки в облаке · "+state.balanceTime) : null,
                    link("Открыть кабинет",()=>native("cabinet"),"cloud"),
                    link("Синхронизировать",()=>native("sync"),"refresh"),
                    el("small","muted","Потяните список записей вниз, чтобы синхронизировать данные с личным кабинетом."),
                    check("Автосинхронизация",state.auto,value=>setting("auto",value)),
                    el("small","muted","Синхронизируются тексты, названия, правки, словарь и общие настройки. Аудио остаётся на устройстве. Корзина общая и при ручной синхронизации."),
                    link("Выйти",()=>native("logout"),null,true)
                ] : [link("Войти в Audio2TXT",()=>native("login"),"cloud")]),
                group(link("Словарь",()=>show("dictionary"),"text")),
                group(selectSetting("Оформление",[["system","Системное"],["light","Светлое"],["dark","Тёмное"]],state.theme,
                    value=>setting("theme",value)),
                selectSetting("Размер текста",[["small","Маленький"],["standard","Обычный"],["large","Крупный"]],
                    state.textSize || "standard",value=>setting("textSize",value)),
                check("Разделять по говорящим",state.diarize ?? true,value=>setting("diarize",value)),
                selectSetting("Хранить аудио",[[1,"1 день"],[7,"7 дней"],[30,"30 дней"],[365,"365 дней"],[0,"Всегда"]],
                    state.retention,value=>setting("retention",Number(value)))),
                el("small","muted","Срок отсчитывается после сохранения расшифровки."),
                group(check("Умное оформление",state.smartFormatting ?? true,value=>setting("smartFormatting",value)),
                    (state.smartFormatting ?? true) && !state.editorReady && !state.work?.modelDownload
                        ? [link(state.giga ? "Скачать модель оформления · 118 МБ" : "Скачать модели диктовки",
                            ()=>native("dictationModels"),"download"),
                            state.giga ? el("p","muted small-row","Пока модель не скачана, диктовка работает без оформления.") : null]
                        : null),
                group(check("Отправлять статистику",state.sendUsage ?? true,value=>setting("sendUsage",value))),
                el("small","muted","Считаем активные установки по дням, локальные расшифровки, диктовки и ошибки. Без аудио, текста и идентификаторов."),
                group(link("Политика конфиденциальности",()=>native("privacy"),"text"),
                    link("Удаление аккаунта",()=>show("deleteAccount"),"trash",true))
            ];
            break;
        case "deleteAccount":
            // Запрос доступен и после выхода. Пользователь сам выбирает отправителя
            // и подтверждает отправку в почтовом клиенте. Записи в письмо не попадают.
            title="Удаление аккаунта";
            content=[
                el("p",null,"Чтобы удалить аккаунт Audio2TXT и связанные с ним данные, напишите на info@ravelin-ai.ru с адреса, который использовали при регистрации."),
                el("p","muted","Укажите в письме, что хотите удалить аккаунт, записи и тексты. Не присылайте пароль и коды входа. Для подтверждения запроса с вами могут связаться."),
                el("p","muted","Доступ к кабинету и его записям будет закрыт. Платёжные документы хранятся в течение обязательного срока. Локальные копии на устройствах удаляются отдельно."),
                call("requestDeletion",{},"Подготовить письмо","primary"),
                btn("К настройкам","quiet",()=>show("settings"),"left")];
            break;
        case "dictionary": {
            title="Словарь";
            const editor = (name, label, instructions) => {
                const input = el("textarea","dictionary-input");
                input.value = state[name] || "";
                input.setAttribute("aria-label",label);
                input.setAttribute("autocapitalize","off");
                input.spellcheck = false;
                input.addEventListener("input",()=>setting(name,input.value));
                return [el("h3",null,label),el("small",null,instructions),input];
            };
            content=[editor("dictationSpelling","Точное написание",
                "Заменяет целые слова и фразы без учёта регистра. Пишите по одной замене на строку, например «пул реквест = pull request»."),
                btn("К настройкам","quiet",()=>show("settings"),"left")];
            break;
        }
        case "meeting":
            title="Микрофон и звук приложений";
            content=[
                el("p","","Android запросит разрешение на захват. Audio2TXT сохранит только звук. Микрофон и звук приложений будут записаны отдельно."),
                el("p","muted","Во время звонка микрофон может быть занят, а голоса участников недоступны. Для Zoom и Google Meet надёжнее импортировать запись встречи."),
                btn("Продолжить","primary fill",close(()=>native("meeting")),"mic"),
                btn("Импорт из файлов","quiet fill",close(()=>native("import")),"folder")
            ];
            break;
        case "add":
            title="Добавить";
            content=[group(link("Импорт из файлов",close(()=>native("import")),"folder"),
                link("Микрофон и звук приложений",()=>show("meeting"),"mic"),
                link("Диктовка",close(()=>state.giga?native("record",{dictation:true}):show("settings")),"text"))];
            break;
        case "item": {
            title="Действия с записью";
            const row = state.rows.find(r=>r.id===data.row.id) || data.row;
            const cmd = (name,fields={})=>close(()=>native(name,{id:row.id,...fields}));
            const actions = [link("Переименовать",()=>show("rename",{row}),"edit")];
            if (row.cloud) {
                actions.push(link("Открыть в кабинете",cmd("editor"),"cloud"));
                if (row.cloudAudio && !row.audio) actions.push(link("Скачать аудио",cmd("downloadAudio"),"download"));
            }
            if (state.account) actions.push(link("Синхронизировать",cmd("sync"),"refresh"));
            actions.push(link("В корзину",cmd("trash"),"trash",true));
            content=[group(...actions)];
            break;
        }
        case "rename": {
            title="Переименовать";
            done="Отмена";
            const input=el("input");
            input.value=data.row.title;
            input.setAttribute("aria-label","Название записи");
            const form=el("form","stack",el("label","field",input));
            const save=el("button","primary","Сохранить"); save.type="submit"; form.append(save);
            form.addEventListener("submit",e=>{ e.preventDefault(); if(input.value.trim()) {dismiss(); native("rename",{id:data.row.id,title:input.value});} });
            content=[form];
            setTimeout(()=>{if(sheet?.kind==="rename"){input.focus();input.select();}},80);
            break;
        }
        case "trash": {
            title="Недавно удалённые";
            content=state.rows.filter(r=>r.deleted).map(row=>el("div","panel",el("h3",null,row.title),
                el("small","muted",displayDate.format(new Date(row.deleted))),
                conflictPanel(row),
                el("div","row",call("restore",{id:row.id},"Восстановить"),
                    row.sharedTrash ? null : btn("Удалить","quiet danger",()=>show("erase",{row})))));
            if (!content.length) content=[el("p","muted","Корзина пуста")];
            else content.push(el("small","muted","Записи хранятся здесь 7 дней."));
            break;
        }
        case "erase":
            title="Удалить навсегда?";
            done="Отмена";
            content=[el("p",null,data.row.title),btn("Удалить","secondary danger",
                close(()=>{native("erase",{id:data.row.id}); show("trash");}),"trash")];
            break;
        case "dictation":
            title="Диктовка";
            content=[el("p",null,state.dictation),
                el("div","row",call("copyDictation",{},"Скопировать","primary fill"),
                    call("shareDictation",{},"Поделиться","secondary fill","share"))];
            break;
        case "export": {
            title="Экспорт";
            const fields={id:data.row.id,alternative,format};
            const tabs=el("div","options",...formats.map(value=>{
                const tab=btn(value,"secondary",()=>{format=value;drawSheet(true);});
                tab.setAttribute("aria-pressed",String(value===format));
                return tab;
            }));
            content=[group(check("Имена говорящих",state.speakerExport,value=>setting("speakerExport",value)),
                check("Таймкоды в тексте",state.timeExport,value=>setting("timeExport",value))),
                tabs,call("export",fields,"Поделиться "+format,"primary","share"),
                call("export",{...fields,save:true},"Сохранить файл","secondary","download"),
                call("copy",fields,"Скопировать текст","quiet")];
            break;
        }
    }
    const children=content.flat(Infinity);
    dialog.replaceChildren(el("div","sheet",el("div","grab"),
        el("div","row spread sheet-head",el("h2",null,title),btn(done,"quiet",dismiss)),...children));
    dialog.setAttribute("aria-label",title);
    drawAlert();
}

function drawAlert() {
    // A modal lives above the page in Chromium. Put errors in the modal
    // while it is open so a failed download or sync can be seen immediately.
    dialog.querySelector(".sheet-alert")?.remove();
    alertBox.replaceChildren();
    if (!state.alert) return;
    const toast = el("div","toast",el("p",null,state.alert),
        state.expired ? [btn("Войти","",()=>{native("dismiss");native("login");}),
            call("dismiss",{},"Позже","")] : btn("Закрыть","",()=>native("dismiss"),"close",true));
    if (sheet && dialog.querySelector(".sheet")) {
        const banner = el("div","sheet-alert",toast);
        banner.setAttribute("role","status");
        dialog.querySelector(".sheet-head").after(banner);
    } else alertBox.append(toast);
}

window.updateNative = value => {
    const previous = state;
    state=value;
    if (sheet?.kind === "edit" && (previous.account !== value.account || previous.selected?.id !== value.selected?.id))
        closeEditor();
    // После выхода или смены профиля не оставляем старый словарь и
    // команды открытой записи поверх новой библиотеки.
    if (sheet && previous.account !== value.account && !["settings","keyboard"].includes(sheet.kind)) {
        sheet=null;
        dialog.close();
    }
    document.documentElement.dataset.textSize = value.textSize || "standard";
    document.documentElement.classList.toggle("dark",!!value.dark);
    // Session and library transitions drive structural updates. A metering
    // tick must never steal focus from a search field or drag handle.
    // В открытой записи прогресс соседей не должен пересоздавать поиск
    // или плеер. Обновляем кнопку локального запуска после последней Job.
    const cloudJobs = value.selected ? [hasCloudJobs(),value.cloudJobs?.[value.selected.id]] : value.cloudJobs;
    // Состояния соседей меняют только список. В открытом документе
    // не трогаем курсор и выделение из-за их процентов или очереди.
    const localJobs = value.selected ? [Object.keys(value.localJobs || {}).length>0,value.localJobs?.[value.selected.id]] : value.localJobs;
    const work = value.selected && value.work?.row && value.localJobs?.[value.work.row] &&
        value.work.row!==value.selected.id ? undefined : value.work;
    const slim = JSON.stringify({...value,cloudJobs,localJobs,work,player:undefined,take:value.take && {paused:value.take.paused,dictation:value.take.dictation}});
    if (slim!==last) {
        last=slim;
        if (previous.selected?.id !== state.selected?.id) {
            main.scrollTop=0; redo=false; transcriptQuery="";
            speakers = state.diarize ?? true;
            alternative = !!state.selected?.preferCloud;
        } else {
            if (previous.diarize !== state.diarize) speakers = state.diarize ?? true;
            if (previous.selected?.preferCloud !== state.selected?.preferCloud)
                alternative = !!state.selected?.preferCloud;
        }
        repaint();
        if (!state.dictation) waitingPhrase = false;
        if (state.dictation && !previous.dictation) { waitingPhrase = true; revealPhrase(); }
        else if (!state.dictation && sheet?.kind === "dictation") {
            sheet=null; dialog.close();
        } else drawSheet();
        if (state.alert!==previous.alert || !sheet) drawAlert();
    } else drawMeters();
};
window.updateMeters = metrics => {
    // The full state arrives first when an Activity attaches or a take
    // starts. Meter updates change only numeric displays and the waveform.
    state.take = metrics.take;
    state.player = metrics.player;
    drawMeters();
};
window.nativeBack = () => {
    if (sheet) { dismiss(); return true; }
    if (openRow) { closeRow(); return true; }
    if (state.selected) { go(null); return true; }
    return false;
};
repaint();
native("ready");
