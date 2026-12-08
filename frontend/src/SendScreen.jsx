import { useCallback, useEffect, useRef, useState } from 'react';
import { api, MAX_FILE_BYTES, MAX_TEXT_BYTES, sleep } from './api.js';
import { usePolling } from './usePolling.js';
import { deviceName, errorText, formatBytes, percent } from './format.js';
import ProgressBar from './ProgressBar.jsx';

const textBytes = (s) => new TextEncoder().encode(s).length;

// One send per device row. A job moves through:
//   waiting -> (file only) preparing -> sending -> done | error
export default function SendScreen() {
  const [mode, setMode] = useState('file');
  const [file, setFile] = useState(null);
  const [text, setText] = useState('');
  const [devices, setDevices] = useState([]);
  const [devicesLoaded, setDevicesLoaded] = useState(false);
  const [refreshing, setRefreshing] = useState(false);
  const [jobs, setJobs] = useState({});
  const [confirming, setConfirming] = useState(null);
  const [nudge, setNudge] = useState(null);
  const mounted = useRef(true);

  useEffect(() => {
    mounted.current = true;
    return () => {
      mounted.current = false;
    };
  }, []);

  const loadDevices = useCallback(async () => {
    try {
      setDevices(await api.devices());
    } finally {
      setDevicesLoaded(true);
    }
  }, []);

  usePolling(loadDevices, 3000);

  const refresh = async () => {
    setRefreshing(true);
    try {
      await loadDevices();
    } catch {
      // The offline banner in the header covers this
    }
    setRefreshing(false);
  };

  // --- What's being sent, and whether it's sendable ---
  const payload =
    mode === 'file'
      ? file && { kind: 'file', file, label: file.name, detail: formatBytes(file.size) }
      : text.trim() && { kind: 'text', text, label: 'this text', detail: `${text.length.toLocaleString()} characters` };

  let problem = null;
  if (mode === 'file' && file) {
    if (file.size === 0) problem = "Empty files can't be sent.";
    else if (file.size > MAX_FILE_BYTES) problem = `${file.name} is over the 10 GB limit.`;
  }
  if (mode === 'text' && text.trim() && textBytes(text) > MAX_TEXT_BYTES) {
    problem = 'Text is over the 1 MB limit. Send it as a file instead.';
  }

  const pickDevice = (device) => {
    if (!payload) {
      setNudge(mode === 'file' ? 'Choose a file first.' : 'Write or paste some text first.');
      return;
    }
    if (problem) return;
    setNudge(null);
    setConfirming(device);
  };

  // --- Running a send ---
  const updateJob = (deviceId, patch) => {
    if (!mounted.current) return;
    setJobs((all) => ({ ...all, [deviceId]: { ...all[deviceId], ...patch } }));
  };

  const run = async (device, what) => {
    const id = device.id;
    const fail = (message) => updateJob(id, { phase: 'error', error: message });
    setJobs((all) => ({
      ...all,
      [id]: { device, label: what.kind === 'file' ? what.file.name : 'Text', kind: what.kind, phase: 'waiting', progress: 0 },
    }));

    let transfer;
    try {
      transfer =
        what.kind === 'file'
          ? await api.startFile(id, what.file.name, what.file.size)
          : await api.startText(id, what.text);
    } catch (e) {
      fail(e.message);
      return;
    }

    let uploadStarted = false;
    let uploadError = null;
    while (mounted.current) {
      await sleep(500);
      let s;
      try {
        s = await api.status(transfer.transferId);
      } catch (e) {
        if (e.status === 0) continue; // backend blip, keep trying
        fail(e.message);
        return;
      }

      if (s.state === 'PENDING') continue;

      if (s.state === 'ACCEPTED') {
        if (what.kind === 'file' && !uploadStarted) {
          uploadStarted = true;
          updateJob(id, { phase: 'preparing', progress: 0 });
          api
            .sendFile(transfer.transferId, what.file, (pct) => updateJob(id, { phase: 'preparing', progress: pct }))
            .catch((e) => {
              uploadError = e;
            });
        } else if (uploadError) {
          // The upload to our own backend failed before anything reached the peer
          fail(uploadError.message);
          return;
        }
        continue;
      }

      if (s.state === 'TRANSFERRING') {
        updateJob(id, {
          phase: 'sending',
          progress: what.kind === 'file' ? percent(s.bytesTransferred, s.fileSize) : 0,
          bytes: s.bytesTransferred,
          total: s.fileSize,
        });
        continue;
      }

      if (s.state === 'COMPLETE') {
        updateJob(id, { phase: 'done', progress: 100 });
        return;
      }

      // DECLINED, EXPIRED or FAILED
      const fallback = {
        DECLINED: `${device.alias} declined`,
        EXPIRED: `${device.alias} didn't answer in time`,
        FAILED: 'The transfer failed',
      }[s.state];
      fail(errorText(s, fallback));
      return;
    }
  };

  const confirm = () => {
    const device = confirming;
    setConfirming(null);
    // Capture what's selected right now, so changing the picker later doesn't affect this send
    run(device, mode === 'file' ? { kind: 'file', file } : { kind: 'text', text });
  };

  const dismiss = (deviceId) =>
    setJobs((all) => {
      const next = { ...all };
      delete next[deviceId];
      return next;
    });

  // Devices that left the network still show while they have a send on screen
  const rows = [...devices];
  for (const job of Object.values(jobs)) {
    if (!rows.some((d) => d.id === job.device.id)) rows.push({ ...job.device, offline: true });
  }

  return (
    <div className="send">
      <section className="card">
        <div className="type-picker" role="tablist" aria-label="What to send">
          <button role="tab" aria-selected={mode === 'file'} className={mode === 'file' ? 'type active' : 'type'} onClick={() => { setMode('file'); setNudge(null); }}>
            File
          </button>
          <button role="tab" aria-selected={mode === 'text'} className={mode === 'text' ? 'type active' : 'type'} onClick={() => { setMode('text'); setNudge(null); }}>
            Text
          </button>
          <button role="tab" className="type" disabled title="Coming in v1.5">
            Folder <span className="soon">v1.5</span>
          </button>
        </div>

        {mode === 'file' ? (
          <label className="file-drop">
            <input
              type="file"
              onChange={(e) => {
                setFile(e.target.files?.[0] ?? null);
                setNudge(null);
              }}
            />
            {file ? (
              <span>
                <strong>{file.name}</strong> <span className="muted">· {formatBytes(file.size)}</span>
                <span className="muted small change">Change</span>
              </span>
            ) : (
              <span className="muted">Choose a file to send</span>
            )}
          </label>
        ) : (
          <div>
            <textarea
              className="text-input"
              placeholder="Paste or type the text to send"
              value={text}
              onChange={(e) => {
                setText(e.target.value);
                setNudge(null);
              }}
            />
            <p className="muted small right">
              {text.length.toLocaleString()} characters · {formatBytes(textBytes(text))} of 1 MB
            </p>
          </div>
        )}
        {(problem || nudge) && <p className="error-text small">{problem || nudge}</p>}
      </section>

      <section className="card">
        <div className="list-head">
          <h2>Nearby devices</h2>
          <button className="secondary small-btn" onClick={refresh} disabled={refreshing}>
            {refreshing ? 'Refreshing…' : 'Refresh'}
          </button>
        </div>

        {devicesLoaded && rows.length === 0 && (
          <div className="empty">
            <p>No devices found yet.</p>
            <p className="muted small">
              Open Handoff on the other computer and make sure both are on the same network. Some guest or office
              Wi-Fi blocks device discovery.
            </p>
          </div>
        )}

        <ul className="devices">
          {rows.map((d) => (
            <DeviceRow
              key={d.id}
              device={d}
              job={jobs[d.id]}
              onPick={() => pickDevice(d)}
              onDismiss={() => dismiss(d.id)}
            />
          ))}
        </ul>
      </section>

      {confirming && (
        <ConfirmOverlay
          device={confirming}
          what={payload}
          onCancel={() => setConfirming(null)}
          onConfirm={confirm}
        />
      )}
    </div>
  );
}

function DeviceRow({ device, job, onPick, onDismiss }) {
  const [showInfo, setShowInfo] = useState(false);
  const active = job && !['done', 'error'].includes(job.phase);
  const finished = job && !active;

  let bar = null;
  let status = null;
  if (job) {
    switch (job.phase) {
      case 'waiting':
        bar = <ProgressBar indeterminate label={null} />;
        status = `Waiting for ${device.alias} to accept…`;
        break;
      case 'preparing':
        bar = <ProgressBar value={job.progress} label={null} />;
        status = `Preparing… ${Math.round(job.progress)}%`;
        break;
      case 'sending':
        bar = job.kind === 'file' ? <ProgressBar value={job.progress} label={null} /> : <ProgressBar indeterminate label={null} />;
        status =
          job.kind === 'file'
            ? `Sending… ${formatBytes(job.bytes)} of ${formatBytes(job.total)}`
            : 'Sending…';
        break;
      case 'done':
        bar = <ProgressBar value={100} tone="done" label={null} />;
        status = `Done · ${job.label}`;
        break;
      default:
        bar = <ProgressBar value={100} tone="error" label={null} />;
        status = `Didn't send ${job.label}`;
    }
  }

  return (
    <li className="device">
      <button className="device-main" onClick={onPick} disabled={active || device.offline}>
        <span className="avatar" aria-hidden="true">
          {device.alias?.[0] ?? '?'}
        </span>
        <span className="device-name">
          {device.alias} <span className="muted">#{device.number}</span>
        </span>
        {device.offline && <span className="tag">offline</span>}
      </button>

      {job && (
        <div className="row-status">
          {bar}
          <div className="status-line">
            <span className={job.phase === 'error' ? 'error-text small' : job.phase === 'done' ? 'success-text small' : 'muted small'}>
              {status}
            </span>
            <span className="row-actions">
              {job.phase === 'error' && (
                <button
                  className="info-btn"
                  aria-label="Why it failed"
                  aria-expanded={showInfo}
                  onClick={() => setShowInfo((v) => !v)}
                >
                  i
                </button>
              )}
              {finished && (
                <button
                  className="link-btn"
                  onClick={() => {
                    setShowInfo(false);
                    onDismiss();
                  }}
                >
                  Dismiss
                </button>
              )}
            </span>
          </div>
          {showInfo && job.phase === 'error' && <p className="info-box">{job.error}</p>}
        </div>
      )}
    </li>
  );
}

function ConfirmOverlay({ device, what, onCancel, onConfirm }) {
  useEffect(() => {
    const onKey = (e) => e.key === 'Escape' && onCancel();
    window.addEventListener('keydown', onKey);
    return () => window.removeEventListener('keydown', onKey);
  }, [onCancel]);

  return (
    <div className="overlay" onClick={onCancel}>
      <div className="card dialog" role="dialog" aria-modal="true" aria-labelledby="confirm-title" onClick={(e) => e.stopPropagation()}>
        <h2 id="confirm-title">Send to {deviceName(device)}?</h2>
        <p>
          <strong>{what.label}</strong> <span className="muted">· {what.detail}</span>
        </p>
        <p className="muted small">They'll be asked to accept it first.</p>
        <div className="actions">
          <button className="secondary" onClick={onCancel}>
            Cancel
          </button>
          <button className="primary" autoFocus onClick={onConfirm}>
            Send
          </button>
        </div>
      </div>
    </div>
  );
}
