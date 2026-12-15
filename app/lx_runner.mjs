// Deno, no permissions. All external I/O goes through the bounded host protocol.
import {createHash, createCipheriv, randomBytes} from 'node:crypto';
import {Buffer} from 'node:buffer';
const cryptoTools = {
  md5(value) { return createHash('md5').update(value).digest('hex'); },
  randomBytes(size) { return new Uint8Array(randomBytes(size)); },
  aesEncrypt(data, mode, key, iv) {
    if (!/^aes-(128|192|256)-(cbc|ecb)$/i.test(mode)) throw new Error('Unsupported AES mode');
    const cipher = createCipheriv(mode, key, mode.endsWith('ecb') ? null : iv);
    return new Uint8Array(Buffer.concat([cipher.update(data), cipher.final()]));
  },
};
const lines = Deno.stdin.readable.pipeThrough(new TextDecoderStream());
const encoder = new TextEncoder();
const emit = value => Deno.stdout.writeSync(encoder.encode(JSON.stringify(value) + '\n'));
const pending = new Map();
let counter = 0, handler, initialized, input, invoked = false;
const events = {request:'request', inited:'inited', updateAlert:'updateAlert'};
const noop = () => {};
globalThis.console = { log:noop, warn:noop, error:noop, debug:noop, info:noop, time:noop, timeEnd:noop };
const buffer = {
  from(value, enc) {
    if (typeof value !== 'string') return new Uint8Array(value);
    if (enc === 'base64') return Uint8Array.from(atob(value), c => c.charCodeAt(0));
    if (enc === 'hex') return Uint8Array.from(value.match(/../g) || [], c => parseInt(c,16));
    return encoder.encode(value);
  },
  bufToString(value, enc) {
    const bytes = new Uint8Array(value);
    if (enc === 'hex') return Array.from(bytes, b => b.toString(16).padStart(2,'0')).join('');
    if (enc === 'base64') return btoa(Array.from(bytes,b => String.fromCharCode(b)).join(''));
    return new TextDecoder().decode(bytes);
  }
};
async function invoke() {
  if (invoked || !initialized || !handler) return;
  invoked = true;
  const {source,info,quality} = input;
  const cap = initialized.sources?.[source];
  if (!cap || initialized.status === false) return emit({error:'unsupported'});
  const levels = cap.qualitys || cap.qualities || [];
  const type = [quality,'320k','128k',...levels].find(q => levels.includes(q)) || quality;
  try {
    const result = await handler({action:'musicUrl', source, info:{type, musicInfo:info}});
    emit({url: typeof result === 'string' ? result : result?.url || ''});
  } catch { emit({error:'resolve'}); }
}
globalThis.lx = {
  EVENT_NAMES: events, env:'mobile', version:'2.1.0', utils:{buffer,crypto:cryptoTools},
  on(event, cb) { if (event === events.request) handler = cb; queueMicrotask(invoke); },
  send(event, value) { if (event === events.inited) initialized = value; queueMicrotask(invoke); },
  request(url, options, callback) {
    if (typeof options === 'function') { callback = options; options = {}; }
    const id = ++counter;
    pending.set(id, callback);
    emit({id,url,options: options || {}});
    return () => pending.delete(id);
  }
};
function receive(data) {
  if (!input) {
    input = data;
    lx.currentScriptInfo = {name:data.name,rawScript:data.script,version:data.version};
    try { (0,eval)(data.script); } catch { emit({error:'init'}); }
  } else {
    const cb = pending.get(data.id);
    pending.delete(data.id);
    if (cb) cb(data.error ? new Error('request failed') : null, data.response, data.response?.body);
  }
}
let text = '';
for await (const chunk of lines) {
  text += chunk;
  let end;
  while ((end = text.indexOf('\n')) !== -1) {
    const line = text.slice(0,end);
    text = text.slice(end+1);
    receive(JSON.parse(line));
  }
}
