// Exercises checkAccessibilityPermission against private session buses:
//   org.a11y.Bus reports an address   -> 1 (reachable)
//   org.a11y.Bus reports no address   -> 0 (no desktop bus)
//   session bus without org.a11y.Bus  -> 0 (no desktop bus)
//   no session bus at all             -> 0 (transient error, no previous value)
const { spawn, spawnSync } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const LIB = path.resolve(__dirname, '../../out/util-helper/build/linux/arm64/libUtilHelper.so');
const FIXTURE = path.join(__dirname, 'fake-a11y-bus.py');

if (process.argv[2] === '--probe') {
  const koffi = require('koffi');
  const lib = koffi.load(LIB);
  const a11y = lib.func('checkAccessibilityPermission', 'int', []);
  process.stdout.write(String(a11y()));
  process.exit(0);
}

function startBus() {
  const r = spawnSync('dbus-daemon', [`--config-file=${busConf}`, '--fork', '--print-address=1',
                                       '--print-pid=1'], { encoding: 'utf8' });
  if (r.status !== 0) throw new Error(`dbus-daemon failed: ${r.stderr}`);
  const [address, pid] = r.stdout.trim().split('\n');
  return { address, pid: Number(pid) };
}

function startFakeA11yBus(address, reportedAddress) {
  const proc = spawn('python3', [FIXTURE, reportedAddress], {
    env: { ...process.env, DBUS_SESSION_BUS_ADDRESS: address },
    stdio: ['ignore', 'pipe', 'inherit'],
  });
  return new Promise((resolve, reject) => {
    let out = '';
    proc.stdout.on('data', (d) => {
      out += d;
      if (out.includes('ready')) resolve(proc);
    });
    proc.on('exit', (code) => reject(new Error(`fake org.a11y.Bus exited early (${code})`)));
  });
}

function probe(env) {
  return Number(spawnSync(process.execPath, [__filename, '--probe'], { env, encoding: 'utf8' }).stdout);
}

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'uh-a11y-'));
const noBusDir = path.join(tmp, 'runtime');
fs.mkdirSync(noBusDir);
const emptyServiceDir = path.join(tmp, 'services');
fs.mkdirSync(emptyServiceDir);
const busConf = path.join(tmp, 'session.conf');
fs.writeFileSync(busConf, `<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:tmpdir=/tmp</listen>
  <servicedir>${emptyServiceDir}</servicedir>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
`);

let failures = 0;
const check = (name, got, want) => {
  const ok = got === want;
  console.log(`${ok ? 'PASS' : 'FAIL'} ${name}: got ${got}, want ${want}`);
  if (!ok) failures++;
};

(async () => {
  const bus = startBus();
  const busEnv = { ...process.env, DBUS_SESSION_BUS_ADDRESS: bus.address, XDG_RUNTIME_DIR: tmp };
  try {
    let fake = await startFakeA11yBus(bus.address, 'unix:path=/tmp/typeless-fake-a11y-bus');
    check('org.a11y.Bus reports an address', probe(busEnv), 1);
    fake.kill();
    await new Promise((r) => fake.on('exit', r));

    check('session bus without org.a11y.Bus', probe(busEnv), 0);

    fake = await startFakeA11yBus(bus.address, '');
    check('org.a11y.Bus reports an empty address', probe(busEnv), 0);
    fake.kill();
    await new Promise((r) => fake.on('exit', r));

    const env = { ...process.env, XDG_RUNTIME_DIR: noBusDir };
    delete env.DBUS_SESSION_BUS_ADDRESS;
    check('no session bus', probe(env), 0);
  } finally {
    process.kill(bus.pid, 'SIGTERM');
    fs.rmSync(tmp, { recursive: true, force: true });
  }
  console.log(failures ? `${failures} FAILURE(S)` : 'ALL PASS');
  process.exit(failures ? 1 : 0);
})().catch((e) => { console.error(e); process.exit(2); });
