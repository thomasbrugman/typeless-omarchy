// Exercises the arm64 libopuschunk.so the way Typeless 2.5.0's
// chunkSessionWorker.js does: session_create -> set_complexity -> repeated
// session_encode_wav_chunk -> session_destroy, with the exact koffi prototypes.
'use strict';
const koffi = require('koffi');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { execFileSync } = require('node:child_process');

const LIB = process.env.LIB_PATH ||
  path.join(__dirname, '..', '..', 'out', 'libopuschunk', 'build', 'linux', 'arm64', 'libopuschunk.so');
const lib = koffi.load(LIB);

// ---- declarations copied from chunkSessionWorker.js ----
const create = lib.func('libopuschunk_session_create', 'void*', ['int', 'int', 'int', 'int']);
const setComplexity = lib.func('libopuschunk_session_set_complexity', 'int', ['void*', 'int']);
const encodeChunk = lib.func('libopuschunk_session_encode_wav_chunk', 'int',
  ['void*', 'void*', 'uint64', 'void*', 'uint64', koffi.out(koffi.pointer('uint64'))]);
const destroy = lib.func('libopuschunk_session_destroy', 'void', ['void*']);
const estimate = lib.func('libopuschunk_estimate_output_size', 'uint64', ['uint64', 'int']);
const version = lib.func('libopuschunk_version', 'str', []);

const have = (bin) => { try { execFileSync('sh', ['-c', 'command -v ' + bin], { stdio: 'ignore' }); return true; } catch { return false; } };
let failures = 0;
const check = (cond, msg) => { console.log((cond ? 'PASS ' : 'FAIL ') + msg); if (!cond) failures++; };

function makeWav(seconds, rate, channels, freq) {
  const frames = Math.round(seconds * rate);
  const bytes = frames * channels * 2;
  const b = Buffer.alloc(44 + bytes);
  b.write('RIFF', 0); b.writeUInt32LE(36 + bytes, 4); b.write('WAVE', 8);
  b.write('fmt ', 12); b.writeUInt32LE(16, 16); b.writeUInt16LE(1, 20); b.writeUInt16LE(channels, 22);
  b.writeUInt32LE(rate, 24); b.writeUInt32LE(rate * channels * 2, 28);
  b.writeUInt16LE(channels * 2, 32); b.writeUInt16LE(16, 34);
  b.write('data', 36); b.writeUInt32LE(bytes, 40);
  for (let i = 0; i < frames; i++) {
    const v = Math.round(Math.sin(2 * Math.PI * freq * i / rate) * 12000);
    for (let c = 0; c < channels; c++) b.writeInt16LE(v, 44 + (i * channels + c) * 2);
  }
  return b;
}

function encode(session, wav, capacity) {
  const cap = capacity ?? Math.max(8192, Number(estimate(BigInt(wav.length), 32000)));
  const out = Buffer.alloc(cap);
  const outSize = [BigInt(0)];
  const rc = encodeChunk(session, wav, BigInt(wav.length), out, BigInt(out.length), outSize);
  return { rc, out: out.subarray(0, Number(outSize[0])), size: Number(outSize[0]) };
}

function validateOgg(label, ogg, expectRate, expectChannels) {
  check(ogg.subarray(0, 4).toString() === 'OggS', `${label}: starts with OggS`);
  check(ogg.includes('OpusHead'), `${label}: contains OpusHead`);
  check(ogg.includes('OpusTags'), `${label}: contains OpusTags`);
  check(ogg.includes('typeless-libopus/home'), `${label}: vendor is typeless-libopus/home`);
  const head = ogg.indexOf('OpusHead');
  check(ogg.readUInt8(head + 9) === expectChannels && ogg.readUInt32LE(head + 12) === expectRate,
    `${label}: OpusHead channels=${expectChannels} input_rate=${expectRate}`);
  if (!have('ffprobe')) return;
  const tmp = path.join(os.tmpdir(), `opuschunk-test-${process.pid}-${label.replace(/[^a-z0-9]/gi, '_')}.ogg`);
  fs.writeFileSync(tmp, ogg);
  try {
    const j = JSON.parse(execFileSync('ffprobe',
      ['-v', 'error', '-show_streams', '-show_format', '-of', 'json', tmp]).toString());
    const s = j.streams[0];
    check(j.format.format_name === 'ogg' && s.codec_name === 'opus' && s.channels === expectChannels,
      `${label}: ffprobe sees ogg/opus ch=${expectChannels} (got ${j.format.format_name}/${s.codec_name}/${s.channels})`);
  } finally {
    fs.rmSync(tmp, { force: true });
  }
}

console.log('lib:', LIB);
console.log('version:', version());
check(version() === 'libopuschunk 1.0.0', 'libopuschunk_version = libopuschunk 1.0.0');

// ---- estimate_output_size matches the x64 formula ----
check(Number(estimate(BigInt(44 + 32000), 32000)) === 8192 + 6000,
  `estimate 1 s 16 kHz PCM @ 32 kbps = ${Number(estimate(BigInt(44 + 32000), 32000))} (want 14192)`);
check(Number(estimate(BigInt(10), 32000)) === 8192 + 120,
  `estimate short WAV clamps to 20 ms = ${Number(estimate(BigInt(10), 32000))} (want 8312)`);
check(Number(estimate(BigInt(44 + 48000 * 4), 0)) === 8192 + 18000,
  `estimate bitrate<=0 uses 2000 B/s = ${Number(estimate(BigInt(44 + 48000 * 4), 0))} (want 26192)`);

// ---- argument validation ----
check(create(0, 1, 32000, 1) === null, 'create rejects sample_rate=0');
check(create(16000, 0, 32000, 1) === null, 'create rejects channels=0');
check(create(16000, 1, 0, 1) === null, 'create rejects bitrate=0');
check(create(96000 * 100, 1, 32000, 1) === null, 'create rejects absurd sample_rate');

// ---- single 2 s chunk, like the app's first chunk ----
{
  const session = create(16000, 1, 32000, 1);
  check(session !== null, 'create(16000, 1, 32000, 1)');
  check(setComplexity(session, 9) === 0, 'set_complexity(9) -> 0');
  check(setComplexity(session, 11) === -1, 'set_complexity(11) -> -1');
  check(setComplexity(null, 9) === -1, 'set_complexity(NULL) -> -1');

  const wav = makeWav(2, 16000, 1, 440);
  const r = encode(session, wav);
  console.log(`single chunk: rc=${r.rc} outputSize=${r.size}`);
  check(r.rc === 0 && r.size > 0, 'single chunk encode returns 0');
  validateOgg('single', r.out, 16000, 1);
  if (have('ffmpeg')) {
    const tmp = path.join(os.tmpdir(), `opuschunk-dec-${process.pid}.ogg`);
    fs.writeFileSync(tmp, r.out);
    try {
      const pcm = execFileSync('ffmpeg',
        ['-v', 'error', '-i', tmp, '-f', 's16le', '-ac', '1', '-ar', '16000', '-'], { maxBuffer: 1 << 26 });
      const n = pcm.length / 2;
      let s1 = 0, s2 = 0, energy = 0;
      const k = 2 * Math.cos(2 * Math.PI * 440 / 16000);
      const a = Math.floor(n / 4), b = Math.floor(3 * n / 4);
      for (let i = a; i < b; i++) {
        const x = pcm.readInt16LE(i * 2);
        const s0 = x + k * s1 - s2; s2 = s1; s1 = s0; energy += x * x;
      }
      const p440 = (s1 * s1 + s2 * s2 - k * s1 * s2) / (b - a);
      check(n > 31000 && n < 33000 && 2 * p440 / energy > 0.9,
        `single chunk decodes to a 440 Hz tone (${n} samples, share=${(2 * p440 / energy).toFixed(3)})`);
    } finally {
      fs.rmSync(tmp, { force: true });
    }
  }
  destroy(session);
}

// ---- several chunks, including one shorter than a 10 ms frame ----
{
  const session = create(16000, 1, 32000, 1);
  const wav = makeWav(1, 16000, 1, 440);
  const outputs = [];
  const sizes = [123, 3200, 123, 6400, 16000, 1498]; // 123/123/1498 are not multiples of 20 bytes
  let pos = 44;
  for (let ci = 0; ci < sizes.length; ci++) {
    const end = Math.min(wav.length, pos + sizes[ci]);
    if (end <= pos) break;
    const len = end - pos;
    const chunk = Buffer.concat([wav.subarray(0, 44), wav.subarray(pos, end)]);
    chunk.writeUInt32LE(len, 40);
    pos = end;
    const r = encode(session, chunk);
    check(r.rc === 0, `multi chunk #${ci + 1} (${len} B) -> 0`);
    if (r.rc === 0) outputs.push(r.out);
  }
  if (pos < wav.length) {
    const chunk = Buffer.concat([wav.subarray(0, 44), wav.subarray(pos)]);
    chunk.writeUInt32LE(wav.length - pos, 40);
    const r = encode(session, chunk);
    check(r.rc === 0, 'multi chunk final -> 0');
    if (r.rc === 0) outputs.push(r.out);
  }
  check(outputs.length > 2, `multi chunk produced ${outputs.length} Ogg blobs`);
  check(outputs.every((o) => o.subarray(0, 4).toString() === 'OggS'), 'every chunk starts with OggS');
  if (have('ffmpeg')) {
    let total = 0;
    for (let i = 0; i < outputs.length; i++) {
      const tmp = path.join(os.tmpdir(), `opuschunk-multi-${process.pid}-${i}.ogg`);
      fs.writeFileSync(tmp, outputs[i]);
      try {
        const pcm = execFileSync('ffmpeg',
          ['-v', 'error', '-i', tmp, '-f', 's16le', '-ac', '1', '-ar', '16000', '-'],
          { maxBuffer: 1 << 26, stdio: ['ignore', 'pipe', 'ignore'] });
        total += pcm.length / 2;
      } catch {
        // A chunk shorter than one 10 ms frame only carries the Ogg headers;
        // the x64 muxer produces the same header-only stream.
      } finally {
        fs.rmSync(tmp, { force: true });
      }
    }
    check(total > 15000 && total < 17000, `multi chunk decodes to ~1 s (${total} samples)`);
  }
  destroy(session);
}

// ---- 48 kHz stereo ----
{
  const session = create(48000, 2, 32000, 1);
  check(session !== null, 'create(48000, 2, 32000, 1)');
  const wav = makeWav(0.5, 48000, 2, 440);
  const r = encode(session, wav);
  check(r.rc === 0, '48 kHz stereo encode returns 0');
  validateOgg('stereo', r.out, 48000, 2);
  destroy(session);
}

// ---- failure paths and session invalidation ----
{
  const session = create(16000, 1, 32000, 1);
  const wav = makeWav(0.5, 16000, 1, 440);
  const tooSmall = encode(session, wav, 10);
  check(tooSmall.rc === -4, `tiny output buffer -> -4 (got ${tooSmall.rc})`);
  check(encode(session, wav).rc === -7, 'session invalidated after -4 (-7)');

  const bad = create(16000, 1, 32000, 1);
  const badWav = Buffer.from(wav);
  badWav.write('NOPE', 0);
  const badHeader = encode(bad, badWav);
  check(badHeader.rc === -3, `bad RIFF header -> -3 (got ${badHeader.rc})`);
  check(encode(bad, wav).rc === -7, 'session invalidated after -3 (-7)');

  const mismatch = create(16000, 1, 32000, 1);
  const stereoWav = makeWav(0.1, 16000, 2, 440);
  check(encode(mismatch, stereoWav).rc === -3, 'channel mismatch -> -3');
  destroy(bad);
  destroy(mismatch);
}
destroy(null);

console.log(failures ? `${failures} FAILURE(S)` : 'ALL PASS');
process.exit(failures ? 1 : 0);
