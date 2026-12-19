"use strict";
// Снимок передаётся по запросу один раз. Прогресс моделей, синхронизация
// и таймер плеера не перерисовывают редактор под курсором.
let editMode = "edit";
const cleanPhrase = text => text.trim().replace(/\s+/gu," ");
function editStamp(ms) {
    const n = value => String(Math.floor(value)).padStart(2,"0");
    return n(ms/3600000)+":"+n(ms/60000%60)+":"+n(ms/1000%60)+"."+String(ms%1000).padStart(3,"0");
}
function editTime(text) {
    const m = /^(?:(\d{1,3}):)?(\d{1,2}):(\d{1,2})(?:[.,](\d{1,3}))?$/.exec(text.trim());
    if (!m || +m[2]>=60 || +m[3]>=60) return NaN;
    return (((+m[1]||0)*60 + +m[2])*60 + +m[3])*1000 + +(m[4]||"").padEnd(3,"0");
}
window.openEdit = source => {
    if (source.id !== state.selected?.id) return;
    sheet = {kind:"edit",data:{source,mode:source.conflict ? "conflict" : editMode,
        draft:source.current,undo:[],query:"",scroll:0,selected:new Set()}};
    dialog.classList.add("editor");
    drawEditor();
    if (!dialog.open) dialog.showModal();
};
function closeEditor() {
    native("closeEdit",{number:sheet.data.source.number});
    dialog.classList.remove("editor");
    sheet=null;
    dialog.close();
    queueMicrotask(revealPhrase);
    drawAlert();
}
function leaveEditor() {
    const d = sheet.data;
    if (d.pending) return;
    if (d.mode==="cue") return drawEditor("edit");
    if (d.mode==="edit" && d.undo.length) return drawEditor("discard");
    if (d.mode==="discard") return drawEditor("edit");
    if (!["edit","versions","conflict"].includes(d.mode)) return drawEditor("versions");
    closeEditor();
}
window.editResult = (number,ok) => {
    if (sheet?.kind!=="edit" || sheet.data.source.number!==number) return;
    if (ok) { alternative=false; closeEditor(); repaint(); }
    else sheet.data.pending=false;
};
function saveEdition(keep=false) {
    const d=sheet.data;
    if (d.pending) return;
    d.pending=true;
    native("saveEdit",{number:d.source.number,mode:d.mode,keep,selected:[...d.selected],
        document:d.mode==="edit" ? d.draft : undefined});
}
function cueSummary(doc,cue) {
    const name=doc.speakers[cue.speaker] || "";
    return [el("small","muted numeric",editStamp(cue.start)+(name ? " · "+name : "")),el("p",null,cue.text)];
}

function drawEditor(mode=sheet.data.mode) {
    const d=sheet.data, {source,draft}=d;
    d.mode=mode;
    const versions={preview:"Новая расшифровка",original:"Исходная расшифровка",
        previous:"Предыдущая версия",other:source.otherTitle,conflict:"Сравнить правки"};
    const titles={edit:"Правка расшифровки",cue:"Реплика "+(d.index+1),versions:"Версии",
        discard:"Выйти без сохранения?",...versions};
    const title=titles[mode], body=el("div","stack");
    const head=el("div","row spread sheet-head",btn("Назад","quiet",leaveEditor,"left"),
        el("h3",null,title));
    if (mode==="edit") {
        const save=btn("Сохранить","quiet",()=>saveEdition());
        save.disabled=!d.undo.length;
        head.append(save);
        const list=el("div","edit-list");
        function populate() {
            const term=d.query.trim().toLocaleLowerCase("ru"), nodes=[];
            draft.cues.forEach((cue,i)=>{
                const name=draft.speakers[cue.speaker] || "";
                if (!(name+" "+cue.text).toLocaleLowerCase("ru").includes(term)) return;
                const line=btn("","edit-line",()=>{
                    d.index=i;
                    d.scroll=dialog.scrollTop;
                    drawEditor("cue");
                });
                line.append(...cueSummary(draft,cue));
                nodes.push(line);
            });
            list.replaceChildren(...(nodes.length ? nodes : [el("p","muted","Ничего не найдено")]));
        }
        populate();
        body.append(search(d.query,"Текст или говорящий",value=>{ d.query=value; populate(); }));
        if (d.undo.length) body.append(btn("Отменить правку","quiet",()=>{
            d.draft=d.undo.pop(); drawEditor();
        }));
        body.append(list);
    } else if (mode==="discard") {
        body.append(btn("Продолжить правку","primary",()=>drawEditor("edit")),
            btn("Выйти без сохранения","quiet danger",closeEditor));
    } else if (mode==="cue") {
        editCue(d,head,body);
    } else if (mode==="versions") {
        for (const [key,label] of Object.entries(versions)) {
            if (source[key]) body.append(btn(label,"secondary",()=>drawEditor(key)));
        }
    } else if (mode==="conflict" && source.disputed?.length) {
        body.append(el("p","muted","Выберите, какие реплики взять из кабинета. Остальные останутся с телефона."));
        for (const i of source.disputed) {
            body.append(el("div","panel",el("b",null,"На Android"),cueSummary(source.current,source.current.cues[i]),
                el("b",null,"В кабинете"),cueSummary(source.conflict,source.conflict.cues[i]),
                check("Взять из кабинета",d.selected.has(i),on=>on?d.selected.add(i):d.selected.delete(i))));
        }
        body.append(btn("Сохранить выбор","primary",()=>saveEdition()));
    } else {
        const other=source[mode], current=source.current;
        const tabs=el("div","segment"), pane=el("div","edit-list");
        function pick(doc) {
            [...tabs.children].forEach((tab,i)=>tab.setAttribute("aria-pressed",String((doc===other)===(i===1))));
            pane.replaceChildren(...doc.cues.map(cue=>el("div","edit-line",cueSummary(doc,cue))));
        }
        tabs.append(btn("Сейчас","",()=>pick(current)),
            btn(mode==="conflict"?"В кабинете":"Для сравнения","",()=>pick(other)));
        pick(other);
        body.append(tabs,btn(mode==="conflict"?"Взять из кабинета":"Использовать эту версию","primary",()=>saveEdition()));
        if (mode==="conflict" || mode==="preview")
            body.append(btn("Оставить текущую","secondary",()=>saveEdition(true)));
        body.append(pane);
    }
    dialog.setAttribute("aria-label",title);
    dialog.replaceChildren(el("div","sheet",head,body));
    dialog.scrollTop=mode==="edit"?d.scroll:0;
    drawAlert();
}

function editCue(d,head,body) {
    const {index:i,draft:doc}=d, row=doc.cues[i];
    const field=(tag,label,value)=>{
        const input=el(tag,"editor-control");
        input.setAttribute("aria-label",label);
        input.value=value;
        body.append(el("label","edit-field",label,input));
        return input;
    };
    const text=field("textarea","Текст реплики",row.text);
    text.rows=5;
    const actions=el("div","options",btn("Разделить у курсора","secondary",()=>apply("split")));
    if (i+1<doc.cues.length) actions.append(btn("Объединить со следующей","secondary",()=>apply("join")));
    body.append(actions);
    const speaker=field("select","Говорящий","");
    speaker.add(new Option("Без метки",""));
    for (const [id,label] of Object.entries(doc.speakers)) speaker.add(new Option(label,id));
    speaker.add(new Option("Новый говорящий","+"));
    speaker.value=row.speaker || "";
    const name=field("input","Имя","");
    const merge=field("select","Объединить говорящего с…","");
    speaker.onchange=()=>{
        name.value=doc.speakers[speaker.value] || "";
        name.parentElement.hidden=!speaker.value;
        merge.replaceChildren(new Option("Не объединять",""));
        for (const [id,label] of Object.entries(doc.speakers))
            if (id!==speaker.value) merge.add(new Option(label,id));
        merge.parentElement.hidden=!speaker.value || speaker.value==="+" || merge.length<2;
    };
    speaker.onchange();
    body.append(el("small",null,"Выбор относится к одной реплике. Имя и объединение меняются во всей записи."));
    const from=field("input","Начало",editStamp(row.start)), to=field("input","Конец",editStamp(row.end));
    const error=el("p","danger");
    error.setAttribute("role","alert");
    body.prepend(error);
    const fail=message=>{ error.textContent=message; error.scrollIntoView({block:"center"}); };
    head.append(btn("Готово","quiet",()=>apply("change")));
    function apply(action) {
        const speakers={...doc.speakers}, cues=doc.cues.slice();
        const start=editTime(from.value), end=editTime(to.value);
        if (!cleanPhrase(text.value)) return fail("Введите текст реплики.");
        // У старых импортов длительность округлялась. Не меняем их интервалы
        // при правке текста. Перекрытия разных голосов допустимы.
        if ((start!==row.start || end!==row.end) && !(start>=(cues[i-1]?.start ?? 0) &&
            start<=(cues[i+1]?.start ?? d.source.duration) && start<end && end<=d.source.duration))
            return fail("Проверьте порядок реплик и время в пределах записи. Формат ЧЧ:ММ:СС.мс.");
        let id=speaker.value || null;
        if (id) {
            const value=cleanPhrase(name.value);
            if (!value || Array.from(value).length>100) return fail("Введите имя длиной от 1 до 100 символов.");
            if (id==="+") {
                if (Object.keys(speakers).length>=40) return fail("В записи уже 40 говорящих.");
                id=Array.from(crypto.getRandomValues(new Uint8Array(12)),n=>n.toString(16).padStart(2,"0")).join("");
            }
            speakers[id]=value;
        }
        const cue={start,end,text:cleanPhrase(text.value),speaker:id};
        cues[i]=cue;
        if (action==="split") {
            if (cues.length>=20000) return fail("В расшифровке уже 20 000 реплик.");
            const pos=text.selectionStart, left=text.value.slice(0,pos), right=text.value.slice(pos);
            if (!left.trim() || !right.trim() || /[\uD800-\uDBFF]$/.test(left)) return fail("Поставьте курсор внутри реплики.");
            // В документе нет времени отдельных слов. Как на iPhone,
            // оцениваем его по длине текста, сохраняя порядок наложений.
            const cut=Math.min(start+Math.round((end-start)*Array.from(left).length/Array.from(text.value).length),
                cues[i+1]?.start ?? end);
            if (cut<=start || cut>=end) return fail("Для разделения уточните время реплики.");
            cues.splice(i,1,{...cue,end:cut,text:cleanPhrase(left)},{...cue,start:cut,text:cleanPhrase(right)});
        } else if (action==="join") {
            const next=cues.splice(i+1,1)[0];
            cue.end=Math.max(end,next.end);
            cue.text=cleanPhrase(cue.text+" "+next.text);
        }
        if (merge.value) {
            delete speakers[id];
            cues.forEach((c,j)=>{ if (c.speaker===id) cues[j]={...c,speaker:merge.value}; });
        }
        d.undo.push(doc);
        d.draft={speakers,cues};
        drawEditor("edit");
    }
}
