# Handoff frontend

React + Vite UI for Handoff. It talks only to the documented API in the root README.

## Running

Requires Node 18 or newer, and the Handoff backend running on the same machine.

    cd frontend
    npm install
    npm run dev

Then open http://localhost:5173.

The UI calls `/api/...` on its own origin, and the Vite dev server forwards those calls to the backend.
By default that's `http://localhost:8080`. Point it somewhere else with `HANDOFF_API`:

    HANDOFF_API=http://localhost:8081 npm run dev

### Two instances on one machine

Start two backends as described in the root README (for example on 8080 and 8081), then one UI per backend,
each on its own port:

    HANDOFF_API=http://localhost:8080 npm run dev -- --port 5173
    HANDOFF_API=http://localhost:8081 npm run dev -- --port 5174

Open both pages side by side to send from one and receive on the other.

## Building

    npm run build

The output goes to `frontend/dist/`.

## Screens

- **Receive** (default): this device's alias and `#number`. Incoming offers show an Accept/Decline prompt,
  then live progress, then a "Transfer complete" screen (the saved file name, or the received text with a
  Copy button) until you press Close. Offers are picked up even while you're on the Send screen; the
  Receive tab shows a dot when something needs your attention.
- **Send**: see the Send screen issue.

If the backend isn't running, the page says so and reconnects on its own once it's back.
