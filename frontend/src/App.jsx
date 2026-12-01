import { useState } from 'react';
import { api, UNREACHABLE } from './api.js';
import { usePolling } from './usePolling.js';
import ReceiveScreen from './ReceiveScreen.jsx';
import SendScreen from './SendScreen.jsx';

export default function App() {
  const [identity, setIdentity] = useState(null);
  const [offline, setOffline] = useState(false);
  const [tab, setTab] = useState('receive');
  const [receiveBusy, setReceiveBusy] = useState(false);

  // Load identity, and keep checking every few seconds so a restarted backend reconnects
  usePolling(async () => {
    try {
      setIdentity(await api.identity());
      setOffline(false);
    } catch {
      setOffline(true);
    }
  }, 3000);

  if (!identity) {
    return (
      <div className="page center">
        {offline ? (
          <div className="card narrow">
            <h2>{UNREACHABLE}</h2>
            <p className="muted">Start the Handoff backend on this computer. This page reconnects on its own.</p>
          </div>
        ) : (
          <p className="muted">Loading…</p>
        )}
      </div>
    );
  }

  return (
    <div className="page">
      <header className="topbar">
        <div className="brand">
          <span className="logo" aria-hidden="true">⇄</span>
          <span>Handoff</span>
        </div>
        <nav className="tabs" aria-label="Screens">
          <button className={tab === 'receive' ? 'tab active' : 'tab'} onClick={() => setTab('receive')}>
            Receive{receiveBusy && tab !== 'receive' ? <span className="dot" aria-label="needs attention" /> : null}
          </button>
          <button className={tab === 'send' ? 'tab active' : 'tab'} onClick={() => setTab('send')}>
            Send
          </button>
        </nav>
      </header>

      {offline && <div className="banner error">{UNREACHABLE}. Retrying…</div>}

      {/* Receive stays mounted so offers are picked up even while you're on Send */}
      <main hidden={tab !== 'receive'}>
        <ReceiveScreen identity={identity} onAttention={setReceiveBusy} />
      </main>
      <main hidden={tab !== 'send'}>
        <SendScreen identity={identity} />
      </main>
    </div>
  );
}
