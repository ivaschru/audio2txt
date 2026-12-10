const fs = require('node:fs');

// All paths compare the same normalized source. Handle RIFF metadata and
// read only the windows requested by the worker so long fixtures stay useful.
function openPCM16(filename) {
  const file = fs.openSync(filename, 'r');
  const readAt = (offset, size) => {
    const buffer = Buffer.allocUnsafe(size);
    let consumed = 0;
    while (consumed < size) {
      const count = fs.readSync(file, buffer, consumed, size - consumed, offset + consumed);
      if (!count) throw new Error('Truncated WAV data');
      consumed += count;
    }
    return buffer;
  };
  try {
    const header = readAt(0, 12);
    if (header.toString('ascii', 0, 4) !== 'RIFF' || header.toString('ascii', 8) !== 'WAVE') {
      throw new Error('Expected RIFF/WAVE fixture');
    }
    const end = Math.min(fs.fstatSync(file).size, header.readUInt32LE(4) + 8);
    let normalized = false;
    for (let offset = 12; offset + 8 <= end;) {
      const chunk = readAt(offset, 8);
      const name = chunk.toString('ascii', 0, 4);
      const size = chunk.readUInt32LE(4);
      const dataOffset = offset + 8;
      if (dataOffset + size > end) throw new Error('Truncated WAV chunk');
      if (name === 'fmt ' && size >= 16) {
        const format = readAt(dataOffset, 16);
        normalized = format.readUInt16LE(0) === 1 && format.readUInt16LE(2) === 1
          && format.readUInt32LE(4) === 16000 && format.readUInt16LE(14) === 16;
      }
      if (name === 'data' && normalized && size % 2 === 0) {
        return {
          size,
          read(start, endSample) {
            const bytes = readAt(dataOffset + start * 2, (endSample - start) * 2);
            const samples = new Float32Array(bytes.length / 2);
            for (let i = 0; i < samples.length; i++) samples[i] = bytes.readInt16LE(i * 2) / 32768;
            return samples;
          },
          close: () => fs.closeSync(file),
        };
      }
      offset = dataOffset + size + size % 2;
    }
    throw new Error('Expected mono signed PCM16 at 16 kHz');
  } catch (error) {
    fs.closeSync(file);
    throw error;
  }
}

module.exports = {openPCM16};
