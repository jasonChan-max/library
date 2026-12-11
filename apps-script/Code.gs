const STATUSES = ['available', 'occupied', 'away', 'unknown'];
const STALE_MS = 120000;

function doGet() {
  return HtmlService.createHtmlOutputFromFile('Index')
    .setTitle('圖書館自習室 · 座位查詢')
    .addMetaTag('viewport', 'width=device-width, initial-scale=1');
}

function doPost(e) {
  const props = PropertiesService.getScriptProperties();
  const key = props.getProperty('SEAT_KEY');
  const body = e && e.postData && e.postData.contents;
  if (!body || body.length > 24000) return reply_('invalid_body');

  let input;
  try {
    input = JSON.parse(body);
  } catch (err) {
    return reply_('invalid_json');
  }
  if (!key || !input || input.key !== key) return reply_('unauthorized');
  if (!Array.isArray(input.seats) || input.seats.length > 100) return reply_('invalid_seats');

  const ids = new Set();
  const seats = [];
  for (const seat of input.seats) {
    if (!seat || typeof seat.seatId !== 'string' || !/^[\w-]{1,32}$/.test(seat.seatId)
      || ids.has(seat.seatId) || typeof seat.label !== 'string' || seat.label.length > 64
      || typeof seat.zone !== 'string' || seat.zone.length > 64 || !STATUSES.includes(seat.status)) {
      return reply_('invalid_seat');
    }
    ids.add(seat.seatId);
    seats.push({ seatId: seat.seatId, label: seat.label, zone: seat.zone, status: seat.status });
  }

  const value = JSON.stringify({ receivedAt: Date.now(), seats });
  if (Utilities.newBlob(value).getBytes().length > 8000) return reply_('snapshot_too_large');
  props.setProperty('SEAT_SNAPSHOT', value);
  return reply_();
}

function getSeats() {
  const value = PropertiesService.getScriptProperties().getProperty('SEAT_SNAPSHOT');
  if (!value) return { receivedAt: 0, fresh: false, seats: [] };
  const data = JSON.parse(value);
  const fresh = Date.now() - data.receivedAt < STALE_MS;
  return {
    receivedAt: data.receivedAt,
    fresh,
    seats: data.seats.map(seat => fresh ? seat : { ...seat, status: 'unknown' }),
  };
}

function reply_(error) {
  return ContentService.createTextOutput(JSON.stringify(error ? { ok: false, error } : { ok: true }))
    .setMimeType(ContentService.MimeType.JSON);
}
