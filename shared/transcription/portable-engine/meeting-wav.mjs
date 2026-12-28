// У обычного стерео каналы могут быть левым и правым ухом одного
// слушателя. Разделяем только явно размеченный PCM WAV. Служебный RIFF
// chunk стоит перед data, поэтому проигрыватели могут его пропустить.
// При импорте не полагаемся на имя: мобильные клиенты меняют его.
export function meetingHeader(frames) {
  const bytes = new Uint8Array(60);
  const view = new DataView(bytes.buffer);
  const text = (offset, s) => bytes.set(new TextEncoder().encode(s), offset);
  const u32 = (offset, x) => view.setUint32(offset, x, true);
  const u16 = (offset, x) => view.setUint16(offset, x, true);
  text(0, "RIFF"); u32(4, frames * 4 + 52); text(8, "WAVEfmt ");
  u32(16, 16); u16(20, 1); u16(22, 2); u32(24, 16000);
  u32(28, 64000); u16(32, 4); u16(34, 16);
  text(36, "a2tx"); u32(40, 8); text(44, "mic+sys1data"); u32(56, frames * 4);
  return bytes;
}

export async function isMeeting(file) {
  const bytes = new Uint8Array(await file.slice(0, 60).arrayBuffer());
  if (bytes.length < 60 || new DataView(bytes.buffer).getUint32(36) !== 0x61327478) return false;
  const frames = (file.size - 60) / 4;
  const header = meetingHeader(frames);
  if (!Number.isInteger(frames) || !header.every((b, i) => b === bytes[i])) {
    throw Error("Повреждён WAV с дорожками встречи.");
  }
  if (!frames) throw Error("В записи нет звука.");
  if (frames > 21600 * 16000) throw Error("Запись длится больше 6 часов.");
  return true;
}

// Блоки кратны размеру кадра. Синхронный приёмник пишет на диск, а для
// старых WebView сам сохраняет копию. Два полных PCM в память не загружаем.
export async function splitMeeting(file, writeMic, writeSystem) {
  const block = 1024 * 1024;
  for (let p = 60; p < file.size; p += block) {
    const input = new Int16Array(await file.slice(p, p + block).arrayBuffer());
    const mic = new Int16Array(input.length / 2), system = new Int16Array(mic.length);
    for (let i = 0; i < mic.length; i++) {
      mic[i] = input[2 * i];
      system[i] = input[2 * i + 1];
    }
    // В браузере асинхронная запись должна успеть сбросить блок
    // до выделения следующего. Мобильные воркеры пишут синхронно.
    await writeMic(new Uint8Array(mic.buffer));
    await writeSystem(new Uint8Array(system.buffer));
  }
}
