"use strict";
importScripts("./giga-graph.js", "./giga-kernels.js");

// Создаём устройство в том же worker, где обрабатывается звук. Клавиатура
// не передаёт его в основной процесс приложения. Браузеры без WebGPU
// продолжают использовать локальный распознаватель WebAssembly.
async function gigaDevice() {
  const adapter = await navigator.gpu?.requestAdapter();
  if (!adapter) return null;
  const device = await adapter.requestDevice();
  try {
    const types = ["uniform", ...Array(5).fill("read-only-storage"), "storage"];
    const layout = device.createBindGroupLayout({entries: types.map((type, binding) =>
      ({binding, visibility: GPUShaderStage.COMPUTE, buffer: {type}}))});
    const pipelineLayout = device.createPipelineLayout({bindGroupLayouts: [layout]});
    const module = device.createShaderModule({code: gigaKernels});
    const entries = ["spectrum","mel","conv","flattenEmbed","linear","blend","norm","rope","attention","values","weighted","mean","gated"];
    const pipelines = {};
    await Promise.all(entries.map(async entryPoint => {
      pipelines[entryPoint] = await device.createComputePipelineAsync({
        layout: pipelineLayout, compute: {module, entryPoint}
      });
    }));
    return {device, layout, pipelines};
  } catch (error) {
    device.destroy();
    throw error;
  }
}

function gigaEncoder({device, layout, pipelines}, graph) {
  function upload(data) {
    const buffer = device.createBuffer({size: data.byteLength, usage: GPUBufferUsage.STORAGE,
      mappedAtCreation: true});
    new Uint8Array(buffer.getMappedRange()).set(new Uint8Array(data.buffer, data.byteOffset, data.byteLength));
    buffer.unmap();
    return buffer;
  }
  const dummy = upload(new Float32Array(1));
  const matrices = graph.matrices.map(({k,n,scale,zero,bytes}) =>
    ({k,n,scale,zero,w:upload(bytes)}));
  const get = key => upload(graph.get(key));
  const embed = "encoder.encoder_embed.";
  const stem = ["conv1","conv2","conv3","convnext.depthwise_conv"].map((name, i) =>
    [get(embed + name + ".weight"), get(i === 3 ? "onnx::Add_6576" : embed + name + ".bias")]);
  const pointwise = [1,2].map(i => get(embed + "convnext.pointwise_conv" + i + ".bias"));
  const bias = get(embed + "out.bias");
  const rope = ["cos","sin"].map(s => upload(graph.expand("encoder.encoder.rope_bank.tables.ed32_S10000_b10000." + s)));
  const outputScale = graph.scalar("encoder.encoder.out_norm.scale");
  const epsilon = graph.scalar("onnx::Add_6940");
  const groups = [4,11,4].map((count, group) => {
    const prefix = "encoder.encoder.encoders." + group + ".";
    const layers = Array.from({length:count}, (_, index) => {
      const path = prefix + "layers." + index + ".";
      const read = key => get(path + key);
      const params = {
        ff: [read("feed_forward1.in_proj.bias"),read("feed_forward1.out_proj.bias")],
        pre: read("self_attn.in_norm.weight"), qk: read("self_attn.qk_in_proj.bias"),
        vg: read("self_attn.vg_in_proj.bias"), out: read("self_attn.out_proj.bias"),
        norm: read("norm.weight")
      };
      if (group !== 1) {
        params.conv = [read("conv_module.in_proj.bias"),read("conv_module.weighted_mean.weights"),
          upload(graph.expand(path+"conv_module.depthwise_conv.weight")),read("conv_module.depthwise_conv.bias"),
          read("conv_module.out_proj.bias")];
        params.ff2 = [read("feed_forward2.in_proj.bias"),read("feed_forward2.out_proj.bias")];
      }
      return params;
    });
    return {layers, scale:graph.scalar(prefix+"input_scale")};
  });
  graph.release();
  // Один и тот же спектральный базис нужен для всех фраз. Веса
  // треугольных фильтров задаются в шкале mel от 0 до 8000 Гц.
  const basis = new Float32Array(200*400*2);
  const bands = new Float32Array(64*200);
  for (let bin=0;bin<200;bin++) {
    const position = 65*Math.log1p(bin*40/700)/Math.log1p(8000/700);
    for(let j=0;j<64;j++) bands[j*200+bin]=Math.max(0,1-Math.abs(position-j-1));
    for(let t=0;t<400;t++) {
      const phase = 2*Math.PI*t/400;
      const window = 0.5-0.5*Math.cos(phase);
      const index = (bin*400+t)*2;
      basis[index]=Math.cos(phase*bin)*window;
      basis[index+1]=Math.sin(phase*bin)*window;
    }
  }
  const fourier = upload(basis), bank = upload(bands);

  // Каждый вызов – один штатный блок transcribe (до 22 секунд).
  // Временные буферы переиспользуются внутри одного командного буфера.
  // После чтения результата оставляем только веса для следующей фразы.
  async function run(samples, trace) {
    const frames = Math.floor((samples.length+80)/160);
    const steps = Math.ceil(frames/4);
    // В attention каждый из 64 потоков хранит до девяти оценок.
    // Если PCM-движок увеличит размер блока, не обрезаем его молча.
    if (steps > 64 * 9) throw Error("Блок превышает окно attention");
    const paired = Math.ceil(steps/2);
    const work = [], free = [], copies = [];
    const parameters = new ArrayBuffer(512 * 256);
    const u = new Uint32Array(parameters), f = new Float32Array(parameters);
    const params = device.createBuffer({size:parameters.byteLength,usage:GPUBufferUsage.UNIFORM|GPUBufferUsage.COPY_DST});
    work.push(params);
    let mat = 0, coeff = 0, cursor = 0;
    const encoder = device.createCommandEncoder();
    let pass = encoder.beginComputePass();
    function buffer(count) {
      const bytes = count*4;
      const i = free.findIndex(b => b.size >= bytes);
      if (i >= 0) return free.splice(i,1)[0];
      const b = device.createBuffer({size:bytes, usage:GPUBufferUsage.STORAGE|GPUBufferUsage.COPY_SRC|GPUBufferUsage.COPY_DST});
      work.push(b);
      return b;
    }
    function dispatch(name, args, inputs, count, x=Math.ceil(count/128), z=1) {
      const dest = buffer(count);
      const offset = cursor * 64;
      u.set(args.slice(0,4),offset);
      f.set(args.slice(4,6),offset+4);
      u.set(args.slice(6),offset+6);
      const entries = [{binding:0,resource:{buffer:params,offset:cursor++*256,size:32}}];
      for (let i=0;i<5;i++) entries.push({binding:i+1,resource:{buffer:inputs[i] || dummy}});
      entries.push({binding:6,resource:{buffer:dest}});
      pass.setPipeline(pipelines[name]);
      pass.setBindGroup(0,device.createBindGroup({layout,entries}));
      pass.dispatchWorkgroups(x,z);
      return dest;
    }
    function copy(src, count, label) {
      const dest=device.createBuffer({size:count*4,usage:GPUBufferUsage.COPY_DST|GPUBufferUsage.MAP_READ});
      work.push(dest);
      pass.end();
      encoder.copyBufferToBuffer(src,0,dest,0,count*4);
      copies.push({dest,label});
      pass=encoder.beginComputePass();
    }
    // Матрицы перечислены в порядке исполнения графа. К линейному слою
    // сразу прибавляем смещение, вход остаточной связи или применяем SiLU.
    function linear(a, m, bias, skip, silu=false) {
      const {k,n,scale,zero,w}=matrices[mat++];
      const mode=(bias?1:0)|(silu?2:0)|(skip?4:0);
      return dispatch("linear",[m,n,k,mode,scale,zero],[a,bias,skip,null,w],m*n, n/32,Math.ceil(m/32));
    }
    function ff(a, m, pair) {
      const hidden = linear(a,m,pair[0],null,true);
      const out = linear(hidden,m,pair[1],a);
      free.push(hidden);
      return out;
    }
    function norm(a,m,n,weight,skip) {
      return dispatch("norm",[m,n,0,skip?1:0,1,1e-6],[a,skip,weight],m*n,m);
    }
    function blend(a,b,m,n,k,l) {
      return dispatch("blend",[m,n,0,0,k,l],[a,b],m*n);
    }
    device.pushErrorScope("validation");
    device.pushErrorScope("out-of-memory");
    try {
      const pcm = upload(samples);
      work.push(pcm);
      const power = dispatch("spectrum",[frames,samples.length],[pcm,fourier],frames*200);
      const input = dispatch("mel",[frames],[power,bank],frames*64);
      free.push(power);
      if (trace) copy(input,frames*64,"features");
      function conv(a,i,rows,width,k,n,stride,outWidth) {
        const m = Math.ceil(rows/stride);
        return dispatch("conv",[m,n,k,i===3?2:0,rows,width,stride,outWidth],[a,...stem[i]],m*n*outWidth);
      }
      const first = conv(input,0,frames,64,1,16,1,64);
      const second = conv(first,1,frames,64,16,32,2,31);
      free.push(first);
      const third = conv(second,2,Math.ceil(frames/2),31,32,64,2,15);
      free.push(second);
      const depth = conv(third,3,steps,15,64,64,1,15);
      const point = linear(depth,steps*15,pointwise[0],null,true);
      free.push(depth);
      const next = linear(point,steps*15,pointwise[1]);
      free.push(point);
      const flat = dispatch("flattenEmbed",[steps],[next,third],steps*960);
      free.push(next,third);
      let x = linear(flat,steps,bias);
      free.push(flat);
      if (trace) copy(x,steps*768,"stem");

      // В средней группе соседние кадры склеены попарно. Если их число
      // нечётное, дополняем только последнюю пару и снимаем дополнение
      // сразу после выхода из группы. Действительные кадры не обрезаются.
      for (let group=0;group<3;group++) {
        const {layers,scale}=groups[group];
        const m = group===1 ? paired : steps;
        const n = group===1 ? 1024 : 768;
        if (group===1 && steps%2) {
          const padded=buffer(paired*1536);
          pass.end();
          encoder.copyBufferToBuffer(x,0,padded,0,steps*768*4);
          encoder.clearBuffer(padded,steps*768*4,768*4);
          pass=encoder.beginComputePass();
          free.push(x);
          x=padded;
        }
        const projection=linear(x,m);
        let sum=blend(projection,projection,m,n,graph.mix[coeff++],0);
        let state=blend(projection,projection,m,n,scale,0);
        free.push(projection);
        for(const layer of layers) {
          const dense=ff(state,m,layer.ff);
          const normalized=norm(state,m,n,layer.pre);
          const qk=linear(normalized,m,layer.qk);
          free.push(normalized);
          const vg=linear(dense,m,layer.vg);
          const rot=dispatch("rope",[m,n],[qk,...rope],m*n,Math.ceil(m*n/256));
          free.push(qk);
          const scores=dispatch("attention",[m,n],[rot],m*m*(n/64),m,n/64);
          free.push(rot);
          const v=dispatch("values",[m,n/2],[vg],m*n/2);
          const att=dispatch("weighted",[m,n/2],[scores,v,vg],m*n/2);
          free.push(scores,v,vg);
          let out=linear(att,m,layer.out,dense);
          free.push(att,dense);
          if(layer.conv) {
            const [inBias,meanWeight,filter,filterBias,outBias]=layer.conv;
            const gates=linear(out,m,inBias);
            const average=dispatch("mean",[m,n],[gates,meanWeight],n);
            const activated=dispatch("gated",[m,n],[gates,filter,filterBias,average],m*n);
            free.push(gates,average);
            const residual=linear(activated,m,outBias,out);
            free.push(activated,out);
            out=ff(residual,m,layer.ff2);
            free.push(residual);
          }
          const result=norm(out,m,n,layer.norm,state);
          free.push(state,out);
          const accumulated=blend(sum,result,m,n,1,graph.mix[coeff++]);
          free.push(sum);
          state=result;
          sum=accumulated;
        }
        const projected=linear(sum,m,null,x);
        free.push(x,state,sum);
        x=projected;
        if (trace) copy(x,steps*768,"group"+group);
      }
      const output=dispatch("norm",[steps,768,0,2,outputScale,epsilon],[x],steps*768,steps);
      copy(output,steps*768,"encoded");
      pass.end();
      device.queue.writeBuffer(params,0,parameters,0,cursor*256);
      device.queue.submit([encoder.finish()]);
      let result;
      for(const {dest,label} of copies) {
        await dest.mapAsync(GPUMapMode.READ);
        result=new Float32Array(dest.getMappedRange().slice(0));
        dest.unmap();
        if(trace) trace(label,result);
      }
      if (!result.every(Number.isFinite) || !result.some(v => v !== 0)) throw Error("Некорректный результат GPU");
      return result;
    } finally {
      for(const b of work) b.destroy();
      const memory=await device.popErrorScope();
      const validation=await device.popErrorScope();
      if(memory || validation) throw Error((memory || validation).message);
    }
  }
  return {run, encoded:graph.encoded};
}
