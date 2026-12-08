export function formatBytes(n) {
  if (n == null) return '';
  if (n < 1024) return `${n} B`;
  const units = ['KB', 'MB', 'GB', 'TB'];
  let value = n / 1024;
  let i = 0;
  while (value >= 1024 && i < units.length - 1) {
    value /= 1024;
    i++;
  }
  return `${value >= 100 ? value.toFixed(0) : value.toFixed(1)} ${units[i]}`;
}

export function percent(done, total) {
  if (!total) return 0;
  return Math.min(100, Math.max(0, (done / total) * 100));
}

export const deviceName = (d) => (d ? `${d.alias} #${d.number}` : '');

export const peerName = (t) => (t ? `${t.peerAlias} #${t.peerNumber}` : '');

export function describeOffer(t) {
  if (!t) return '';
  if (t.type === 'TEXT') {
    const n = t.textLength ?? 0;
    return `Text · ${n.toLocaleString()} character${n === 1 ? '' : 's'}`;
  }
  return `${t.fileName} · ${formatBytes(t.fileSize)}`;
}

// The text to show for a transfer's `error`. When errorSource is PEER the other device wrote it,
// so words like "this device" mean that machine: say who reported it.
export function errorText(t, fallback = 'Something went wrong.') {
  if (!t?.error) return fallback;
  return t.errorSource === 'PEER' ? `${t.peerAlias} reported: ${t.error}` : t.error;
}
