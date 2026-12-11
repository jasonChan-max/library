'use strict';

const url = process.env.SEAT_URL || '';
const key = process.env.SEAT_KEY || '';
const port = process.env.PORT || '8080';

if (!/^https:\/\/script\.google\.com\/macros\/s\/[\w-]+\/exec$/.test(url)) {
  throw new Error('Set SEAT_URL to your Apps Script /exec URL.');
}
if (key.length < 32) {
  throw new Error('SEAT_KEY is missing or shorter than 32 characters.');
}

let lastSnapshot = '';
let lastUpload = 0;

async function sync() {
  try {
    const hub = await fetch(`http://127.0.0.1:${port}/api/public/seats`, {
      signal: AbortSignal.timeout(4000),
    });
    if (!hub.ok) throw new Error('Local Hub HTTP ' + hub.status);
    const { seats } = await hub.json();
    const snapshot = JSON.stringify(seats);

    if (snapshot !== lastSnapshot || Date.now() - lastUpload >= 60000) {
      const response = await fetch(url, {
        method: 'POST',
        headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ key, seats }),
        signal: AbortSignal.timeout(12000),
      });
      if (!response.ok) throw new Error('Apps Script HTTP ' + response.status);
      if (!(response.headers.get('content-type') || '').includes('application/json')) {
        throw new Error('Apps Script did not return JSON. Check deployment access.');
      }
      const result = await response.json();
      if (!result.ok) throw new Error('Apps Script: ' + result.error);
      lastSnapshot = snapshot;
      lastUpload = Date.now();
      console.log('Synced ' + seats.length + ' seats');
    }
  } catch (err) {
    console.error('Sync failed: ' + err.message);
  } finally {
    setTimeout(sync, 5000);
  }
}

sync();
