'use strict';

const assert = require('node:assert/strict');
const { spawn } = require('node:child_process');
const { once } = require('node:events');
const path = require('node:path');
const { setTimeout: delay } = require('node:timers/promises');
const WebSocket = require('ws');

const HUB_PORT = process.env.B01_TEST_HUB_PORT || '8104';
const VISITOR_PORT = process.env.B01_TEST_VISITOR_PORT || '8105';
const AUTH_PORT = process.env.B01_TEST_AUTH_PORT || '8106';

const HUB_HTTP = `http://127.0.0.1:${HUB_PORT}`;
const HUB_WS = `ws://127.0.0.1:${HUB_PORT}/ws`;
const VISITOR_HTTP = `http://127.0.0.1:${VISITOR_PORT}`;
const AUTH_HTTP = `http://127.0.0.1:${AUTH_PORT}`;

async function waitForHttp(url) {
  for (let i = 0; i < 40; i += 1) {
    try {
      const res = await fetch(url);
      if (res.ok) return;
    } catch (_) { /* not ready yet */ }
    await delay(100);
  }
  throw new Error(`Timeout waiting for ${url}`);
}

class DeviceClient {
  constructor(seatId) {
    this.seatId = seatId;
    this.clientId = `TM1637-${seatId}`;
    this.ws = null;
    this.messages = [];
    this.waiters = [];
  }

  async connect() {
    const url = `${HUB_WS}?role=device&id=${encodeURIComponent(this.clientId)}`;
    this.ws = new WebSocket(url);
    await once(this.ws, 'open');
    this.ws.on('message', (raw) => {
      const msg = JSON.parse(raw.toString());
      this.messages.push(msg);
      this.waiters = this.waiters.filter((w) => {
        if (w.pred(msg)) {
          w.resolve(msg);
          return false;
        }
        return true;
      });
    });
    this.send({
      type: 'hello',
      role: 'device',
      clientId: this.clientId,
      seatId: this.seatId,
      fw: `tm1637-wifi-led-${this.seatId.toLowerCase()}`,
      caps: { compactSnapshot: true },
    });
    return this.waitFor((m) => m.type === 'snapshot');
  }

  send(frame) {
    this.ws.send(JSON.stringify(frame));
  }

  waitFor(pred, timeoutMs = 5000) {
    const existing = this.messages.find(pred);
    if (existing) return Promise.resolve(existing);
    return new Promise((resolve, reject) => {
      const t = setTimeout(() => reject(new Error(`Timeout waiting on ${this.seatId}`)), timeoutMs);
      this.waiters.push({
        pred,
        resolve: (m) => {
          clearTimeout(t);
          resolve(m);
        },
      });
    });
  }

  close() {
    if (this.ws) this.ws.close();
  }
}

async function testIntegration() {
  const server = spawn(process.execPath, [path.join(__dirname, '../server/index.js')], {
    env: {
      ...process.env,
      PORT: HUB_PORT,
      HUB_HOST: '0.0.0.0',
      PUBLIC_PORT: VISITOR_PORT,
      PUBLIC_HOST: '127.0.0.1',
    },
    stdio: ['ignore', 'pipe', 'pipe'],
  });

  let logs = '';
  server.stdout.on('data', (d) => { logs += d.toString(); });
  server.stderr.on('data', (d) => { logs += d.toString(); });

  const a01 = new DeviceClient('A01');
  const b01 = new DeviceClient('B01');
  const c01 = new DeviceClient('C01');

  try {
    await waitForHttp(`${HUB_HTTP}/api/health`);

    // 1. Connect A01 & B01 simultaneously with compactSnapshot
    const snapA = await a01.connect();
    assert.equal(snapA.seats.length, 1);
    assert.equal(snapA.seats[0].seatId, 'A01');
    assert.equal(snapA.seats[0].zone, 'Zone A · 靠窗');

    const snapB = await b01.connect();
    assert.equal(snapB.seats.length, 1);
    assert.equal(snapB.seats[0].seatId, 'B01');
    assert.equal(snapB.seats[0].label, 'B-01');
    assert.equal(snapB.seats[0].zone, 'Zone B · 中岛');

    // 2. Public seats API now returns 13 seats, B-01 in Zone B · 中岛
    const pub1 = await fetch(`${VISITOR_HTTP}/api/public/seats`).then((r) => r.json());
    assert.equal(pub1.seats.length, 13);
    const pubB01 = pub1.seats.find((s) => s.seatId === 'B01');
    assert.deepEqual(pubB01, {
      seatId: 'B01',
      label: 'B-01',
      zone: 'Zone B · 中岛',
      status: 'available',
    });

    // 3. Unknown seat other than B01 still gets '自助接入'
    const snapC = await c01.connect();
    assert.equal(snapC.seats[0].zone, '自助接入');
    c01.close();

    // 4. Independent operations on A01 and B01 (mirroring firmware frames)
    // A01 short press when available -> occupied
    a01.send({ type: 'sensor', seatId: 'A01', occupied: true });
    const aOcc = await a01.waitFor((m) => m.type === 'seat.update' && m.seat.status === 'occupied');
    assert.equal(aOcc.seat.seatId, 'A01');

    // Verify B01 is still available
    let snapAll = await fetch(`${HUB_HTTP}/api/seats`).then((r) => r.json());
    assert.equal(snapAll.seats.find((s) => s.seatId === 'B01').status, 'available');

    // B01 short press -> occupied, then long press -> away 10 min
    b01.send({ type: 'sensor', seatId: 'B01', occupied: true });
    await b01.waitFor((m) => m.type === 'seat.update' && m.seat.status === 'occupied');

    b01.send({ type: 'button', seatId: 'B01', action: 'away_start', value: 10 });
    const bAway = await b01.waitFor((m) => m.type === 'seat.update' && m.seat.status === 'away');
    assert.equal(bAway.seat.awayDurationMs, 600000);
    assert.ok(bAway.seat.awayUntil > bAway.serverNow);

    // A01 still occupied while B01 is away
    snapAll = await fetch(`${HUB_HTTP}/api/seats`).then((r) => r.json());
    assert.equal(snapAll.seats.find((s) => s.seatId === 'A01').status, 'occupied');
    assert.equal(snapAll.seats.find((s) => s.seatId === 'B01').status, 'away');

    // B01 short or long press while away -> away_cancel -> returns to occupied
    b01.send({ type: 'button', seatId: 'B01', action: 'away_cancel' });
    const bRet = await b01.waitFor((m) =>
      m.type === 'seat.update' && m.seat.status === 'occupied' && m.seat.lastEvent === 'button:away_cancel');
    assert.equal(bRet.seat.awayUntil, null);

    // B01 short press while occupied -> release -> available
    b01.send({ type: 'button', seatId: 'B01', action: 'release' });
    await b01.waitFor((m) =>
      m.type === 'seat.update' && m.seat.status === 'available' && m.seat.lastEvent === 'button:release');

    // B01 offline -> visitor status becomes unknown; reconnect preserves and restores online
    b01.close();
    await delay(150);
    const pubOff = await fetch(`${VISITOR_HTTP}/api/public/seats`).then((r) => r.json());
    assert.equal(pubOff.seats.find((s) => s.seatId === 'B01').status, 'unknown');
    assert.equal(pubOff.seats.find((s) => s.seatId === 'A01').status, 'occupied');

    const b01Re = new DeviceClient('B01');
    const reSnap = await b01Re.connect();
    assert.equal(reSnap.seats[0].status, 'available');
    assert.equal(reSnap.seats[0].online, true);
    b01Re.close();

    console.log('PASS B01 分區、雙機獨立狀態、10 分鐘暫離、返回、釋放及訪客 13 席測試');
    assert.ok(logs.includes('局域网 IP:'), 'Banner should print LAN IP even when HUB_HOST=127.0.0.1/0.0.0.0');
  } finally {
    a01.close();
    b01.close();
    c01.close();
    server.kill();
  }
}

async function testOptionalAdminAuth() {
  const server = spawn(process.execPath, [path.join(__dirname, '../server/index.js')], {
    env: {
      ...process.env,
      PORT: AUTH_PORT,
      HUB_HOST: '127.0.0.1',
      ADMIN_USER: 'admin',
      ADMIN_PASS: 'test-pass-1234',
    },
    stdio: 'ignore',
  });
  try {
    await waitForHttp(`${AUTH_HTTP}/api/health`);
    const unauthDash = await fetch(`${AUTH_HTTP}/`);
    assert.equal(unauthDash.status, 401);
    const pubVisit = await fetch(`${AUTH_HTTP}/visit`);
    assert.equal(pubVisit.status, 200);
    const pubSeats = await fetch(`${AUTH_HTTP}/api/public/seats`);
    assert.equal(pubSeats.status, 200);

    const authHeader = 'Basic ' + Buffer.from('admin:test-pass-1234').toString('base64');
    const authDash = await fetch(`${AUTH_HTTP}/`, { headers: { Authorization: authHeader } });
    assert.equal(authDash.status, 200);
    assert.ok((authDash.headers.get('set-cookie') || '').includes('seat_admin='));

    // Unauthenticated WS dashboard rejected
    const wsUnauth = new WebSocket(`ws://127.0.0.1:${AUTH_PORT}/ws?role=dashboard`);
    const [code] = await once(wsUnauth, 'close');
    assert.equal(code, 1008);

    // Role spoofing via device URL + dashboard hello rejected
    const wsSpoof = new WebSocket(`ws://127.0.0.1:${AUTH_PORT}/ws?role=device&id=SPOOF`);
    await once(wsSpoof, 'open');
    wsSpoof.send(JSON.stringify({ type: 'hello', role: 'dashboard', clientId: 'SPOOF' }));
    const [spoofCode] = await once(wsSpoof, 'close');
    assert.equal(spoofCode, 1008);

    console.log('PASS 可選管理員認證與角色提權防護測試');
  } finally {
    server.kill();
  }
}

async function main() {
  await testIntegration();
  await testOptionalAdminAuth();
}

main().catch((err) => {
  console.error(err);
  process.exitCode = 1;
});
