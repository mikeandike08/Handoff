import { useEffect, useState } from 'react';
import { api, FINISHED } from './api.js';
import { usePolling } from './usePolling.js';
import { deviceName, describeOffer, formatBytes, peerName, percent } from './format.js';
import ProgressBar from './ProgressBar.jsx';

// What the Receive screen is showing:
//   idle      waiting for offers
//   offer     an Accept/Decline prompt for `transfer`
//   gone      the offer we were showing expired or was withdrawn
//   progress  accepted, watching `transfer` arrive
//   done      COMPLETE, shown until Close
//   failed    FAILED/EXPIRED after accepting, shown until Close
export default function ReceiveScreen({ identity, onAttention }) {
  const [view, setView] = useState('idle');
  const [transfer, setTransfer] = useState(null);
  const [waiting, setWaiting] = useState(0);
  const [busy, setBusy] = useState(false);
  const [actionError, setActionError] = useState(null);

  useEffect(() => {
    onAttention?.(view !== 'idle');
  }, [view, onAttention]);

  // Offers: poll while idle or while a prompt is up (to notice it expiring)
  usePolling(
    async () => {
      const offers = await api.incoming();
      setWaiting(offers.length);
      if (view === 'idle') {
        if (offers.length > 0) {
          setTransfer(offers[0]);
          setActionError(null);
          setView('offer');
        }
        return;
      }
      // view === 'offer': is ours still pending?
      if (!offers.some((o) => o.transferId === transfer.transferId)) {
        let latest = null;
        try {
          latest = await api.status(transfer.transferId);
        } catch {
          // Already cleaned up on our side
        }
        if (latest && ['ACCEPTED', 'TRANSFERRING', 'COMPLETE'].includes(latest.state)) {
          // Accepted from another tab or window on this device: follow along
          setTransfer(latest);
          setView('progress');
        } else if (!latest || latest.state !== 'PENDING') {
          setTransfer(latest ?? transfer);
          setView('gone');
        }
      }
    },
    1000,
    view === 'idle' || view === 'offer',
  );

  // Progress: poll the accepted transfer until it finishes
  usePolling(
    async () => {
      const latest = await api.status(transfer.transferId);
      setTransfer(latest);
      if (latest.state === 'COMPLETE') setView('done');
      else if (FINISHED.includes(latest.state)) setView('failed');
    },
    500,
    view === 'progress',
  );

  const answer = async (accepted) => {
    setBusy(true);
    setActionError(null);
    try {
      await api.respond(transfer.transferId, accepted);
      setView(accepted ? 'progress' : 'idle');
      if (!accepted) setTransfer(null);
    } catch (e) {
      // Most likely the offer expired a moment ago
      setActionError(e.message);
    } finally {
      setBusy(false);
    }
  };

  const close = () => {
    setTransfer(null);
    setActionError(null);
    setView('idle');
  };

  const route = transfer && (
    <p className="route">
      <strong>{peerName(transfer)}</strong>
      <span className="arrow" aria-label="to">→</span>
      <strong>{deviceName(identity)}</strong>
    </p>
  );

  return (
    <div className="receive">
      {view === 'idle' && (
        <section className="card hero">
          <p className="muted small">This device</p>
          <h1 className="alias">{identity.alias}</h1>
          <p className="number">#{identity.number}</p>
          <p className="muted waiting">
            <span className="pulse" aria-hidden="true" /> Ready to receive. Keep this page open.
          </p>
        </section>
      )}

      {view === 'offer' && (
        <section className="card prompt" aria-live="polite">
          <p className="muted small">Incoming {transfer.type === 'TEXT' ? 'text' : 'file'}</p>
          {route}
          <p className="what">{describeOffer(transfer)}</p>
          {actionError && <p className="error-text">{actionError}</p>}
          <div className="actions">
            <button className="secondary" disabled={busy} onClick={() => answer(false)}>
              Decline
            </button>
            <button className="primary" disabled={busy} onClick={() => answer(true)}>
              Accept
            </button>
          </div>
          {waiting > 1 && <p className="muted small">{waiting - 1} more waiting</p>}
        </section>
      )}

      {view === 'gone' && (
        <section className="card prompt">
          <h2>Offer no longer available</h2>
          {route}
          <p className="muted">
            {transfer?.error ||
              (transfer?.state === 'EXPIRED'
                ? 'It expired before you answered.'
                : 'The sender withdrew it or went offline.')}
          </p>
          <div className="actions">
            <button className="primary" onClick={close}>
              OK
            </button>
          </div>
        </section>
      )}

      {view === 'progress' && (
        <section className="card prompt">
          <p className="muted small">Receiving</p>
          {route}
          <p className="what">{describeOffer(transfer)}</p>
          {transfer.type === 'TEXT' ? (
            <ProgressBar indeterminate label="Receiving text…" />
          ) : transfer.state === 'TRANSFERRING' ? (
            <ProgressBar
              value={percent(transfer.bytesTransferred, transfer.fileSize)}
              label={`${formatBytes(transfer.bytesTransferred)} of ${formatBytes(transfer.fileSize)}`}
            />
          ) : (
            <ProgressBar indeterminate label={`Waiting for ${transfer.peerAlias} to start sending…`} />
          )}
        </section>
      )}

      {view === 'done' && <Complete transfer={transfer} route={route} onClose={close} />}

      {view === 'failed' && (
        <section className="card prompt">
          <h2 className="error-text">Transfer failed</h2>
          {route}
          <p className="what">{describeOffer(transfer)}</p>
          <p>{transfer.error || 'Something went wrong.'}</p>
          <div className="actions">
            <button className="primary" onClick={close}>
              Close
            </button>
          </div>
        </section>
      )}
    </div>
  );
}

function Complete({ transfer, route, onClose }) {
  const [copyLabel, setCopyLabel] = useState('Copy');
  const isText = transfer.type === 'TEXT';

  const flash = (label) => {
    setCopyLabel(label);
    setTimeout(() => setCopyLabel('Copy'), 2500);
  };

  const copy = async () => {
    try {
      await navigator.clipboard.writeText(transfer.text ?? '');
      flash('Copied');
      return;
    } catch {
      // Clipboard API blocked (permissions, embedded browser): fall back below
    }
    const box = document.getElementById('received-text');
    box?.select();
    let ok = false;
    try {
      ok = document.execCommand('copy');
    } catch {
      ok = false;
    }
    // If even that fails, the text is selected so the user can press Ctrl/Cmd+C
    flash(ok ? 'Copied' : 'Selected, press Ctrl/Cmd+C');
  };

  return (
    <section className="card prompt complete">
      <div className="check" aria-hidden="true">✓</div>
      <h2>Transfer complete</h2>
      {route}
      {isText ? (
        <>
          <textarea id="received-text" className="received-text" readOnly value={transfer.text ?? ''} />
          <div className="actions">
            <button className="secondary" onClick={onClose}>
              Close
            </button>
            <button className="primary" onClick={copy}>
              {copyLabel}
            </button>
          </div>
        </>
      ) : (
        <>
          <p className="what">
            Saved to your Handoff downloads folder as <strong>{transfer.savedAs ?? transfer.fileName}</strong>
          </p>
          <p className="muted small">{formatBytes(transfer.fileSize)}</p>
          <div className="actions">
            <button className="primary" onClick={onClose}>
              Close
            </button>
          </div>
        </>
      )}
    </section>
  );
}
