// Собирает переносимый WAV для импорта на другом устройстве. Первый
// источник – микрофон. Положительное смещение означает его поздний старт.
// FFmpeg читает пути напрямую без shell, вывод пишется один раз по блокам.
import {spawn} from "node:child_process";
import {open, unlink} from "node:fs/promises";
import {meetingHeader} from "./portable-engine/meeting-wav.mjs";

const [mic, system, destination, delay = "0"] = process.argv.slice(2);
if (!destination || !Number.isFinite(Number(delay))) {
  throw Error("node pack-meeting.mjs microphone.caf system.caf meeting.wav [micDelayMs]");
}
const shift = Math.round(Number(delay) * 16);
// Читаем потоки по отдельности. Короткий канал дополняем нулями
// до конца более длинного без обрезки последних реплик.
const output = await open(destination, "wx");
try {
  const streams = [mic, system].map((file, i) => {
    const samples = Math.max(0, i ? -shift : shift);
    const filter = "aformat=sample_fmts=s16:sample_rates=16000:channel_layouts=mono," +
      "adelay=" + samples + "S:all=1";
    const child = spawn("ffmpeg", ["-v", "error", "-nostdin", "-i", file, "-map", "0:a:0",
      "-af", filter, "-t", "21601", "-f", "s16le", "pipe:1"], {stdio: ["ignore", "pipe", "inherit"]});
    const status = new Promise(resolve => {
      child.on("error", () => resolve(false));
      child.on("close", code => resolve(code === 0));
    });
    return {child, status, chunks: child.stdout[Symbol.asyncIterator](), data: Buffer.alloc(0), done: false};
  });
  let frames = 0;
  try {
    await output.writeFile(meetingHeader(0));
    for (;;) {
      for (const stream of streams) {
        while (!stream.done && stream.data.length < 65536) {
          const {value, done} = await stream.chunks.next();
          stream.done = done;
          if (!done) stream.data = Buffer.concat([stream.data, value]);
        }
      }
      const count = Math.min(32768, Math.max(...streams.map(s => s.data.length / 2)));
      if (!count) break;
      frames += count;
      if (frames > 21600 * 16000) throw Error("Запись длится больше 6 часов.");
      const buffer = Buffer.alloc(count * 4);
      for (const [i, stream] of streams.entries()) {
        for (let j = 0; j < Math.min(count, stream.data.length / 2); j++) {
          buffer.writeInt16LE(stream.data.readInt16LE(j * 2), j * 4 + i * 2);
        }
        stream.data = stream.data.subarray(count * 2);
      }
      await output.writeFile(buffer);
    }
    if (!(await Promise.all(streams.map(s => s.status))).every(Boolean) || !frames) {
      throw Error("FFmpeg не смог прочитать дорожки.");
    }
    await output.write(meetingHeader(frames), 0, 60, 0);
  } finally {
    for (const s of streams) if (s.child.exitCode == null) s.child.kill();
  }
} catch (error) {
  await unlink(destination);
  throw error;
} finally {
  await output.close();
}
