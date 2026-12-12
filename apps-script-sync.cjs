const fs = require('node:fs');
const path = require('node:path');

if (process.argv[2] === '--build') {
  const read = file => fs.readFileSync(path.join(__dirname, 'visitor', file), 'utf8');
  const original = read('site.js');
  const boundary = original.indexOf('let source;');
  if (boundary < 0) throw new Error('找不到原訪客頁的連線程式');
  const script = original.slice(0, boundary)
    .replace('let lastSeen = 0;\n', '')
    .replace("'实时更新'", "'定時更新'") + `
function refresh() {
  google.script.run
    .withSuccessHandler(data => {
      seats.clear();
      for (const seat of data.seats) seats.set(seat.seatId, seat);
      hasSnapshot = data.receivedAt > 0;
      lastUpdate = data.receivedAt;
      showConnection(data.fresh);
      if (!data.fresh) connection.textContent = '等候館內電腦同步';
      render();
      setTimeout(refresh, 15000);
    })
    .withFailureHandler(() => {
      markStale();
      setTimeout(refresh, 15000);
    })
    .getSeats();
}
refresh();`;
  const html = read('index.html')
    .replace('<link rel="stylesheet" href="/visit/site.css">', () => '<style>\n' + read('site.css') + '\n</style>')
    .replace('<script src="/visit/site.js" defer></script>', '')
    .replace('</body>', () => '<script>\n' + script + '\n</script>\n</body>');
  fs.writeFileSync(path.join(__dirname, 'Index.html'), html);
} else {
  const url = process.env.SEAT_URL || '';
  const key = process.env.SEAT_KEY || '';
  if (!/^https:\/\/script\.google\.com\/macros\/s\/[\w-]+\/exec$/.test(url) || key.length < 32) {
    throw new Error('請設定 SEAT_URL（/exec 網址）和至少 32 字元的 SEAT_KEY');
  }

  let lastSent = '';
  let lastSentAt = 0;
  async function sync() {
    try {
      const port = process.env.PORT || '8080';
      const hub = await fetch('http://127.0.0.1:' + port + '/api/public/seats', {
        signal: AbortSignal.timeout(4000),
      });
      if (!hub.ok) throw new Error('館內 Hub HTTP ' + hub.status);
      const { seats } = await hub.json();
      const snapshot = JSON.stringify(seats);
      if (snapshot !== lastSent || Date.now() - lastSentAt >= 60000) {
        const response = await fetch(url, {
          method: 'POST',
          headers: { 'Content-Type': 'application/json' },
          body: JSON.stringify({ key, seats }),
          signal: AbortSignal.timeout(12000),
        });
        if (!response.ok) throw new Error('Apps Script HTTP ' + response.status);
        if (!(response.headers.get('content-type') || '').includes('application/json')) {
          throw new Error('Apps Script 未回傳 JSON，請檢查部署及匿名存取設定');
        }
        const result = await response.json();
        if (!result.ok) throw new Error('Apps Script 拒絕寫入：' + result.error);
        lastSent = snapshot;
        lastSentAt = Date.now();
        console.log(new Date().toISOString(), '已同步', seats.length, '個座位');
      }
    } catch (err) {
      console.error('同步失敗，稍後重試：', err.message);
    } finally {
      setTimeout(sync, 5000);
    }
  }
  sync();
}
