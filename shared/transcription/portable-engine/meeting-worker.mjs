import {mergeMeeting} from "./meeting.mjs";

// Корреляция длинной записи не должна блокировать интерфейс, отмену
// или обслуживание запросов нативного моста.
self.onmessage = async ({data}) => {
  try {
    const document = await mergeMeeting(data.microphone, data.system, data.speakers,
      (loaded, total) => self.postMessage({type: "progress", loaded, total}));
    self.postMessage({type: "result", document});
  } catch (error) {
    self.postMessage({type: "error", message: error.message});
  }
};
