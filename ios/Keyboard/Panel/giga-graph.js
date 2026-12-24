"use strict";

// Описание слоёв уже входит в подписанный пакет iOS. Берём из него
// смещения в encoder.int8.onnx и параметры квантизации, не храним
// второй набор весов и не привязываемся к адресам тензоров вручную.
// Формат ниже ограничен ModelProto именно этой версии GigaAM v4.
function gigaGraph(graphBytes, weights) {
  const utf = new TextDecoder();
  function* fields(bytes) {
    let i = 0;
    function integer() {
      let value = 0, factor = 1;
      while (i < bytes.length) {
        const byte = bytes[i++];
        value += (byte & 127) * factor;
        if (byte < 128) return value;
        factor *= 128;
      }
      throw Error("Обрыв описания GigaAM");
    }
    while (i < bytes.length) {
      const start = i, tag = integer();
      let value;
      switch (tag & 7) {
        case 0: value = integer(); break;
        case 2: {
          const size = integer();
          value = bytes.subarray(i, i + size);
          i += size;
          break;
        }
        case 1: i += 8; break;
        case 5: value = bytes.subarray(i, i + 4); i += 4; break;
        default: throw Error("Формат ONNX");
      }
      yield [tag >> 3, value, bytes.subarray(start, i)];
    }
  }
  const tensors = new Map(), matrices = [], mix = [];
  const metadata = [], signature = [];
  let graph;
  for (const [id, value, field] of fields(graphBytes)) {
    if (id === 7) graph = value;
    else metadata.push(field);
  }
  // У внешних данных произвольное выравнивание. Перед чтением Float32
  // выравниваем небольшие векторы. Большие матрицы остаются в uint8.
  for (const [id, tensor, field] of fields(graph)) {
    if ([2, 11, 12].includes(id)) signature.push(field);
    if (id !== 5) continue;
    let name, type, bytes;
    const external = {}, dims = [];
    for (const [key, value] of fields(tensor)) {
      if (key === 1) dims.push(value);
      if (key === 2) type = value;
      if (key === 4) bytes = value;
      if (key === 5) bytes = typeof value === "number" ? Uint8Array.of(value) : value;
      if (key === 8) name = utf.decode(value);
      if (key === 9) bytes = value;
      if (key === 13) {
        const entry = [...fields(value)].map(f => utf.decode(f[1]));
        external[entry[0]] = Number(entry[1]);
      }
    }
    if (!bytes && external.length) bytes = weights.subarray(external.offset, external.offset + external.length);
    if (!bytes || (type !== 1 && type !== 2)) continue;
    if (type === 1) bytes = new Float32Array(bytes.slice().buffer);
    tensors.set(name, {bytes, dims});
  }
  const get = name => tensors.get(name).bytes;
  const scalar = name => get(name)[0];
  for (const [id, node] of fields(graph)) {
    if (id !== 1) continue;
    let op, output;
    const inputs = [];
    for (const [key, value] of fields(node)) {
      if (key === 1) inputs.push(utf.decode(value));
      if (key === 2) output = utf.decode(value);
      if (key === 4) op = utf.decode(value);
    }
    if (op === "Identity") tensors.set(output, tensors.get(inputs[0]));
    if (op === "WeightOnlyLinear") {
      const [, w, scale, zero] = inputs;
      const [k, n] = tensors.get(w).dims;
      matrices.push({k, n, bytes: get(w), scale: scalar(scale), zero: scalar(zero)});
    }
    if (op === "Mul" && inputs[0].startsWith("onnx::Mul_")) mix.push(scalar(inputs[0]));
  }
  function expand(prefix) {
    const scale = scalar(prefix + "_scale"), zero = scalar(prefix + "_zero_point");
    return Float32Array.from(get(prefix + "_quantized"), v => scale * (v - zero));
  }

  // Sherpa по-прежнему отвечает за RNN-T, декодирование и сборку слов.
  // Вход его декодера – уже вычисленный на GPU массив [1,768,T].
  // Временный ONNX содержит только эти два результата, без исполняемых
  // узлов. Сохраняем исходные имена входов, выходов и метаданные модели.
  function join(parts) {
    const bytes = new Uint8Array(parts.reduce((s, p) => s + p.length, 0));
    let offset = 0;
    for (const part of parts) { bytes.set(part, offset); offset += part.length; }
    return bytes;
  }
  function number(n) {
    const bytes = [];
    while (n >= 128) { bytes.push((n & 127) | 128); n >>>= 7; }
    bytes.push(n);
    return bytes;
  }
  function message(key, data) {
    return join([[key * 8 + 2], number(data.length), data]);
  }
  function constant(name, dim, type, raw) {
    return message(5, join([dim.flatMap(d => [8, ...number(d)]), [16, type],
      message(8, new TextEncoder().encode(name)), message(9, raw)]));
  }
  function encoded(data) {
    const steps = data.length / 768;
    const length = new Uint8Array(8);
    new DataView(length.buffer).setUint32(0, steps, true);
    const body = join([...signature, constant("encoded", [1, 768, steps], 1,
      new Uint8Array(data.buffer, data.byteOffset, data.byteLength)), constant("encoded_len", [1], 7, length)]);
    return join([...metadata, message(7, body)]);
  }
  if (matrices.length !== 136 || mix.length !== 22) throw Error("Другая версия энкодера GigaAM");
  return {matrices, mix, get, scalar, expand, encoded, release() { tensors.clear(); matrices.length = 0; }};
}
