"use strict";

// Один набор программ на все длины. m – число строк (кадров), n – ширина,
// k – внутренняя размерность. Параметры отдельного запуска записываются
// в собственный участок буфера. GPU не ждёт JS между слоями модели.
const gigaKernels = `
struct Params {
  m: u32, n: u32, k: u32, mode: u32,
  scale: f32, zero: f32, stride: u32, width: u32,
}
@group(0) @binding(0) var<uniform> p: Params;
@group(0) @binding(1) var<storage,read> a: array<f32>;
@group(0) @binding(2) var<storage,read> b: array<f32>;
@group(0) @binding(3) var<storage,read> c: array<f32>;
@group(0) @binding(4) var<storage,read> d: array<f32>;
@group(0) @binding(5) var<storage,read> w: array<u32>;
@group(0) @binding(6) var<storage,read_write> y: array<f32>;
fn sigmoid(x:f32) -> f32 { return 1.0 / (1.0 + exp(-x)); }

// Спектр GigaAM, 16 кГц. Для каждой полосы берём окно Hann из 400
// отсчётов с шагом 160. На границах отражаем звук как knf при snip_edges=false.
// Косинусы и синусы с множителем окна уже лежат в таблице b.
@compute @workgroup_size(128)
fn spectrum(@builtin(global_invocation_id) id:vec3u) {
  let i=id.x;
  if(i>=p.m*200u){return;}
  let row=i/200u;
  let base=i%200u*800u;
  var value=vec2f(0);
  for(var t=0u;t<400u;t++) {
    let src=i32(row*160u+t)-120;
    let reflected=select(src,-src-1,src<0);
    let index=select(reflected,2*i32(p.n)-1-reflected,reflected>=i32(p.n));
    value+=a[u32(index)]*vec2f(b[base+t*2u],b[base+t*2u+1u]);
  }
  y[i]=dot(value,value);
}
@compute @workgroup_size(128)
fn mel(@builtin(global_invocation_id) id:vec3u) {
  let i=id.x;
  if(i>=p.m*64u){return;}
  let src=i/64u*200u;
  let base=i%64u*200u;
  var value=0.0;
  for(var t=0u;t<200u;t++){value+=a[src+t]*b[base+t];}
  y[i]=log(max(value,1.1920928955078125e-7));
}

// Свёртки входного блока, NHWC. Первое ядро и ConvNeXt смотрят на
// предыдущие два кадра. Оба шага по 2 используют симметричное дополнение
// по времени и не дополняют частотную ось.
@compute @workgroup_size(128)
fn conv(@builtin(global_invocation_id) id:vec3u) {
  let i = id.x;
  if (i >= p.m*p.width*p.n) {return;}
  let ch = i%p.n;
  let x = (i/p.n)%p.width;
  let t = i/(p.n*p.width);
  let depth = p.mode == 2u;
  let channels = select(p.k,1u,depth);
  var sum = c[ch];
  for (var dy=0u;dy<3u;dy++) {
    let row = t*p.stride + dy - (3u-p.stride);
    if (row >= u32(p.scale)) { continue; }
    for (var dx=0u;dx<3u;dx++) {
      let col = x*p.stride + dx - (2u-p.stride);
      if (col >= u32(p.zero)) {continue;}
      let base = (row*u32(p.zero)+col)*p.k;
      for (var h=0u;h<channels;h++) {
        sum += a[base+select(h,ch,depth)] * b[(ch*channels+h)*9u+dy*3u+dx];
      }
    }
  }
  y[i] = select(sum*sigmoid(sum),sum,depth);
}

// Свёртки хранят каналы подряд, линейный слой GigaAM ожидает
// для каждого канала все 15 частот. Заодно добавляем остаточную связь.
@compute @workgroup_size(128)
fn flattenEmbed(@builtin(global_invocation_id) id:vec3u) {
  let i=id.x;
  if (i<p.m*960u) {
    let src = i/960u*960u + i%15u*64u + i%960u/15u;
    y[i]=a[src]+b[src];
  }
}

// Веса GigaAM хранятся по четыре 8-битных коэффициента в слове.
// Считаем плитку 32x32 и распаковываем её прямо в памяти рабочей группы.
// Полная копия весов float32 потребовала бы почти гигабайт.
var<workgroup> tileA: array<vec4f,64>;
var<workgroup> tileB: array<vec4f,64>;
@compute @workgroup_size(8,8)
fn linear(@builtin(local_invocation_id) l:vec3u,@builtin(workgroup_id) group:vec3u) {
  let row=group.y*32u+l.y*4u;
  let col=group.x*32u+l.x*4u;
  let thread=l.y*8u+l.x;
  var s0=vec4f(0); var s1=vec4f(0); var s2=vec4f(0); var s3=vec4f(0);
  for (var k=0u;k<p.k;k+=8u) {
    let start=min(group.y*32u+thread/2u,p.m-1u)*p.k+k+(thread%2u)*4u;
    tileA[thread]=vec4f(a[start],a[start+1u],a[start+2u],a[start+3u]);
    let packed=w[((k+l.y)*p.n+col)/4u];
    tileB[thread]=vec4f((vec4u(packed)>>vec4u(0,8,16,24))&vec4u(255))-vec4f(p.zero);
    workgroupBarrier();
    for(var j=0u;j<8u;j++) {
      let v=tileB[j*8u+l.x];
      let u=l.y*8u+j/4u;
      s0+=v*tileA[u][j%4u]; s1+=v*tileA[u+2u][j%4u];
      s2+=v*tileA[u+4u][j%4u]; s3+=v*tileA[u+6u][j%4u];
    }
    workgroupBarrier();
  }
  for (var r=0u;r<4u;r++) {
    if (row+r>=p.m) {break;}
    var sum=select(select(s0,s1,r==1u),select(s2,s3,r==3u),r>=2u);
    for (var j=0u;j<4u;j++) {
      let idx=(row+r)*p.n+col+j;
      var value=sum[j]*p.scale;
      if ((p.mode & 1u)!=0u) {value+=b[col+j];}
      if ((p.mode & 2u)!=0u) {value*=sigmoid(value);}
      if ((p.mode & 4u)!=0u) {value+=c[idx];}
      y[idx]=value;
    }
  }
}

@compute @workgroup_size(128)
fn blend(@builtin(global_invocation_id) id:vec3u) {
  let i=id.x;
  if(i<p.m*p.n){y[i]=a[i]*p.scale+b[i]*p.zero;}
}

var<workgroup> scratch:array<f32,64>;
fn reduce(value:f32, lane:u32, biggest:bool)->f32 {
  scratch[lane]=value;
  workgroupBarrier();
  for (var stride=32u;stride>0u;stride/=2u) {
    if(lane<stride) {
      let v=scratch[lane];let other=scratch[lane+stride];
      scratch[lane]=select(v+other,max(v,other),biggest);
    }
    workgroupBarrier();
  }
  let result=scratch[0];
  workgroupBarrier();
  return result;
}

@compute @workgroup_size(64)
fn norm(@builtin(local_invocation_index) lane:u32,@builtin(workgroup_id) group:vec3u) {
  let t=group.x;
  var sum=0.0;
  for (var j=lane;j<p.n;j+=64u) {
    let i=t*p.n+j;
    var v=a[i];
    if (p.mode==1u){v=mix(b[i],v,0.25);}
    sum+=v*v;
  }
  let gain=p.scale*inverseSqrt(reduce(sum,lane,false)/f32(p.n)+p.zero);
  for (var j=lane;j<p.n;j+=64u) {
    let i=t*p.n+j;
    var v=a[i];
    if (p.mode==1u){v=mix(b[i],v,0.25);}
    if (p.mode==2u) {y[j*p.m+t]=v*gain;}
    else {y[i]=v*gain*c[j];}
  }
}

// Вращаем пары Q и K по таблицам RoPE исходной модели. Размер головы
// равен 32 как в группах из 12 голов, так и в средней группе из 16.
@compute @workgroup_size(128)
fn rope(@builtin(global_invocation_id) id:vec3u) {
  let i=id.x*2u;
  if(i>=p.m*p.n){return;}
  let j=i/p.n*16u+(i%32u)/2u;
  y[i]=a[i]*b[j]-a[i+1u]*c[j];
  y[i+1u]=a[i]*c[j]+a[i+1u]*b[j];
}

// Одна группа на запрос одной головы. Паддинг последнего кадра не
// участвует в softmax. Нормируем по всем действительным ключам блока.
@compute @workgroup_size(64)
fn attention(@builtin(local_invocation_index) lane:u32,@builtin(workgroup_id) group:vec3u) {
  let q=group.x*p.n+group.y*32u;
  let base=(group.y*p.m+group.x)*p.m;
  var peak=-1e30;
  var scores:array<f32,9>;
  for (var t=lane;t<p.m;t+=64u) {
    let key=t*p.n+p.n/2u+group.y*32u;
    var s=0.0;
    for(var k=0u;k<32u;k++){s+=a[q+k]*a[key+k];}
    s*=0.1767766953;
    scores[t/64u]=s;
    peak=max(peak,s);
  }
  let top=reduce(peak,lane,true);
  var denom=0.0;
  for(var t=lane;t<p.m;t+=64u) {
    let v=exp(scores[t/64u]-top);
    scores[t/64u]=v;
    denom+=v;
  }
  let total=reduce(denom,lane,false);
  for(var t=lane;t<p.m;t+=64u) {y[base+t]=scores[t/64u]/total;}
}
@compute @workgroup_size(128)
fn values(@builtin(global_invocation_id) id:vec3u) {
  let i=id.x;
  if(i<p.m*p.n) {y[i]=a[i/p.n*p.n*3u+i%p.n]*sigmoid(a[i/p.n*p.n*3u+i%p.n+p.n]);}
}
@compute @workgroup_size(128)
fn weighted(@builtin(global_invocation_id) id:vec3u) {
  let i=id.x;
  if(i>=p.m*p.n){return;}
  let j=i%p.n;
  let start=(j/32u*p.m+i/p.n)*p.m;
  var sum=0.0;
  for(var t=0u;t<p.m;t++){sum+=a[start+t]*b[t*p.n+j];}
  y[i]=sum*sigmoid(c[i/p.n*p.n*3u+2u*p.n+j]);
}

// Дополнительная ветка крайних блоков GigaAM. Сначала считаем
// среднее один раз на канал, затем свёртку с окном из пяти кадров.
@compute @workgroup_size(128)
fn mean(@builtin(global_invocation_id) id:vec3u) {
  let j=id.x;
  if(j>=p.n){return;}
  var sum=0.0;
  for(var t=0u;t<p.m;t++) {sum+=a[t*2u*p.n+j];}
  y[j]=sum/f32(p.m)*b[j];
}
@compute @workgroup_size(128)
fn gated(@builtin(global_invocation_id) id:vec3u) {
  let i=id.x;
  if(i>=p.m*p.n){return;}
  let j=i%p.n;
  var sum=c[j]+d[j];
  for(var k=0u;k<5u;k++) {
    let t=i/p.n+k-2u;
    if(t<p.m){sum+=a[t*p.n*2u+j]*b[j*5u+k];}
  }
  let v=sum*sigmoid(a[i/p.n*p.n*2u+p.n+j]);
  y[i]=v*sigmoid(v);
}
`;
