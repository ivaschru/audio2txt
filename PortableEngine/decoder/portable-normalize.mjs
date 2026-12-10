// Both hosts use the same FFmpeg executable and arguments. Only the local
// input reader and the output sink depend on whether this runs in a browser.
export function normalize(core, input, write) {
  const fs = core.FS;
  fs.mkdir("/source");
  // WORKERFS stores a reference to the source and seeks with bounded reads.
  // Mounting by name works with the native browser File and Node's disk adapter.
  fs.mount(fs.filesystems.WORKERFS, {blobs: [{name:"recording", data: input}]}, "/source");
  // Raw PCM needs no size header or seek on output. A device writes the
  // bytes to disk as they arrive, without growing an Emscripten memory file.
  const dev = fs.makedev(65, 0);
  fs.registerDevice(dev, {
    open(stream) { stream.seekable = false; },
    write(_stream, bytes, offset, length) {
      write(bytes.subarray(offset, offset + length));
      return length;
    },
  });
  fs.mkdev("/dev/normalized", 0o222, dev);
  try {
    const status = core.exec(
      "-hide_banner", "-loglevel", "error", "-protocol_whitelist", "file",
      "-format_whitelist", "aac,aiff,caf,flac,matroska,webm,mov,mp3,ogg,wav",
      "-threads", "1", "-i", "/source/recording", "-map", "0:a:0", "-vn",
      // The extra second lets the caller distinguish a file over the limit
      // from one that ends exactly at six hours.
      "-t", "21601", "-ac", "1", "-ar", "16000", "-c:a", "pcm_s16le", "-f", "s16le", "/dev/normalized",
    );
    if (status !== 0) throw new Error("Normalization exit " + status);
  } finally {
    fs.unmount("/source");
    fs.unlink("/dev/normalized");
    fs.rmdir("/source");
    core.reset();
  }
}
